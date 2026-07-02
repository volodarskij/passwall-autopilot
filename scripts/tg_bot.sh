#!/bin/sh
# Telegram Bot for VLESS node management — Inline keyboard UI
# Runs as a procd daemon (see openwrt/vless_tg_bot.init), polls via SOCKS5 proxy
# Nodes loaded dynamically from /root/vless_nodes/

set -eu
set -o pipefail 2>/dev/null || true

# Atomic write helper
atomic_write() {
    printf '%s' "$2" > "$1.tmp" && mv "$1.tmp" "$1"
}

CONF='/root/vless_autopilot.conf'
[ -f "$CONF" ] && . "$CONF"
TOKEN="${TG_TOKEN:-}"
CHAT_ID="${TG_CHAT:-}"
NODE="${ANCHOR_NODE:-pw_anchor}"
SHUNT="${SHUNT:-myshunt}"
if [ -z "$TOKEN" ] || [ -z "$CHAT_ID" ]; then
    echo "tg_bot: TG_TOKEN/TG_CHAT not set in $CONF — exiting"
    exit 0
fi

PROXY='socks5h://127.0.0.1:1070'
API="https://api.telegram.org/bot${TOKEN}"

NODES_DIR='/root/vless_nodes'
SOCKS='socks5h://127.0.0.1:1070'
TEST_URL='https://www.google.com/generate_204'
SLOT_FILE='/tmp/vless_mon_slot'
STATE_FILE='/tmp/vless_mon_state'
FAIL_FILE='/tmp/vless_mon_fails'
MANUAL_FILE='/tmp/vless_mon_manual'
OFFSET_FILE='/tmp/tg_bot_offset'
BOT_LOG='/tmp/log/tg_bot.log'
MSG_ID_FILE='/tmp/tg_bot_msg_id'
LAST_NODES_FILE='/tmp/tg_bot_last_nodes'  # space-separated recent nodes (newest first)

# Static keyboards
IK_LOGS='{"inline_keyboard":[[{"text":"📋 All","callback_data":"log_all"},{"text":"📋 30min","callback_data":"log_30"},{"text":"📋 5min","callback_data":"log_5"}],[{"text":"⬅ Back","callback_data":"main"}]]}'

# Build main keyboard dynamically — includes quick-switch row to last 2 used nodes.
build_main_kb() {
    local current_slot="$1"
    local quick_row=""
    if [ -f "$LAST_NODES_FILE" ]; then
        local raw shown=0 n
        raw=$(cat "$LAST_NODES_FILE" 2>/dev/null || echo "")
        for n in $raw; do
            [ "$n" = "$current_slot" ] && continue
            [ -f "$NODES_DIR/$n" ] || continue
            [ -n "$quick_row" ] && quick_row="${quick_row},"
            quick_row="${quick_row}{\"text\":\"⚡ $n\",\"callback_data\":\"sw_$n\"}"
            shown=$((shown + 1))
            [ "$shown" -ge 2 ] && break
        done
    fi
    if [ -n "$quick_row" ]; then
        printf '{"inline_keyboard":[[%s],[{"text":"📊 Status","callback_data":"status"},{"text":"🔍 Scan","callback_data":"scan"}],[{"text":"🌍 Location","callback_data":"location"},{"text":"📋 Logs","callback_data":"logs"}]]}' "$quick_row"
    else
        printf '%s' '{"inline_keyboard":[[{"text":"📊 Status","callback_data":"status"},{"text":"🔍 Scan","callback_data":"scan"}],[{"text":"🌍 Location","callback_data":"location"},{"text":"📋 Logs","callback_data":"logs"}]]}'
    fi
}

# Update recent-nodes list (newest first, max 4 entries) — atomically.
update_recent_nodes() {
    local node="$1"
    [ -n "$node" ] || return 0
    local existing new entry count=0
    existing=$(cat "$LAST_NODES_FILE" 2>/dev/null || echo "")
    new="$node"
    for entry in $existing; do
        [ "$entry" = "$node" ] && continue
        new="$new $entry"
        count=$((count + 1))
        [ "$count" -ge 3 ] && break
    done
    atomic_write "$LAST_NODES_FILE" "$new"
}

mkdir -p /tmp/log

# --- Node functions ---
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

# Manual switch routes everything through the anchor slot until Auto is pressed.
restart_pw2() {
    uci set passwall2.$SHUNT.default_node="$NODE"
    uci set passwall2.@global[0].node=$SHUNT
    uci commit passwall2
    /etc/init.d/passwall2 restart >/dev/null 2>&1 || true
    local waited=0
    while [ "$waited" -lt 160 ]; do
        if netstat -tln 2>/dev/null | grep -q ':1070 '; then
            break
        fi
        sleep 2
        waited=$((waited + 2))
    done
    sleep 3
}

# Auto mode: route the shunt back through the balancer.
restore_balancer() {
    uci set passwall2.$SHUNT.default_node="${BAL:-bal_foreign}"
    uci commit passwall2
    /etc/init.d/passwall2 restart >/dev/null 2>&1 || true
}

test_proxy() {
    curl -s -o /dev/null -w '%{http_code}' -x "$SOCKS" --connect-timeout 8 --max-time 12 "$TEST_URL" 2>/dev/null
}

# Build dynamic nodes keyboard
build_nodes_kb() {
    local btns=""
    local count=0
    local row=""
    for nf in "$NODES_DIR"/*; do
        [ -f "$nf" ] || continue
        local n=$(basename "$nf")
        [ -n "$row" ] && row="${row},"
        row="${row}{\"text\":\"$n\",\"callback_data\":\"sw_$n\"}"
        count=$((count + 1))
        if [ "$count" -ge 3 ]; then
            [ -n "$btns" ] && btns="${btns},"
            btns="${btns}[$row]"
            row=""
            count=0
        fi
    done
    if [ -n "$row" ]; then
        [ -n "$btns" ] && btns="${btns},"
        btns="${btns}[$row]"
    fi
    [ -n "$btns" ] && btns="${btns},"
    echo "{\"inline_keyboard\":[${btns}[{\"text\":\"🔄 Auto\",\"callback_data\":\"auto\"},{\"text\":\"⬅ Back\",\"callback_data\":\"main\"}]]}"
}

# --- Telegram functions ---
tg_post() {
    curl -s -x "$PROXY" --connect-timeout 10 --max-time 15 \
        -X POST "${API}/$1" \
        -H "Content-Type: application/json" \
        -d "$2" 2>/dev/null || true
}

answer_cb() {
    tg_post "answerCallbackQuery" "{\"callback_query_id\":\"$1\"}" >/dev/null || true
}

send_inline() {
    tg_post "sendMessage" "{\"chat_id\":${CHAT_ID},\"text\":\".\",\"reply_markup\":{\"remove_keyboard\":true}}" >/dev/null || true
    local text="$1"
    local kb="$2"
    local resp mid
    resp=$(tg_post "sendMessage" "{\"chat_id\":${CHAT_ID},\"text\":\"${text}\",\"reply_markup\":${kb}}" || echo "")
    mid=$(echo "$resp" | jsonfilter -e '@.result.message_id' 2>/dev/null || echo "")
    [ -n "$mid" ] && atomic_write "$MSG_ID_FILE" "$mid"
}

edit_inline() {
    local text="$1"
    local kb="$2"
    local mid
    mid=$(cat $MSG_ID_FILE 2>/dev/null || echo "")
    if [ -n "$mid" ]; then
        tg_post "editMessageText" "{\"chat_id\":${CHAT_ID},\"message_id\":${mid},\"text\":\"${text}\",\"reply_markup\":${kb}}" >/dev/null || true
    else
        send_inline "$text" "$kb"
    fi
}

send_file() {
    curl -s -x "$PROXY" --connect-timeout 15 --max-time 30 \
        -X POST "${API}/sendDocument" \
        -F "chat_id=${CHAT_ID}" \
        -F "document=@${1}" \
        -F "caption=${2:-}" \
        >/dev/null 2>&1
}

get_updates() {
    local offset
    offset=$(cat $OFFSET_FILE 2>/dev/null || echo 0)
    curl -s -x "$PROXY" --connect-timeout 10 --max-time 40 \
        "${API}/getUpdates?offset=${offset}&timeout=30&allowed_updates=%5B%22message%22%2C%22callback_query%22%5D" 2>/dev/null || true
}

# --- Handlers ---
do_main() {
    local slot code st
    slot=$(cat $SLOT_FILE 2>/dev/null || echo "?")
    code=$(test_proxy || true)
    st="OK"
    if [ "$code" != "204" ] && [ "$code" != "200" ]; then
        st="FAIL"
    fi
    edit_inline "VLESS Control Panel\\nNode: ${slot} | Proxy: ${st}" "$(build_main_kb "$slot")"
}

do_status() {
    local slot state fails manual addr port up mode code pst
    slot=$(cat $SLOT_FILE 2>/dev/null || echo "?")
    state=$(cat $STATE_FILE 2>/dev/null || echo "?")
    fails=$(cat $FAIL_FILE 2>/dev/null || echo 0)
    manual=$(cat $MANUAL_FILE 2>/dev/null || echo 0)
    addr=$(uci get passwall2.$NODE.address 2>/dev/null || echo "")
    port=$(uci get passwall2.$NODE.port 2>/dev/null || echo "")
    up=$(uptime | sed 's/.*up /up /' | sed 's/,.*load.*//' || echo "")
    mode="auto"
    [ "$manual" = "1" ] && mode="MANUAL"
    code=$(test_proxy || true)
    pst="FAIL"
    if [ "$code" = "204" ] || [ "$code" = "200" ]; then
        pst="OK"
    fi
    edit_inline "Node: ${slot}\\nServer: ${addr}:${port}\\nProxy: ${pst} (HTTP ${code})\\nState: ${state} | Fails: ${fails}\\nMode: ${mode}\\nRouter: ${up}" "$(build_main_kb "$slot")"
}

do_scan() {
    local slot results sa sp key status proxy_code pst nf
    slot=$(cat $SLOT_FILE 2>/dev/null || echo "?")
    edit_inline "Scanning..." "$(build_main_kb "$slot")"
    results=""
    for nf in "$NODES_DIR"/*; do
        [ -f "$nf" ] || continue
        sa=$(grep '^addr=' "$nf" | cut -d= -f2- || echo "")
        sp=$(grep '^port=' "$nf" | cut -d= -f2- || echo "")
        key="$sa:$sp"
        # Skip duplicates
        if echo "$results" | grep -q "$key"; then
            continue
        fi
        status="DOWN"
        echo | timeout 3 nc "$sa" "$sp" >/dev/null 2>&1 && status="UP"
        results="${results}${key}: ${status}\\n"
    done
    proxy_code=$(test_proxy || true)
    pst="FAIL"
    if [ "$proxy_code" = "204" ] || [ "$proxy_code" = "200" ]; then
        pst="OK"
    fi
    edit_inline "Scan results:\\n${results}\\nActive: ${slot} | Proxy: ${pst}" "$(build_main_kb "$slot")"
}

do_location() {
    local slot=$(cat $SLOT_FILE 2>/dev/null || echo "?")
    local manual=$(cat $MANUAL_FILE 2>/dev/null || echo 0)
    local mode="auto"
    [ "$manual" = "1" ] && mode="MANUAL"
    local kb=$(build_nodes_kb)
    edit_inline "Select node:\\nActive: ${slot} | Mode: ${mode}" "$kb"
}

do_switch() {
    local target="$1"
    local kb
    kb=$(build_nodes_kb)
    if [ ! -f "$NODES_DIR/$target" ]; then
        edit_inline "Unknown node: ${target}" "$kb"
        return
    fi
    # Remember previous slot for quick-switch buttons (before overwriting SLOT_FILE)
    local prev_slot
    prev_slot=$(cat $SLOT_FILE 2>/dev/null || echo "")
    # Take the shared switch gate so we can't race the monitor/sync.
    if ! mkdir /tmp/vless_switch.lock 2>/dev/null; then
        edit_inline "Switch already in progress — try again in a moment" "$kb"
        return
    fi
    edit_inline "Switching to ${target}..." "$kb"
    apply_node "$target" || true
    restart_pw2 || true
    local code
    code=$(test_proxy || true)
    atomic_write "$SLOT_FILE" "$target"
    atomic_write "$MANUAL_FILE" "1"
    atomic_write "$FAIL_FILE" "0"
    # Push previous node to recent list (so quick-switch back is one click)
    if [ -n "$prev_slot" ] && [ "$prev_slot" != "?" ] && [ "$prev_slot" != "$target" ]; then
        update_recent_nodes "$prev_slot"
    fi
    date +%s > /tmp/vless_switch_cooldown
    rmdir /tmp/vless_switch.lock 2>/dev/null
    if [ "$code" = "204" ] || [ "$code" = "200" ]; then
        atomic_write "$STATE_FILE" "ok"
        edit_inline "Switched to ${target} — OK" "$kb"
    else
        atomic_write "$STATE_FILE" "down"
        edit_inline "Switched to ${target} — FAIL (HTTP ${code})" "$kb"
    fi
}

do_auto() {
    rm -f $MANUAL_FILE
    local kb
    kb=$(build_nodes_kb)
    edit_inline "Auto mode: routing back through the balancer..." "$kb"
    restore_balancer || true
    edit_inline "Auto mode enabled (balancer)" "$kb"
}

do_logs_menu() {
    edit_inline "Select log period:" "$IK_LOGS"
}

do_logs() {
    local period="$1"
    local logfile="/tmp/etc/passwall2/acl/default/global.log"
    local tmpfile="/tmp/tg_bot_log_export.txt"
    local monlog="/tmp/log/vless_monitor.log"
    if [ ! -f "$logfile" ]; then
        edit_inline "No Xray log found" "$IK_LOGS"
        return
    fi
    case "$period" in
        all)
            echo "=== Xray Log ($(wc -l < "$logfile") lines) ===" > "$tmpfile"
            cat "$logfile" >> "$tmpfile"
            [ -f "$monlog" ] && { echo ""; echo "=== Monitor ==="; cat "$monlog"; } >> "$tmpfile"
            send_file "$tmpfile" "Full logs"
            edit_inline "Logs sent as file" "$IK_LOGS"
            ;;
        30min)
            tail -200 "$logfile" > "$tmpfile"
            [ -f "$monlog" ] && { echo ""; echo "=== Monitor ==="; tail -20 "$monlog"; } >> "$tmpfile"
            local lines=$(wc -l < "$tmpfile")
            send_file "$tmpfile" "Last ~30min ($lines lines)"
            edit_inline "Logs sent as file" "$IK_LOGS"
            ;;
        5min)
            tail -30 "$logfile" > "$tmpfile"
            [ -f "$monlog" ] && { echo ""; echo "=== Monitor ==="; tail -5 "$monlog"; } >> "$tmpfile"
            send_file "$tmpfile" "Last ~5min"
            edit_inline "Logs sent as file" "$IK_LOGS"
            ;;
    esac
    rm -f "$tmpfile"
}

# --- Logger ---
log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> $BOT_LOG
    if [ -f "$BOT_LOG" ]; then
        local lines
        lines=$(wc -l < "$BOT_LOG" || echo 0)
        if [ "$lines" -gt 200 ]; then
            tail -100 "$BOT_LOG" > "${BOT_LOG}.tmp" && mv "${BOT_LOG}.tmp" "$BOT_LOG"
        fi
    fi
}

# --- Main loop ---
log "Bot starting (inline mode, dynamic nodes)"

while true; do
    RESPONSE=$(get_updates)
    if [ -z "$RESPONSE" ]; then
        log "Empty response, sleeping 15s"
        sleep 15
        continue
    fi

    ok=$(echo "$RESPONSE" | jsonfilter -e '@.ok' 2>/dev/null || echo "")
    if [ "$ok" != "true" ] && [ "$ok" != "1" ]; then
        log "API error"
        sleep 15
        continue
    fi

    count=$(echo "$RESPONSE" | jsonfilter -l1 -e '@.result[*]' 2>/dev/null | wc -l || echo 0)
    [ "$count" = "0" ] && continue

    i=0
    while [ "$i" -lt "$count" ]; do
        update_id=$(echo "$RESPONSE" | jsonfilter -e "@.result[$i].update_id" 2>/dev/null || echo "")
        [ -n "$update_id" ] && atomic_write "$OFFSET_FILE" "$((update_id + 1))"

        # Check for callback_query (inline button press)
        cb_id=$(echo "$RESPONSE" | jsonfilter -e "@.result[$i].callback_query.id" 2>/dev/null || echo "")
        if [ -n "$cb_id" ]; then
            cb_from=$(echo "$RESPONSE" | jsonfilter -e "@.result[$i].callback_query.from.id" 2>/dev/null || echo "")
            cb_data=$(echo "$RESPONSE" | jsonfilter -e "@.result[$i].callback_query.data" 2>/dev/null || echo "")
            cb_msg_id=$(echo "$RESPONSE" | jsonfilter -e "@.result[$i].callback_query.message.message_id" 2>/dev/null || echo "")
            [ -n "$cb_msg_id" ] && atomic_write "$MSG_ID_FILE" "$cb_msg_id"

            answer_cb "$cb_id"

            if [ "$cb_from" != "$CHAT_ID" ]; then
                log "Ignored cb from $cb_from"
                i=$((i + 1)); continue
            fi

            log "Callback: $cb_data"
            case "$cb_data" in
                main) do_main ;;
                status) do_status ;;
                scan) do_scan ;;
                location) do_location ;;
                logs) do_logs_menu ;;
                log_all) do_logs all ;;
                log_30) do_logs 30min ;;
                log_5) do_logs 5min ;;
                auto) do_auto ;;
                sw_*) do_switch "${cb_data#sw_}" ;;
            esac

            i=$((i + 1)); continue
        fi

        # Check for text message (/start)
        chat_id=$(echo "$RESPONSE" | jsonfilter -e "@.result[$i].message.chat.id" 2>/dev/null || echo "")
        text=$(echo "$RESPONSE" | jsonfilter -e "@.result[$i].message.text" 2>/dev/null || echo "")

        if [ "$chat_id" = "$CHAT_ID" ]; then
            log "Message: $text"
            send_inline "VLESS Control Panel" "$(build_main_kb "$(cat $SLOT_FILE 2>/dev/null || echo "?")")"
        fi

        i=$((i + 1))
    done
done
