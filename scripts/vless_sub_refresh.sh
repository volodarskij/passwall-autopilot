#!/bin/sh
# vless_sub_refresh.sh — keep /root/vless_nodes/ fresh from the subscriptions
# (providers rotate server IPs/keys over days). Fetches each sub with the
# enrolled HWID, parses vless:// Reality links, prunes excluded countries,
# dedups, atomically swaps the pool, then triggers the balancer member-sync.
# Pure busybox (no python).
#
# Run from CRON. Test over SSH with `DRYRUN=1 sh vless_sub_refresh.sh` (parses +
# stages but does NOT swap or reload).
#
# Secrets (HWID + sub URLs) live in /root/vless_autopilot.conf (chmod 600, NOT in git).

set -u
. /root/vless_lib.sh        # sources the conf; atomic_write, send_tg, NODES_DIR, ...
DRYRUN="${DRYRUN:-0}"
LOG=/tmp/log/vless_sub_refresh.log; mkdir -p /tmp/log
log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }
STAGE=/root/.vless_nodes.new
LINKS=/tmp/_sub_links

[ -n "${SUBS:-}" ] || { log "FATAL: SUBS not set in $CONF"; exit 1; }

# Concurrency lock (runs every 30 min from cron + emergency path); mkdir is atomic.
# A lock dir older than 10 min is stale (normal run is seconds) — clear it.
LOCK_DIR=/tmp/vless_sub_refresh.lock
[ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +10 2>/dev/null)" ] && rmdir "$LOCK_DIR" 2>/dev/null
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  log "SKIP: another refresh in progress"
  exit 0
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null' EXIT INT TERM

urldecode(){ printf '%b' "$(printf '%s' "$1" | sed 's/+/ /g; s/%/\\x/g')"; }
qget(){ printf '%s' "$1" | tr '&' '\n' | grep "^$2=" | head -1 | cut -d= -f2-; }

# Node names matching EXCLUDE_COUNTRIES (or their flags/local spellings) are
# dropped at parse time — they never enter the pool at all.
is_domestic(){
  case "$1" in
    *🇷🇺*|*🇧🇾*|*🇰🇿*|*Росси*|*Russia*|*Белар*|*Belarus*|*Казах*|*Kazakh*) return 0 ;;
  esac
  return 1
}

country(){
  case "$1" in
    *🇦🇹*) echo Austria ;; *🇨🇿*) echo Czechia ;; *🇫🇮*) echo Finland ;;
    *🇫🇷*) echo France ;; *🇩🇪*) echo Germany ;; *🇭🇺*) echo Hungary ;;
    *🇮🇹*) echo Italy ;; *🇳🇱*) echo Netherlands ;; *🇵🇱*) echo Poland ;;
    *🇷🇸*) echo Serbia ;; *🇪🇸*) echo Spain ;; *🇨🇭*) echo Switzerland ;;
    *🇬🇧*) echo UK ;; *🇺🇸*) echo USA ;; *🇨🇦*) echo Canada ;; *🇪🇪*) echo Estonia ;;
    *🇱🇹*) echo Lithuania ;; *🇲🇩*) echo Moldova ;; *🇸🇪*) echo Sweden ;;
    *🇹🇷*) echo Turkey ;; *🇮🇳*) echo India ;;
    *) case "$1" in *LTE*) echo LTE ;; *) echo X ;; esac ;;
  esac
}

SEEN=' '   # deduped addr:port:uuid keys (within one sub; cross-sub names differ by prefix)

# fetch one sub, parse reality links into STAGE; echo count of nodes written.
fetch_parse(){  # prefix url
  local prefix="$1" url="$2" body decoded cnt=0
  body=$(curl -s -A Shadowrocket -H "x-hwid: $HWID" -H "x-device-os: Android" -H "x-ver-os: 14" --max-time 25 "$url")
  case "$body" in
    *://*) decoded="$body" ;;
    *) decoded=$(printf '%s' "$body" | base64 -d 2>/dev/null) ;;
  esac
  case "$decoded" in *"App not supported"*|"") log "$prefix: stub/empty fetch"; echo 0; return ;; esac
  printf '%s\n' "$decoded" | grep '^vless://' > "$LINKS"
  while IFS= read -r line; do
    local rest frag remark userhost query uuid hostport host port sec sni flow fp pbk sid name base i key
    rest=${line#vless://}
    frag=""; case "$rest" in *#*) frag=${rest#*#}; rest=${rest%%#*} ;; esac
    remark=$(urldecode "$frag")
    is_domestic "$remark" && continue
    userhost=${rest%%\?*}; query=${rest#*\?}
    uuid=${userhost%%@*}; hostport=${userhost#*@}
    host=${hostport%%:*}; port=${hostport#*:}
    sec=$(qget "$query" security)
    [ "$sec" = "reality" ] || continue
    key="$host:$port:$uuid"
    case "$SEEN" in *" $key "*) continue ;; esac
    SEEN="$SEEN$key "
    sni=$(qget "$query" sni); flow=$(qget "$query" flow); fp=$(qget "$query" fp)
    pbk=$(qget "$query" pbk); sid=$(qget "$query" sid)
    base="${prefix}_$(country "$remark")"; name="$base"; i=2
    while [ -e "$STAGE/$name" ]; do name="${base}_$i"; i=$((i+1)); done
    cat > "$STAGE/$name" <<EOF
addr=$host
port=$port
uuid=$uuid
sni=$sni
security=reality
flow=${flow:-xtls-rprx-vision}
alpn=
fp=${fp:-chrome}
reality=1
pbk=$pbk
sid=$sid
enc=
ech_config=
EOF
    cnt=$((cnt+1))
  done < "$LINKS"
  rm -f "$LINKS"
  echo "$cnt"
}

rm -rf "$STAGE"; mkdir -p "$STAGE"

# SUBS entries are "PREFIX|URL", one per line (whitespace-separated is fine too:
# neither prefixes nor URLs contain spaces).
summary=""
for entry in $SUBS; do
  prefix=${entry%%|*}; url=${entry#*|}
  if [ "$prefix" = "$entry" ] || [ -z "$prefix" ] || [ -z "$url" ]; then
    log "skip malformed SUBS entry: $entry"; continue
  fi
  cnt=$(fetch_parse "$prefix" "$url")
  if [ "$cnt" -lt "${MIN_NODES_PER_SUB:-3}" ]; then
    log "$prefix: yielded $cnt (<min) -> keep previous ${prefix}_*"
    cp -a "$NODES_DIR/${prefix}"_* "$STAGE/" 2>/dev/null
  fi
  summary="$summary $prefix=$cnt"
done

total=$(ls "$STAGE" 2>/dev/null | wc -l)
log "staged:$summary total=$total"

if [ "$total" -lt "${MIN_TOTAL_NODES:-5}" ]; then
  log "ABORT: only $total staged (< MIN_TOTAL_NODES) — pool untouched"
  rm -rf "$STAGE"
  # Rate-limit the alert: with a 30-min cron a dead sub would spam TG otherwise.
  alert_file=/tmp/vless_refresh_alert
  last_alert=$(cat "$alert_file" 2>/dev/null || echo 0)
  now_ts=$(date +%s)
  if [ $((now_ts - last_alert)) -ge 14400 ]; then
    atomic_write "$alert_file" "$now_ts"
    send_tg "VLESS Refresh 🔴 only $total nodes from subs — kept old pool"
  fi
  exit 1
fi

if [ "$DRYRUN" = "1" ]; then
  echo "DRYRUN:$summary total=$total staged in $STAGE"
  echo "DRYRUN: sample names:"; ls "$STAGE" | head -12
  echo "DRYRUN: domestic check (should be empty):"; ls "$STAGE" | grep -iE 'Russia|Belarus|Kazakh' || echo "  (none)"
  exit 0
fi

# atomic swap on the same fs (/root); keep one backup
rm -rf /root/vless_nodes.bak; cp -a "$NODES_DIR" /root/vless_nodes.bak 2>/dev/null
rm -rf /root/.vless_nodes.old
if [ -d "$NODES_DIR" ]; then mv "$NODES_DIR" /root/.vless_nodes.old; fi
mv "$STAGE" "$NODES_DIR" && rm -rf /root/.vless_nodes.old
log "pool swapped: $total fresh nodes (excluded countries pruned)"

# let the balancer pick up fresh members (reloads only if member fingerprint changed)
/root/vless_balancer_sync.sh >> "$LOG" 2>&1
log "refresh done"
