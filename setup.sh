#!/bin/sh
# setup.sh — one-shot wiring of passwall2 for the autopilot. Run ON THE ROUTER
# after: (1) passwall2 is installed and works, (2) scripts are copied to /root/,
# (3) /root/vless_autopilot.conf is filled in.
#
# Creates: anchor node slot, shunt (_shunt) routing everything to the balancer,
# a SOCKS inbound on :1070 bound to the balancer, cron jobs. The balancer node
# itself (and its members) is built by the first vless_balancer_sync.sh run.
#
# Idempotent: safe to re-run.

set -u
CONF=/root/vless_autopilot.conf
if [ ! -f "$CONF" ]; then
  echo "ERROR: $CONF not found. Copy vless_autopilot.conf.example there and fill it in."
  exit 1
fi
. "$CONF"
ANCHOR_NODE="${ANCHOR_NODE:-pw_anchor}"
SHUNT="${SHUNT:-myshunt}"
BAL="${BAL:-bal_foreign}"

command -v uci >/dev/null || { echo "ERROR: no uci — is this OpenWrt?"; exit 1; }
uci -q show passwall2 >/dev/null || { echo "ERROR: passwall2 not installed (uci show passwall2 failed)"; exit 1; }
command -v curl >/dev/null || { echo "ERROR: curl missing — opkg install curl ca-bundle"; exit 1; }

for f in vless_lib.sh vless_sub_refresh.sh vless_balancer_lib.sh vless_balancer_sync.sh \
         vless_emergency_refresh.sh vless_monitor.sh; do
  [ -f "/root/$f" ] || { echo "ERROR: /root/$f missing — copy scripts/ to /root/ first"; exit 1; }
  chmod 755 "/root/$f"
done
[ -f /root/tg_bot.sh ] && chmod 755 /root/tg_bot.sh
chmod 600 "$CONF"
mkdir -p /root/vless_nodes /tmp/log

echo "== 1/4 anchor node slot ($ANCHOR_NODE)"
# Placeholder values; the scripts overwrite them whenever a real node is applied.
uci set passwall2.$ANCHOR_NODE=nodes
uci set passwall2.$ANCHOR_NODE.remarks='Anchor_autopilot'
uci set passwall2.$ANCHOR_NODE.type='Xray'
uci set passwall2.$ANCHOR_NODE.protocol='vless'
uci -q get passwall2.$ANCHOR_NODE.address >/dev/null || uci set passwall2.$ANCHOR_NODE.address='127.0.0.1'
uci -q get passwall2.$ANCHOR_NODE.port >/dev/null || uci set passwall2.$ANCHOR_NODE.port='443'
uci -q get passwall2.$ANCHOR_NODE.uuid >/dev/null || uci set passwall2.$ANCHOR_NODE.uuid='00000000-0000-0000-0000-000000000000'
uci set passwall2.$ANCHOR_NODE.encryption='none'
uci set passwall2.$ANCHOR_NODE.tls='1'
uci set passwall2.$ANCHOR_NODE.transport='raw'
uci set passwall2.$ANCHOR_NODE.utls='1'
uci set passwall2.$ANCHOR_NODE.fingerprint='chrome'
uci set passwall2.$ANCHOR_NODE.flow='xtls-rprx-vision'
uci set passwall2.$ANCHOR_NODE.reality='1'

echo "== 2/4 shunt ($SHUNT) -> balancer ($BAL)"
uci set passwall2.$SHUNT=nodes
uci set passwall2.$SHUNT.remarks='Shunt_autopilot'
uci set passwall2.$SHUNT.type='Xray'
uci set passwall2.$SHUNT.protocol='_shunt'
uci set passwall2.$SHUNT.default_node="$BAL"
uci set passwall2.$SHUNT.default_proxy_tag='nil'

echo "== 3/4 SOCKS :1070 on the balancer (monitor's test path)"
have_socks=0
for s in $(uci -q show passwall2 | sed -n 's/^passwall2\.\(@socks\[[0-9]*\]\)=socks/\1/p'); do
  [ "$(uci -q get passwall2.$s.port)" = "1070" ] && { have_socks=1; uci set passwall2.$s.node="$BAL"; uci set passwall2.$s.enabled='1'; }
done
if [ "$have_socks" = "0" ]; then
  uci add passwall2 socks >/dev/null
  uci set passwall2.@socks[-1].enabled='1'
  uci set passwall2.@socks[-1].node="$BAL"
  uci set passwall2.@socks[-1].port='1070'
fi

uci set passwall2.@global[0].node="$SHUNT"
uci set passwall2.@global[0].enabled='1'
uci commit passwall2

echo "== 4/4 cron jobs"
CRON=/etc/crontabs/root
touch "$CRON"
add_cron() {  # marker line
  grep -qF "$1" "$CRON" 2>/dev/null || echo "$2" >> "$CRON"
}
add_cron 'vless_monitor.sh'      '*/3 * * * * flock -n /tmp/lock.vless_mon /root/vless_monitor.sh >> /tmp/log/vless_monitor.log 2>&1'
add_cron 'vless_sub_refresh.sh'  '5,35 * * * * /root/vless_sub_refresh.sh >> /tmp/log/vless_sub_refresh.log 2>&1'
add_cron 'vless_balancer_sync.sh' '20 * * * * /root/vless_balancer_sync.sh >> /tmp/log/vless_balancer.log 2>&1'
/etc/init.d/cron restart

echo ""
echo "Done. Now run the FIRST pool fetch DETACHED (a passwall2 restart flushes"
echo "conntrack and would kill this SSH session's foreground process):"
echo ""
echo "  setsid /root/vless_sub_refresh.sh >/tmp/log/vless_sub_refresh.log 2>&1 &"
echo ""
echo "Wait ~3-4 minutes, then check:"
echo "  tail /tmp/log/vless_sub_refresh.log /tmp/log/vless_balancer.log"
echo "  curl -x socks5h://127.0.0.1:1070 -o /dev/null -w '%{http_code}\n' https://www.google.com/generate_204"
echo "  (expect: 204)"
