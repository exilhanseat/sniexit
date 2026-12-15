#!/bin/bash
# Probe (see GLOSSARY.md): the one check behind the health check, `status` and the Tunnel watch.
#   probe.sh tunnel | dns | spoof | all   -> exit 0 if healthy, 1 if not (reason on stdout)
#   probe.sh status  (or `status`)        -> one-line status
TARGET=${PROBE_TARGET:-1.1.1.1}
NGINX_PID=/run/sniexit/nginx.pid

d() { dig +short +time=3 +tries=1 @127.0.0.1 -p 5300 "$@" 2>/dev/null; }
tunnel() { ping -c1 -W3 -I wg0 "$TARGET" >/dev/null 2>&1 || { echo "tunnel: no traffic through wg0"; return 1; }; }
dns() { [ -n "$(d example.com A | grep -E '^[0-9.]+$' | head -1)" ] || { echo "dns: upstream resolution failed"; return 1; }; }
spoof() { [ "$(d probe.sniexit.local A | head -1)" = "${EXTERNAL_IP:-}" ] || { echo "spoof: probe name not answered with EXTERNAL_IP"; return 1; }; }
up() { [ -s "$NGINX_PID" ] && kill -0 "$(cat "$NGINX_PID")" 2>/dev/null; }

status() {
  local pingok age cn ep ip loc hs trace
  if ip link show wg0 >/dev/null 2>&1; then
    hs=$(wg show wg0 latest-handshakes 2>/dev/null | awk '{print $2}' | head -1)
    if [ -n "$hs" ] && [ "$hs" != 0 ]; then age="$(( $(date +%s) - hs ))s ago"; else age="never"; fi
    pingok=down; tunnel >/dev/null && pingok=up
    cn=$(sed -n 's/^PEER_CN=//p' /run/tunnel/peer.env 2>/dev/null)
    ep=$(wg show wg0 endpoints 2>/dev/null | awk '{print $2}' | head -1)
    trace=$(curl -s --max-time 5 --interface wg0 https://1.1.1.1/cdn-cgi/trace 2>/dev/null)
    ip=$(sed -n 's/^ip=//p' <<<"$trace"); loc=$(sed -n 's/^loc=//p' <<<"$trace")
  else
    pingok=no-wg0; age=-; cn=-; ep=-; ip=""; loc=""
  fi
  local upstream=down dd=down nn=down
  dns >/dev/null && upstream=ok
  pgrep -x dnsdist >/dev/null && dd=up
  up && nn=up
  echo "tunnel=$pingok server=${cn:--}(${ep:--}) handshake=$age exit_ip=${ip:-?}(${loc:-?}) upstream_dns=$upstream dnsdist=$dd nginx=$nn"
}

cmd=${1:-}
[ "$(basename "$0")" = status ] && cmd=status
case "$cmd" in
  tunnel|dns|spoof) "$cmd" ;;
  all) spoof && dns && tunnel ;;
  status) status ;;
  *) echo "usage: probe.sh tunnel|dns|spoof|all|status" >&2; exit 2 ;;
esac
