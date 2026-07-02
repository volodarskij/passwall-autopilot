#!/bin/sh
# vless_balancer_lib.sh — shared helpers for the Xray balancer (passwall2 native
# `_balancing`). Sourced by vless_balancer_sync.sh. set -u only (never -e: helpers
# return non-zero by design). Requires /root/vless_lib.sh sourced first
# (provides ping_ms, probe_node_live, node_tcp_alive, node_excluded, send_tg,
# atomic_write, NODES_DIR, NODE, SHUNT).
#
# How passwall2 `_balancing` actually works (verified on luci-app-passwall2 26.x,
# util_xray.lua gen_outbound): the `_balancing` node is run as a SEPARATE nested
# xray instance (app.sh run_socks); its balancer/burstObservatory config lives in
# /tmp/etc/passwall2/global_<BAL>_<port>.json (NOT the main global.json), and the main
# xray forwards to it via socks. So: multiple xray processes is NORMAL here, and
# validation must inspect the nested config file, not global.json.

set -u

BAL="${BAL:-bal_foreign}"         # the _balancing node section name (from conf)
NODE_PREFIX='bal_m_'              # member node section prefix; id = bal_m_<poolname>
ANCHOR="$NODE"                    # rollback anchor = the single-node slot (vless_lib)
N_MEMBERS="${N_MEMBERS:-8}"       # target balancer member count (from conf)
RELOAD_LOCK='/tmp/vless_pw2_reload.lock'   # serialize ALL balancer reloads
PIN_FILE='/tmp/vless_fallback_pinned'      # marker: default_node pinned off the balancer
BAL_LOG='/tmp/log/vless_balancer.log'
# Curation quality knobs. Mobile/LTE exits (name matches VOLATILE_PAT) die within
# minutes — they must be a last resort, not the first pick.
VOLATILE_PAT='LTE'                # substring marking a volatile (mobile) node class
PENALTY_FILE='/tmp/vless_node_penalty'     # "name epoch" per line: recently-died nodes
PENALTY_TTL=1800                  # s — a node that died < 30 min ago is deprioritised

blog() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$BAL_LOG"; }

# Record that a node just failed liveness (so curation deprioritises it for TTL).
penalise_node() { echo "$1 $(date +%s)" >> "$PENALTY_FILE"; }

# 0 (true) if $1 has a penalty record younger than PENALTY_TTL.
node_penalized() {  # node name
  [ -f "$PENALTY_FILE" ] || return 1
  local now line ts; now=$(date +%s)
  while read -r pname ts; do
    [ "$pname" = "$1" ] || continue
    [ -n "$ts" ] || continue
    [ $((now - ts)) -lt "$PENALTY_TTL" ] && return 0
  done < "$PENALTY_FILE"
  return 1
}

# Drop penalty records older than TTL so the file can't grow unbounded.
prune_penalty() {
  [ -f "$PENALTY_FILE" ] || return 0
  local now ts tmp; now=$(date +%s); tmp="$PENALTY_FILE.tmp.$$"
  while read -r pname ts; do
    [ -n "$ts" ] || continue
    [ $((now - ts)) -lt "$PENALTY_TTL" ] && printf '%s %s\n' "$pname" "$ts"
  done < "$PENALTY_FILE" > "$tmp" 2>/dev/null
  mv "$tmp" "$PENALTY_FILE" 2>/dev/null || rm -f "$tmp"
}

# --- reload lock (mkdir is atomic on tmpfs) ---
reload_lock_acquire() { mkdir "$RELOAD_LOCK" 2>/dev/null; }
reload_lock_release() { rmdir "$RELOAD_LOCK" 2>/dev/null; }

# member id <-> pool node name
member_id()   { printf '%s%s' "$NODE_PREFIX" "$(basename "$1")"; }   # poolfile -> id
member_name() { echo "${1#$NODE_PREFIX}"; }                          # id -> poolname

# Write one passwall2 member node section from a pool node file (idempotent).
gen_member_uci() {  # poolfile
  local f="$1" id; id=$(member_id "$f")
  local addr port uuid sni flow fp pbk sid
  addr=$(grep '^addr=' "$f"|cut -d= -f2-); port=$(grep '^port=' "$f"|cut -d= -f2-)
  uuid=$(grep '^uuid=' "$f"|cut -d= -f2-); sni=$(grep '^sni=' "$f"|cut -d= -f2-)
  flow=$(grep '^flow=' "$f"|cut -d= -f2-); fp=$(grep '^fp=' "$f"|cut -d= -f2-)
  pbk=$(grep '^pbk=' "$f"|cut -d= -f2-); sid=$(grep '^sid=' "$f"|cut -d= -f2-)
  uci set passwall2.$id=nodes
  uci set passwall2.$id.type='Xray'
  uci set passwall2.$id.protocol='vless'
  uci set passwall2.$id.remarks="Bal_$(basename "$f")"
  uci set passwall2.$id.address="$addr"
  uci set passwall2.$id.port="$port"
  uci set passwall2.$id.uuid="$uuid"
  uci set passwall2.$id.encryption='none'
  uci set passwall2.$id.tls='1'
  uci set passwall2.$id.transport='raw'
  uci set passwall2.$id.utls='1'
  uci set passwall2.$id.fingerprint="${fp:-chrome}"
  uci set passwall2.$id.flow="${flow:-xtls-rprx-vision}"
  uci set passwall2.$id.reality='1'
  uci set passwall2.$id.tls_serverName="$sni"
  uci set passwall2.$id.reality_publicKey="$pbk"
  uci set passwall2.$id.reality_shortId="$sid"
  uci set passwall2.$id.reality_spiderX='/'
  uci set passwall2.$id.ech='0'
}

# List the current balancer member ids (space-separated).
current_members() { uci -q get passwall2.$BAL.balancing_node 2>/dev/null; }

# Stable curation: keep current members whose pool file still exists AND is TCP-alive,
# then fill up to N_MEMBERS with the best live, non-domestic Reality pool nodes not
# already in. Candidates are ranked by a composite key — class, then recent-death
# penalty, then ICMP — so stable exits are picked before recently-dead ones, and the
# volatile (mobile/LTE) class is taken only as a last resort. Prints the desired member
# id list (space-separated). Stable between pool refreshes, so the sync is idempotent.
curate_members() {
  : "${NODES_DIR:?}"
  prune_penalty
  local keep='' id name f n=0
  for id in $(current_members); do
    name=$(member_name "$id")
    [ -f "$NODES_DIR/$name" ] || continue          # pool file gone -> drop member
    node_tcp_alive "$NODES_DIR/$name" || { blog "drop $id (tcp dead)"; penalise_node "$name"; continue; }
    keep="$keep $id"; n=$((n+1))
  done
  if [ "$n" -lt "$N_MEMBERS" ]; then
    local ranked dn cls pen
    # Composite sort key: class (stable=0 / volatile=1), then penalty (clean=0 /
    # recently-died=1), then ICMP ms. Lower wins on every field.
    ranked=$(for f in "$NODES_DIR"/*; do
      [ -f "$f" ] || continue
      dn=$(basename "$f")
      node_excluded "$dn" && continue
      [ "$(grep '^reality=' "$f"|cut -d= -f2-)" = "1" ] || continue
      case " $keep " in *" $(member_id "$f") "*) continue ;; esac   # already kept
      cls=0; case "$dn" in *"$VOLATILE_PAT"*) cls=1 ;; esac
      pen=0; node_penalized "$dn" && pen=1
      printf '%s\t%s\t%s\t%s\n' "$cls" "$pen" "$(ping_ms "$(grep '^addr=' "$f"|cut -d= -f2-)")" "$f"
    done | sort -k1,1n -k2,2n -k3,3n | cut -f4-)
    for f in $ranked; do
      [ "$n" -ge "$N_MEMBERS" ] && break
      # Don't penalise on a probe miss: probe_node_live shares one temp port
      # and a slow Reality handshake, so it false-fails under concurrent
      # curation. Only a TCP-dead kept member (above) is a reliable death signal.
      probe_node_live "$f" || continue              # only add verified-live new members
      keep="$keep $(member_id "$f")"; n=$((n+1))
    done
  fi
  echo $keep
}

# Write the balancer _balancing node for the given member ids (first = fallback).
build_balancer() {  # $@ = member ids
  local fb="$1" id
  uci set passwall2.$BAL=nodes
  uci set passwall2.$BAL.type='Xray'
  uci set passwall2.$BAL.remarks='Bal_Foreign'
  uci set passwall2.$BAL.protocol='_balancing'
  uci set passwall2.$BAL.node_add_mode='manual'
  uci set passwall2.$BAL.balancingStrategy='leastLoad'
  uci set passwall2.$BAL.expected='2'
  uci set passwall2.$BAL.fallback_node="$fb"
  uci set passwall2.$BAL.useCustomProbeUrl='1'
  uci set passwall2.$BAL.probeUrl='https://www.google.com/generate_204'
  uci set passwall2.$BAL.probeInterval='1m'
  uci -q delete passwall2.$BAL.balancing_node
  for id in "$@"; do uci add_list passwall2.$BAL.balancing_node="$id"; done
}

# Detached passwall2 restart (survives the SSH/conntrack drop; cron is unaffected).
pw2_restart_detached() {
  setsid sh -c '/etc/init.d/passwall2 restart' >/tmp/pw2_balancer_restart.log 2>&1 </dev/null &
}

# Wait for socks + geoip settle, then validate the balancer is live.
# Checks the NESTED balancer config (global_<BAL>_*.json), not global.json, plus a 204.
balancer_validate() {
  wait_1070 "$PORT1070_WAIT_FULL" || { blog "validate: :1070 never came up"; return 1; }
  sleep 45                                          # geoip/nft settle
  local nested code
  nested=$(grep -rl burstObservatory /tmp/etc/passwall2/ 2>/dev/null | grep "$BAL" | head -1)
  [ -n "$nested" ] || { blog "validate: no nested balancer config for $BAL"; return 1; }
  code=$(test_proxy)
  [ "$code" = "204" ] || [ "$code" = "200" ] || { blog "validate: proxy code=$code"; return 1; }
  return 0
}
