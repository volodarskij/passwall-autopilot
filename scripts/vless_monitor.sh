#!/bin/sh
# vless_monitor.sh — health monitor for the balancer path (:1070), every 3 min
# from cron. On 2 consecutive FAILs it spawns vless_emergency_refresh.sh
# (detached), which escalates: pool refresh -> member re-probe -> single-node
# pin -> red alert. Manual mode (set by the Telegram bot) suppresses auto
# remediation, but auto-expires after 2h or after the manual node is dead twice.
#
# NOTE: do NOT use `set -e` here. This is a resilience/failover monitor whose
# normal operation relies on commands returning non-zero (test_proxy when the
# proxy is down, nc on dead nodes, grep with no match). Under busybox ash,
# `set -e` aborts the script the instant the proxy fails — i.e. exactly when
# failover/alerting must run. Keep -u only.
set -u
set -o pipefail 2>/dev/null || true

# Atomic write helper: atomic_write FILE CONTENT
atomic_write() {
    printf '%s' "$2" > "$1.tmp" && mv "$1.tmp" "$1"
}

# Timestamped log line (stdout; cron redirects to the log file)
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

# Site config (TG creds, section names). Deliberately self-contained otherwise:
# the monitor must keep working even if a bad edit breaks vless_lib.sh.
CONF='/root/vless_autopilot.conf'
[ -f "$CONF" ] && . "$CONF"
NODE="${ANCHOR_NODE:-pw_anchor}"
SHUNT="${SHUNT:-myshunt}"
TG_TOKEN="${TG_TOKEN:-}"
TG_CHAT="${TG_CHAT:-}"

NODES_DIR='/root/vless_nodes'
PRIMARY_FILE='/root/vless_primary'
SOCKS='socks5h://127.0.0.1:1070'
TEST_URL='https://www.google.com/generate_204'

# --- State files ---
FAIL_FILE='/tmp/vless_mon_fails'
STATE_FILE='/tmp/vless_mon_state'
SLOT_FILE='/tmp/vless_mon_slot'
COOLDOWN_FILE='/tmp/vless_switch_cooldown'   # shared with vless_lib SWITCH_CD_FILE
PRIMARY_CHECK_FILE='/tmp/vless_mon_primary_check'
PRIMARY_BACKOFF_FILE='/tmp/vless_mon_primary_backoff'
LOG='/tmp/log/vless_monitor.log'
COOLDOWN=600
PRIMARY_RECHECK=3600
PRIMARY_BACKOFF_MAX=14400

LOCK_FILE='/tmp/vless_mon.lock'
mkdir -p /tmp/log

# Prevent concurrent runs
if [ -f "$LOCK_FILE" ]; then
    lock_pid=$(cat "$LOCK_FILE" 2>/dev/null || echo "")
    if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
        log "SKIP: already running (pid $lock_pid)"
        exit 0
    fi
    rm -f "$LOCK_FILE"
fi
atomic_write "$LOCK_FILE" "$$"
# Shared switch gate with the other scripts.
SWITCH_LOCK='/tmp/vless_switch.lock'
trap 'rm -f "$LOCK_FILE"' EXIT

now=$(date '+%Y-%m-%d %H:%M:%S')
now_ts=$(date +%s)
fails=$(cat $FAIL_FILE 2>/dev/null || echo 0)
state=$(cat $STATE_FILE 2>/dev/null || echo ok)
slot=$(cat $SLOT_FILE 2>/dev/null || echo "?")

# Defer if another script is switching right now.
if [ -d "$SWITCH_LOCK" ]; then
    log "SKIP: switch in progress"
    exit 0
fi

# --- Functions ---
apply_node() {
    local nf="$NODES_DIR/$1"
    [ -f "$nf" ] || return 1
    local addr port uuid sni security flow alpn fp reality pbk sid enc ech_config
    . "$nf"
    uci set passwall2.$NODE.remarks="Active_$1"
    uci set passwall2.$NODE.address="$addr"
    uci set passwall2.$NODE.port="$port"
    uci set passwall2.$NODE.uuid="$uuid"
    uci set passwall2.$NODE.tls_serverName="$sni"
    uci set passwall2.$NODE.flow="$flow"
    uci set passwall2.$NODE.fingerprint="${fp:-chrome}"
    uci set passwall2.$NODE.alpn="$alpn"
    if [ "$reality" = "1" ]; then
        uci set passwall2.$NODE.reality='1'
        uci set passwall2.$NODE.reality_publicKey="$pbk"
        uci set passwall2.$NODE.reality_shortId="$sid"
        uci set passwall2.$NODE.reality_spiderX='/'
        uci set passwall2.$NODE.ech='0'
        uci set passwall2.$NODE.ech_config=''
        uci set passwall2.$NODE.encryption='none'
    else
        uci set passwall2.$NODE.reality='0'
        uci set passwall2.$NODE.reality_publicKey=''
        uci set passwall2.$NODE.reality_shortId=''
        uci set passwall2.$NODE.reality_spiderX=''
        uci set passwall2.$NODE.ech='1'
        uci set passwall2.$NODE.encryption="${enc:-none}"
        uci set passwall2.$NODE.ech_config="$ech_config"
    fi
}

restart_pw2() {
    uci set passwall2.@global[0].node=$SHUNT
    uci set passwall2.$SHUNT.enable_geoview_ip='0'
    uci set passwall2.$SHUNT.write_ipset_direct='0'
    uci set passwall2.@global_delay[0].start_delay='5'
    uci commit passwall2
    # Do NOT `rm -rf /tmp/etc/passwall2`: passwall2 regenerates global.json from
    # uci on start, but wiping the cache forces a full geoip/geosite nftset
    # rebuild (~3.5 min vs ~2 min). `restart` cleanly stops the old xray and
    # starts with the new node config.
    /etc/init.d/passwall2 restart >/dev/null 2>&1 || true
    local waited=0
    while [ "$waited" -lt 90 ]; do
        if netstat -tln 2>/dev/null | grep -q ':1070 '; then
            break
        fi
        sleep 2
        waited=$((waited + 2))
    done
    sleep 3
}

test_proxy() {
    curl -s -o /dev/null -w '%{http_code}' -x "$SOCKS" --connect-timeout 8 --max-time 12 "$TEST_URL" 2>/dev/null
}

send_tg() {
    [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ] || return 0
    # Try via proxy first; if it fails (e.g. total outage = dead proxy), retry
    # direct. Direct may also be blocked, but an outage alert that can't go
    # through the dead proxy is exactly the one we most need to attempt.
    curl -s -x "$SOCKS" --connect-timeout 5 --max-time 8 \
        -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        -d "chat_id=${TG_CHAT}" --data-urlencode "text=$1" >/dev/null 2>&1 && return 0
    curl -s --connect-timeout 5 --max-time 8 \
        -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        -d "chat_id=${TG_CHAT}" --data-urlencode "text=$1" >/dev/null 2>&1
}

# --- Main logic ---
http_code=$(test_proxy)
atomic_write /tmp/vless_mon_http "$http_code"   # cached for dashboards/bots

# Xray process sanity: if SOCKS answers but no xray process — likely zombie / stale listener.
xray_alive=1
if ! pgrep -f 'passwall2/bin/xray' >/dev/null 2>&1; then
    xray_alive=0
fi

if [ "$http_code" = "204" ] || [ "$http_code" = "200" ]; then
    # === PROXY OK ===
    log "OK slot=$slot HTTP=$http_code xray=$xray_alive"
    if [ "$xray_alive" = "0" ]; then
        # SOCKS replied but xray missing — alert (don't restart on this alone)
        alert_file='/tmp/vless_mon_xray_alert'
        last_alert=$(cat "$alert_file" 2>/dev/null || echo 0)
        if [ $((now_ts - last_alert)) -ge 1800 ]; then
            atomic_write "$alert_file" "$now_ts"
            send_tg "VLESS Monitor
⚠️ SOCKS answers but xray process missing
Node: $slot
Time: $now"
        fi
    fi
    if [ "$state" = "down" ]; then
        atomic_write "$STATE_FILE" "ok"
        send_tg "VLESS Monitor
✅ Proxy recovered
Node: $slot
Time: $now"
    fi
    atomic_write "$FAIL_FILE" "0"
    rm -f /tmp/vless_mon_manual_fails

    # Passive primary recovery with exponential backoff. Optional: put a node
    # name into /root/vless_primary if you want the monitor to drift back to a
    # preferred node whenever it comes alive again. In the balancer architecture
    # this is normally NOT used (leave the file absent).
    primary=$(cat "$PRIMARY_FILE" 2>/dev/null)
    if [ -n "$primary" ] && [ "$slot" != "$primary" ] && [ -f "$NODES_DIR/$primary" ]; then
        last_check=$(cat $PRIMARY_CHECK_FILE 2>/dev/null || echo 0)
        pbackoff=$(cat $PRIMARY_BACKOFF_FILE 2>/dev/null || echo 0)
        p_interval=$PRIMARY_RECHECK
        i=0; while [ "$i" -lt "$pbackoff" ]; do
            p_interval=$((p_interval * 2))
            [ "$p_interval" -ge "$PRIMARY_BACKOFF_MAX" ] && p_interval=$PRIMARY_BACKOFF_MAX && break
            i=$((i + 1))
        done
        p_elapsed=$((now_ts - last_check))
        if [ "$p_elapsed" -ge "$p_interval" ]; then
            atomic_write "$PRIMARY_CHECK_FILE" "$now_ts"
            # TCP pre-check
            p_addr=$(grep '^addr=' "$NODES_DIR/$primary" | cut -d= -f2- || true)
            p_port=$(grep '^port=' "$NODES_DIR/$primary" | cut -d= -f2- || true)
            p_up=""
            echo | timeout 3 nc "$p_addr" "$p_port" >/dev/null 2>&1 && p_up="1"
            if [ -n "$p_up" ]; then
                log "Primary ($primary) TCP responding, switching back (backoff=$pbackoff, interval=${p_interval}s)"
                apply_node "$primary"
                restart_pw2
                verify=$(test_proxy)
                if [ "$verify" = "204" ] || [ "$verify" = "200" ]; then
                    atomic_write "$SLOT_FILE" "$primary"
                    atomic_write "$PRIMARY_BACKOFF_FILE" "0"
                    log "RESTORED to $primary (HTTP $verify)"
                    send_tg "VLESS Monitor
🔄 Restored to primary ($primary)
Time: $now"
                else
                    pbackoff=$((pbackoff + 1))
                    atomic_write "$PRIMARY_BACKOFF_FILE" "$pbackoff"
                    next_interval=$((p_interval * 2))
                    [ "$next_interval" -ge "$PRIMARY_BACKOFF_MAX" ] && next_interval=$PRIMARY_BACKOFF_MAX
                    log "Primary proxy failed after restore, reverting (next try in ${next_interval}s)"
                    apply_node "$slot"
                    restart_pw2
                fi
            else
                log "Primary passive check: server unreachable (next check in ${p_interval}s)"
            fi
        fi
    fi
else
    # === PROXY FAIL ===
    fails=$((fails + 1))
    atomic_write "$FAIL_FILE" "$fails"
    log "FAIL slot=$slot HTTP=$http_code attempt=$fails xray=$xray_alive"

    if [ "$fails" -ge 2 ]; then
        # Check manual mode
        manual=$(cat /tmp/vless_mon_manual 2>/dev/null || echo 0)
        if [ "$manual" = "1" ]; then
            manual_ts=$(stat -c %Y /tmp/vless_mon_manual 2>/dev/null || echo 0)
            if [ $((now_ts - manual_ts)) -ge 7200 ]; then
                rm -f /tmp/vless_mon_manual /tmp/vless_mon_manual_fails
                log "MANUAL mode expired (2h), resuming auto"
            else
                mfails=$(cat /tmp/vless_mon_manual_fails 2>/dev/null || echo 0)
                mfails=$((mfails + 1))
                if [ "$mfails" -ge 2 ]; then
                    # manual node confirmed dead — drop manual mode, fall
                    # through to the failover logic below
                    rm -f /tmp/vless_mon_manual /tmp/vless_mon_manual_fails
                    log "manual node dead 2 checks — resuming AUTO"
                    send_tg "VLESS Monitor: manual node $slot dead — resuming AUTO mode"
                else
                    atomic_write /tmp/vless_mon_manual_fails "$mfails"
                    log "MANUAL mode active, skip auto-switch ($mfails/2)"
                    atomic_write "$STATE_FILE" "down"
                    send_tg "VLESS Monitor
⚠️ Proxy $slot FAIL (manual mode, no auto-switch)"
                    atomic_write "$FAIL_FILE" "0"
                    exit 0
                fi
            fi
        fi

        last_cd=$(cat $COOLDOWN_FILE 2>/dev/null || echo 0)
        cd_elapsed=$((now_ts - last_cd))

        if [ "$cd_elapsed" -ge "$COOLDOWN" ]; then
            atomic_write "$COOLDOWN_FILE" "$now_ts"
            atomic_write "$STATE_FILE" "down"

            # Collect unique servers and TCP pre-check each (cheap, informative)
            servers=""
            for nf in "$NODES_DIR"/*; do
                [ -f "$nf" ] || continue
                sa=$(grep '^addr=' "$nf" | cut -d= -f2- || true):$(grep '^port=' "$nf" | cut -d= -f2- || true)
                case " $servers " in *" $sa "*) ;; *) servers="$servers $sa" ;; esac
            done
            alive_servers=""
            for sa in $servers; do
                saddr=${sa%:*}; sport=${sa#*:}
                echo | timeout 3 nc "$saddr" "$sport" >/dev/null 2>&1 && alive_servers="$alive_servers $sa"
            done
            log "Alive servers:$alive_servers"

            # Remediation lives in the emergency script (pool refresh ->
            # member re-probe -> single-node pin); it takes its own locks,
            # so the monitor does NOT grab SWITCH_LOCK here.
            log "balancer path down — spawning emergency refresh"
            send_tg "VLESS Monitor
🔴 proxy down (HTTP $http_code), emergency refresh started"
            setsid /root/vless_emergency_refresh.sh >>/tmp/log/vless_emergency.log 2>&1 </dev/null &
            atomic_write "$FAIL_FILE" "0"
        else
            log "COOLDOWN ${cd_elapsed}s/${COOLDOWN}s"
        fi
    fi
fi

# Log rotation
if [ -f "$LOG" ]; then
    lines=$(wc -l < "$LOG")
    if [ "$lines" -gt 300 ]; then
        tail -150 "$LOG" > "${LOG}.tmp" && mv "${LOG}.tmp" "$LOG"
    fi
fi
