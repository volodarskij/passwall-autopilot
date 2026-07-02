#!/bin/sh
# vless_lib.sh — shared config + helpers for the passwall2 autopilot.
# Sourced by vless_sub_refresh.sh, vless_balancer_sync.sh, vless_emergency_refresh.sh.
# NEVER `set -e` in callers — these helpers return non-zero by design.

# --- Site config (secrets + section names) ---
CONF='/root/vless_autopilot.conf'
[ -f "$CONF" ] && . "$CONF"

NODE="${ANCHOR_NODE:-pw_anchor}"   # the single-node uci slot (pin / manual switch)
SHUNT="${SHUNT:-myshunt}"
TG_TOKEN="${TG_TOKEN:-}"
TG_CHAT="${TG_CHAT:-}"
EXCLUDE_COUNTRIES="${EXCLUDE_COUNTRIES:-Russia Kazakhstan Belarus}"

# --- Tunables ---
NODES_DIR='/root/vless_nodes'
SOCKS='socks5h://127.0.0.1:1070'
TEST_URL='https://www.google.com/generate_204'
GLOBAL_JSON='/tmp/etc/passwall2/acl/default/global.json'
XRAY_BIN='/tmp/etc/passwall2/bin/xray'
# Exact command passwall2's own supervisor (monitor.sh) uses for xray; relaunch
# with the same string so the supervisor's pgrep matches and it won't double-launch.
XRAY_RUN_CMD='/tmp/etc/passwall2/bin/xray run -c /tmp/etc/passwall2/acl/default/global.json >/tmp/etc/passwall2/acl/default/global.log'
PW2_MON_LOCK='/tmp/lock/passwall2_monitor.lock'   # passwall2 supervisor gate

COOLDOWN=600              # s — min gap between auto-switches
PROBE_PORT=18074          # temp xray port for candidate probing
PORT1070_WAIT=15          # s — wait for socks after fast (xray-only) restart
PORT1070_WAIT_FULL=160    # s — wait after full passwall2 restart (geoip reload)

# --- State files ---
SLOT_FILE='/tmp/vless_mon_slot'
MANUAL_FILE='/tmp/vless_mon_manual'
SWITCH_CD_FILE='/tmp/vless_switch_cooldown'
SWITCH_LOCK='/tmp/vless_switch.lock'              # cross-script switch gate (mkdir = atomic)

atomic_write() { printf '%s' "$2" > "$1.tmp" && mv "$1.tmp" "$1"; }

is_manual() { [ "$(cat "$MANUAL_FILE" 2>/dev/null || echo 0)" = "1" ]; }

in_cooldown() {
  local last now; last=$(cat "$SWITCH_CD_FILE" 2>/dev/null || echo 0)
  now=$(date +%s); [ $((now - last)) -lt "$COOLDOWN" ]
}

# our switch gate: mkdir is atomic on tmpfs. acquire_lock succeeds once.
acquire_lock() { mkdir "$SWITCH_LOCK" 2>/dev/null; }
release_lock() { rmdir "$SWITCH_LOCK" 2>/dev/null; }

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

test_proxy() {
  curl -s -o /dev/null -w '%{http_code}' -x "$SOCKS" \
    --connect-timeout 8 --max-time 12 "$TEST_URL" 2>/dev/null
}

# TCP reachability of a node file's server
node_tcp_alive() {
  local nf="$1" a p; a=$(grep '^addr=' "$nf"|cut -d= -f2-); p=$(grep '^port=' "$nf"|cut -d= -f2-)
  echo | timeout 3 nc "$a" "$p" >/dev/null 2>&1
}

# Is a node name in the exclude list (domestic/near exits)? 0 = excluded.
node_excluded() {  # node name
  local n="$1" w
  for w in $EXCLUDE_COUNTRIES; do
    case "$n" in *"$w"*) return 0 ;; esac
  done
  return 1
}

# ICMP round-trip (ms) to a host; prints integer ms, or 99999 if unreachable.
# ICMP is NOT redirected by passwall2, so this is a clean direct latency signal
# usable to rank candidate nodes before the (expensive) live probe.
ping_ms() {  # host
  local t; t=$(ping -c 1 -W 1 "$1" 2>/dev/null | grep -oE 'time=[0-9.]+' | head -1 | cut -d= -f2)
  [ -z "$t" ] && { echo 99999; return; }
  awk -v x="$t" 'BEGIN{printf "%.0f", x}'
}

# wait until :1070 listens (arg: max seconds)
wait_1070() {
  local max="$1" w=0
  while [ "$w" -lt "$max" ]; do
    netstat -tln 2>/dev/null | grep -q ':1070 ' && return 0
    sleep 1; w=$((w+1))
  done
  return 1
}

# write node config to uci (Reality + non-Reality) into the anchor slot
apply_node() {
  local nf="$NODES_DIR/$1"; [ -f "$nf" ] || return 1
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
    uci set passwall2.$NODE.ech='0'; uci set passwall2.$NODE.ech_config=''
    uci set passwall2.$NODE.encryption='none'
  else
    uci set passwall2.$NODE.reality='0'
    uci set passwall2.$NODE.reality_publicKey=''; uci set passwall2.$NODE.reality_shortId=''
    uci set passwall2.$NODE.reality_spiderX=''
    uci set passwall2.$NODE.ech='1'; uci set passwall2.$NODE.encryption="${enc:-none}"
    uci set passwall2.$NODE.ech_config="$ech_config"
  fi
  uci commit passwall2
}

# In-place patch of the proxy outbound in global.json. Anchored on the vless
# outbound (which starts at `"protocol": "vless"` and ends at its `"tag"`), so
# DNS/inbound address/port lines are never touched.
patch_outbound() {  # nodefile
  local nf="$1" addr port uuid sni pbk sid
  addr=$(grep '^addr=' "$nf"|cut -d= -f2-); port=$(grep '^port=' "$nf"|cut -d= -f2-)
  uuid=$(grep '^uuid=' "$nf"|cut -d= -f2-); sni=$(grep '^sni=' "$nf"|cut -d= -f2-)
  pbk=$(grep '^pbk=' "$nf"|cut -d= -f2-); sid=$(grep '^sid=' "$nf"|cut -d= -f2-)
  awk -v a="$addr" -v p="$port" -v u="$uuid" -v k="$pbk" -v s="$sni" -v d="$sid" '
    /"protocol": "vless"/ {inblk=1}
    inblk && /"port":/ && !po {sub(/"port": [0-9]+/,"\"port\": "p); po=1}
    inblk && /"id":/ && !id {sub(/"id": "[^"]*"/,"\"id\": \""u"\""); id=1}
    inblk && /"address":/ && !ad {sub(/"address": "[^"]*"/,"\"address\": \""a"\""); ad=1}
    inblk && /"publicKey":/ {sub(/"publicKey": "[^"]*"/,"\"publicKey\": \""k"\"")}
    inblk && /"serverName":/ {sub(/"serverName": "[^"]*"/,"\"serverName\": \""s"\"")}
    inblk && /"shortId":/ {sub(/"shortId": "[^"]*"/,"\"shortId\": \""d"\"")}
    /"tag": "default:Active_/ {inblk=0}
    {print}
  ' "$GLOBAL_JSON" > "$GLOBAL_JSON.new" && mv "$GLOBAL_JSON.new" "$GLOBAL_JSON"
}

# kill every xray, then launch exactly one via the supervisor's command, while
# holding the supervisor gate so monitor.sh can't race a second instance.
restart_xray_only() {
  # trap guarantees the gate is released even if we're killed mid-switch
  # (otherwise the supervisor stops relaunching xray forever — a silent wedge).
  trap 'rm -f "$PW2_MON_LOCK"' EXIT INT TERM
  touch "$PW2_MON_LOCK"
  local p
  for p in $(pgrep -f 'passwall2/bin/xray'); do kill "$p" 2>/dev/null; done
  sleep 1
  for p in $(pgrep -f 'passwall2/bin/xray'); do kill -9 "$p" 2>/dev/null; done
  sleep 1
  eval "nohup $XRAY_RUN_CMD 2>&1 &"
  wait_1070 "$PORT1070_WAIT"; local rc=$?
  rm -f "$PW2_MON_LOCK"
  trap - EXIT INT TERM
  return $rc
}

# Best-effort: remove a leaked supervisor gate left by a killed switch (tmpfs
# clears it on reboot, but between reboots a stale gate wedges xray supervision).
# Safe because our holds are short; if monitor.sh is mid-cycle it re-touches.
clear_stale_pw2_lock() {
  local now; now=$(date +%s)
  if [ -f "$PW2_MON_LOCK" ]; then
    [ $((now - $(date -r "$PW2_MON_LOCK" +%s 2>/dev/null || echo "$now"))) -gt 120 ] && rm -f "$PW2_MON_LOCK"
  fi
  # also drop a leaked switch gate (mkdir-dir) older than any legit switch (~3min full restart)
  if [ -d "$SWITCH_LOCK" ]; then
    [ $((now - $(date -r "$SWITCH_LOCK" +%s 2>/dev/null || echo "$now"))) -gt 300 ] && rmdir "$SWITCH_LOCK" 2>/dev/null
  fi
}

# full passwall2 restart — slow (~2min, geoip reload) but always recovers.
restart_full() {
  /etc/init.d/passwall2 restart >/dev/null 2>&1
  wait_1070 "$PORT1070_WAIT_FULL"
}

# FAST switch (~3-5s) with full-restart fallback. Caller must hold acquire_lock.
_switch_done() {  # node — record success
  atomic_write "$SLOT_FILE" "$1"; atomic_write "$SWITCH_CD_FILE" "$(date +%s)"
}

fast_switch() {  # node
  local node="$1" v reality
  apply_node "$node" || return 1
  reality=$(grep '^reality=' "$NODES_DIR/$node" 2>/dev/null | cut -d= -f2-)
  # Fast path only for Reality nodes AND only if the patched config is valid.
  # patch_outbound rewrites reality fields only, so a TLS/ECH node must go the
  # full-restart path (which regenerates global.json from uci correctly).
  if [ "$reality" = "1" ]; then
    patch_outbound "$NODES_DIR/$node"
    if "$XRAY_BIN" -test -c "$GLOBAL_JSON" >/dev/null 2>&1; then
      restart_xray_only
      v=$(test_proxy)
      if [ "$v" = "204" ] || [ "$v" = "200" ]; then _switch_done "$node"; return 0; fi
    fi
  fi
  # fallback / non-reality: full restart (uci has the node, regenerates correctly)
  restart_full
  v=$(test_proxy)
  if [ "$v" = "204" ] || [ "$v" = "200" ]; then _switch_done "$node"; return 0; fi
  return 1
}

# Quick liveness of a Reality node via a temp xray on PROBE_PORT: rc0 = passes 204.
# Used to pre-verify a candidate before doing a real switch/membership change,
# so we don't waste a real passwall restart on a dead node.
probe_node_live() {  # nodefile
  local nf="$1" addr port uuid sni flow pbk sid fp code xp
  addr=$(grep '^addr=' "$nf"|cut -d= -f2-); port=$(grep '^port=' "$nf"|cut -d= -f2-)
  uuid=$(grep '^uuid=' "$nf"|cut -d= -f2-); sni=$(grep '^sni=' "$nf"|cut -d= -f2-)
  flow=$(grep '^flow=' "$nf"|cut -d= -f2-); pbk=$(grep '^pbk=' "$nf"|cut -d= -f2-)
  sid=$(grep '^sid=' "$nf"|cut -d= -f2-); fp=$(grep '^fp=' "$nf"|cut -d= -f2-); [ -n "$fp" ] || fp=chrome
  cat > /tmp/vless_live.json <<EOF
{"log":{"loglevel":"error"},
 "inbounds":[{"listen":"127.0.0.1","port":${PROBE_PORT},"protocol":"socks","settings":{"udp":true}}],
 "outbounds":[{"protocol":"vless","settings":{"vnext":[{"address":"${addr}","port":${port},
   "users":[{"id":"${uuid}","flow":"${flow:-xtls-rprx-vision}","encryption":"none"}]}]},
   "streamSettings":{"network":"raw","security":"reality",
     "realitySettings":{"publicKey":"${pbk}","shortId":"${sid}","serverName":"${sni}","fingerprint":"${fp}","spiderX":"/"}}}]}
EOF
  killall -q vless_probe_xray 2>/dev/null
  cp "$XRAY_BIN" /tmp/vless_probe_xray 2>/dev/null; chmod +x /tmp/vless_probe_xray
  /tmp/vless_probe_xray run -c /tmp/vless_live.json >/dev/null 2>&1 &
  xp=$!; sleep 2
  code=$(curl -s -o /dev/null -w '%{http_code}' -x socks5h://127.0.0.1:${PROBE_PORT} --connect-timeout 5 --max-time 8 "$TEST_URL" 2>/dev/null)
  kill "$xp" 2>/dev/null; killall -q vless_probe_xray 2>/dev/null
  [ "$code" = "204" ] || [ "$code" = "200" ]
}
