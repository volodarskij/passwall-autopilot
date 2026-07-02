#!/bin/sh
# vless_balancer_sync.sh — keep the balancer's member set in sync with the node
# pool. Hourly (cron). Stable + idempotent: only reloads passwall2 when the member set
# actually changes, so an unchanged pool causes no churn. On a bad reload it rolls back
# to the previous member set, and as a last resort pins default_node to the anchor.
#
# Run from CRON: it restarts passwall2 directly (cron survives the conntrack flush).
# To test over SSH WITHOUT a reload, run `DRYRUN=1 sh vless_balancer_sync.sh`
# (a direct restart over SSH would drop the session and die mid-restart).

set -u
. /root/vless_lib.sh
. /root/vless_balancer_lib.sh
mkdir -p /tmp/log
DRYRUN="${DRYRUN:-0}"

sortset() { echo "$@" | tr ' ' '\n' | sort | tr '\n' ' '; }

# Fingerprint a member set as "id:addr:port" tokens so we reload not only when the
# member NAMES change but also when a pool refresh rotated a kept member's IP
# (same name, new addr) — otherwise the balancer would keep using a dead old IP.
fp_desired() { for id in $1; do n=$(member_name "$id"); f="$NODES_DIR/$n"; [ -f "$f" ] && printf '%s:%s:%s ' "$id" "$(grep '^addr=' "$f"|cut -d= -f2-)" "$(grep '^port=' "$f"|cut -d= -f2-)"; done; }
fp_current() { for id in $1; do printf '%s:%s:%s ' "$id" "$(uci -q get passwall2.$id.address)" "$(uci -q get passwall2.$id.port)"; done; }

prev=$(current_members)
# Emergency path: discard the kept member set so curation re-probes the whole
# pool from scratch ($prev stays for rollback). The staged uci delete is
# reverted on every early exit so it can't leak into someone else's commit.
if [ "${FORCE_REPROBE:-0}" = "1" ]; then
  blog "FORCE_REPROBE: discarding current member set"
  uci -q delete passwall2.$BAL.balancing_node
fi
desired=$(curate_members)

# Fallback pin active? Then even an unchanged member set must be applied,
# because default_node has to be moved back from the anchor to the balancer.
PINNED=0
[ -f "$PIN_FILE" ] && PINNED=1

if [ -z "$desired" ]; then
  blog "curate produced 0 members (pool dead?) — leaving balancer untouched"
  uci -q revert passwall2.$BAL.balancing_node
  exit 0
fi

if [ "$(sortset $(fp_current "$prev"))" = "$(sortset $(fp_desired "$desired"))" ]; then
  if [ "$PINNED" = "0" ]; then
    blog "members + IPs unchanged ($(echo $desired | wc -w)) — no reload"
    uci -q revert passwall2.$BAL.balancing_node
    exit 0
  fi
  blog "members unchanged but fallback pin active — applying anyway to un-pin"
fi

blog "member set change: [$prev] -> [$desired]"
if [ "$DRYRUN" = "1" ]; then
  echo "DRYRUN: would set members to: $desired"
  echo "DRYRUN: (no uci write, no reload)"
  uci -q revert passwall2.$BAL.balancing_node
  exit 0
fi

# Defer if a guard switch / another reload is mid-flight.
if [ -d "$SWITCH_LOCK" ]; then blog "switch in progress, defer"; uci -q revert passwall2.$BAL.balancing_node; exit 0; fi
if ! reload_lock_acquire; then blog "reload lock busy, defer"; uci -q revert passwall2.$BAL.balancing_node; exit 0; fi
trap 'reload_lock_release' EXIT

# upsert desired member sections
for id in $desired; do
  name=$(member_name "$id")
  [ -f "$NODES_DIR/$name" ] || continue
  gen_member_uci "$NODES_DIR/$name"
done
# delete member sections no longer desired
for sec in $(uci show passwall2 2>/dev/null | sed -n "s/^passwall2\.\($NODE_PREFIX[A-Za-z0-9_]*\)=nodes/\1/p"); do
  case " $desired " in *" $sec "*) ;; *) uci -q delete passwall2.$sec ;; esac
done
build_balancer $desired
# un-pin: route the shunt back through the balancer (pinned by a failed sync
# or the emergency script; marker cleared only after a successful validate)
[ "$PINNED" = "1" ] && uci set passwall2.$SHUNT.default_node="$BAL"
uci commit passwall2

# direct restart (cron-safe) + validate
/etc/init.d/passwall2 restart >/dev/null 2>&1
if balancer_validate; then
  unpin_note=""
  if [ "$PINNED" = "1" ]; then rm -f "$PIN_FILE"; unpin_note=" (unpinned)"; fi
  blog "synced OK: members=$desired$unpin_note"
  send_tg "VLESS Balancer
🔄 members updated ($(echo $desired|wc -w)): $(for i in $desired; do member_name "$i"; printf ' '; done)$unpin_note"
  exit 0
fi

# rollback to previous member set
blog "validate FAILED -> rollback to previous members"
if [ -n "$prev" ]; then
  for id in $prev; do name=$(member_name "$id"); [ -f "$NODES_DIR/$name" ] && gen_member_uci "$NODES_DIR/$name"; done
  build_balancer $prev
  uci commit passwall2
  /etc/init.d/passwall2 restart >/dev/null 2>&1
  if balancer_validate; then
    # balancer healthy again (default_node already moved back if we were pinned)
    rm -f "$PIN_FILE"
    blog "rolled back to previous members OK"
    send_tg "VLESS Balancer ⚠️ member update failed, rolled back to previous set"
    exit 0
  fi
fi

# last resort: pin default_node to the anchor single node (marker makes the
# next healthy sync move default_node back to the balancer automatically).
# Seed the anchor slot with the best curated member first — on a fresh install
# the anchor is a placeholder until something real is applied into it.
blog "rollback FAILED -> pin default_node=$ANCHOR"
first=$(member_name "$(echo $desired | awk '{print $1}')")
[ -f "$NODES_DIR/$first" ] && apply_node "$first"
uci set passwall2.$SHUNT.default_node="$ANCHOR"
uci commit passwall2
touch "$PIN_FILE"
/etc/init.d/passwall2 restart >/dev/null 2>&1
send_tg "VLESS Balancer 🔴 balancer unhealthy, pinned default_node=$ANCHOR (auto-revert on next healthy sync)"
