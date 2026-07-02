#!/bin/sh
# vless_emergency_refresh.sh — the monitor's remediation path when the balancer
# socks path (:1070) is down. Providers rotate keys/IPs sub-daily, so a
# "dead" balancer is usually just a stale pool. Escalates in order:
#   1. pool refresh (/root/vless_sub_refresh.sh — it chains balancer_sync);
#   2. forced member re-probe (FORCE_REPROBE=1 vless_balancer_sync.sh) — drops
#      the kept member set so curation re-probes the whole pool from scratch;
#   3. last-resort single-node pin: first live pool node is applied to the
#      anchor slot and default_node is pinned to it; /tmp/vless_fallback_pinned
#      makes the next healthy balancer sync auto-revert the pin;
#   4. nothing alive -> red alert.
# Spawned detached (setsid) by vless_monitor.sh, output redirected to
# /tmp/log/vless_emergency.log. Busybox ash, set -u only (NEVER -e: helpers
# return non-zero by design).

set -u
. /root/vless_lib.sh            # test_proxy, wait_1070, probe_node_live, apply_node,
                                # ping_ms, node_excluded, send_tg, atomic_write, ...
. /root/vless_balancer_lib.sh   # BAL, ANCHOR, PIN_FILE, blog, pw2_restart_detached
mkdir -p /tmp/log

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

CD_FILE='/tmp/vless_emergency_cd'
LOCK_DIR='/tmp/vless_emergency.lock'
EMERGENCY_COOLDOWN=900

# --- cooldown: at most one emergency run per 15 min ---
last=$(cat "$CD_FILE" 2>/dev/null || echo 0)
now=$(date +%s)
if [ $((now - last)) -lt "$EMERGENCY_COOLDOWN" ]; then
  log "SKIP: cooldown ($((now - last))s/${EMERGENCY_COOLDOWN}s)"
  exit 0
fi

# --- lock (mkdir is atomic); a lock dir older than 20 min is stale ---
[ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +20 2>/dev/null)" ] && rmdir "$LOCK_DIR" 2>/dev/null
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  log "SKIP: another emergency run in progress"
  exit 0
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null' EXIT INT TERM
atomic_write "$CD_FILE" "$now"

proxy_ok() {  # rc0 when the :1070 path answers 204/200
  local code; code=$(test_proxy)
  [ "$code" = "204" ] || [ "$code" = "200" ]
}

# --- Step 1: pool refresh (chains into balancer_sync with its own validate) ---
log "step 1: pool refresh"
/root/vless_sub_refresh.sh
wait_1070 "$PORT1070_WAIT_FULL" || true
if proxy_ok; then
  log "recovered via pool refresh"
  send_tg "VLESS Emergency: recovered via pool refresh"
  exit 0
fi

# --- Step 2: forced member re-probe ---
log "step 2: forced member re-probe"
FORCE_REPROBE=1 /root/vless_balancer_sync.sh
wait_1070 "$PORT1070_WAIT_FULL" || true
if proxy_ok; then
  log "recovered via member re-probe"
  send_tg "VLESS Emergency: recovered via member re-probe"
  exit 0
fi

# --- Step 3: last resort — pin the first live pool node to the anchor slot ---
log "step 3: balancer dead — probing pool for a single node to pin"
cands=$(for nf in "$NODES_DIR"/*; do
  [ -f "$nf" ] || continue
  dn=$(basename "$nf")
  node_excluded "$dn" && continue
  [ "$(grep '^reality=' "$nf" 2>/dev/null|cut -d= -f2-)" = "1" ] || continue
  printf '%s\t%s\n' "$(ping_ms "$(grep '^addr=' "$nf"|cut -d= -f2-)")" "$dn"
done | sort -n | cut -f2-)
tried=0
for dn in $cands; do
  tried=$((tried + 1)); [ "$tried" -gt 5 ] && break
  if ! probe_node_live "$NODES_DIR/$dn"; then
    log "  pin probe: $dn dead, next"
    continue
  fi
  log "  pin: $dn passed probe, applying to $ANCHOR"
  apply_node "$dn" || continue
  uci set passwall2.$SHUNT.default_node="$ANCHOR"
  uci commit passwall2
  touch "$PIN_FILE"
  atomic_write "$SLOT_FILE" "$dn"
  # detached restart (conntrack flush won't kill it) + socks/geoip settle
  pw2_restart_detached
  wait_1070 "$PORT1070_WAIT_FULL" || true
  sleep 45
  if proxy_ok; then
    log "pinned single node $dn (auto-revert on next healthy sync)"
    send_tg "⚠️ VLESS Emergency: balancer dead, pinned single node $dn (auto-revert on next healthy sync)"
    exit 0
  fi
  log "  pin: $dn did not verify after restart, next"
done

# --- Step 4: nothing worked ---
pool_n=$(ls "$NODES_DIR" 2>/dev/null | wc -l)
log "FAILED: nothing alive in pool of $pool_n nodes"
send_tg "🔴 VLESS Emergency: nothing alive in pool of $pool_n nodes — provider outage?"
exit 1
