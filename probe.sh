#!/bin/bash
# Probe (see GLOSSARY.md): the one check behind the health check, `status` and the Tunnel watch.
#   probe.sh tunnel | dns | spoof | all   -> exit 0 if healthy, 1 if not (reason on stdout)
#   probe.sh ping [iface]                 -> exit 0 if PROBE_TARGET answers a ping through wg0 or that Exit's
#                                            interface (connect uses this)
#   probe.sh status  (or `status`)        -> one-line status
# The Tunnel counts as down only when the ping fails and the last WireGuard handshake is older than
# HANDSHAKE_MAX_AGE (180 s): an exit that drops ICMP must not restart a working Tunnel. WireGuard renews the
# handshake every 2 min while packets flow, and the keepalive keeps them flowing. `tunnel` checks the Default exit
# and every other Exit, as listed in /run/tunnel/exits (ADR-0006), in parallel so their ping timeouts overlap. Any one
# down fails it. That file is the one authority for what runs (tunnel.sh up writes it; see there for the records): a
# missing file means a Default exit only, but a malformed or contradictory one fails the Probe rather than being
# guessed at, since an Exit left out of the check would never be noticed dying.
TARGET=${PROBE_TARGET:-1.1.1.1}
NGINX_PID=/run/sniexit/nginx.pid

d() { dig +short +time=3 +tries=1 @127.0.0.1 -p 5300 "$@" 2>/dev/null; }
EXITS=${PROBE_EXITS:-/run/tunnel/exits}   # (overridable only for tests)
# load_exits: the running Exits, in the file's order, into EX_NAME / EX_DEV (the Default exit first, with an empty
# name); EX_ERR says why the file cannot be trusted (and everything else is then empty). No file: wg0 alone.
load_exits() {
  local LC_COLLATE=C a b c line n=0 last="" seen=" " devs=" " addrs=" " alias=""
  EX_NAME=("") EX_DEV=(wg0) EX_ERR=""
  [ -e "$EXITS" ] || return 0
  [ -r "$EXITS" ] || { EX_NAME=() EX_DEV=(); EX_ERR="unreadable list of running Exits ($EXITS)"; return 1; }
  EX_NAME=() EX_DEV=()
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    if [ "$n" = 1 ]; then
      [[ $line =~ ^default\ (wg[0-9]+)\ ([0-9.]+)(\ alias=[a-z0-9_-]{1,32})?$ ]] && b=${BASH_REMATCH[1]} a=${BASH_REMATCH[2]} alias=${BASH_REMATCH[3]#' alias='} \
        && is_ip "$a" || { EX_ERR="malformed Default exit record (line 1) in $EXITS"; break; }
      EX_NAME+=(""); EX_DEV+=("$b"); devs+="$b "; addrs+="$a "
      continue
    fi
    if [[ $line =~ ^exit\ ([a-z0-9_-]{1,32})\ (wg[0-9]+)\ ([0-9]+)\ ([0-9.]+)$ ]] && c=${BASH_REMATCH[4]} a=${BASH_REMATCH[1]} \
       b=${BASH_REMATCH[2]} && is_ip "$c"; then
      [[ $seen != *" $a "* && $a != "$alias" && $devs != *" $b "* && $addrs != *" $c "* && ( -z $last || $last < $a ) ]] \
        || { EX_ERR="contradictory Exit record (line $n) in $EXITS: duplicate or out-of-order name, interface or address, or a name equal to the Default exit's alias"; break; }
      seen+="$a "; devs+="$b "; addrs+="$c "; last=$a
      EX_NAME+=("$a"); EX_DEV+=("$b")
    else
      EX_ERR="malformed Exit record (line $n) in $EXITS"; break
    fi
  done < "$EXITS"
  [ -n "$EX_ERR" ] || [ "$n" -ge 1 ] || EX_ERR="empty list of running Exits ($EXITS)"
  [ -z "$EX_ERR" ] || { EX_NAME=() EX_DEV=(); return 1; }
}
is_ip() { local o="(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"; [[ $1 =~ ^$o\.$o\.$o\.$o$ ]] && (( ${1%%.*} >= 1 && ${1%%.*} != 127 && ${1%%.*} < 224 )); }
# ping_ok [iface]: ping from the interface's tunnel address, so an Exit's source rule picks its routing table.
ping_ok() {
  local dev=${1:-wg0} src
  src=$(ip -4 -o address show dev "$dev" 2>/dev/null | awk '{ sub("/.*", "", $4); print $4; exit }')
  [ -n "$src" ] && ping -c1 -W3 -I "$src" "$TARGET" >/dev/null 2>&1 \
    || { echo "ping: $TARGET does not answer through $dev"; return 1; }
}
handshake_fresh() {
  local hs
  hs=$(wg show "${1:-wg0}" latest-handshakes 2>/dev/null | awk '{print $2; exit}')
  [ -n "$hs" ] && [ "$hs" != 0 ] && [ $(( $(date +%s) - hs )) -le "${HANDSHAKE_MAX_AGE:-180}" ]
}
# tunnel_ok: a fresh handshake is enough (no ping needed); only a stale one makes us ping.
tunnel_ok() { handshake_fresh "$1" || ping_ok "$1" >/dev/null; }
# tunnel: the Docker health check allows 15 s for all of `probe.sh all`, so the Tunnels are checked at once, not one
# after another: each runs tunnel_ok in the background (a fresh handshake returns at once; a stale one pings, bounded
# by ping's 3 s wait), every one is waited for, and the first failure in order (wg0, then the Exits) is reported.
tunnel() {
  local dev i msg=""
  local -a msgs=() pids=()
  load_exits || { echo "tunnel: $EX_ERR"; return 1; }
  for i in "${!EX_DEV[@]}"; do
    msgs+=("tunnel: ${EX_NAME[$i]:+Exit ${EX_NAME[$i]}: }no ping answer and no recent handshake on ${EX_DEV[$i]}")
    tunnel_ok "${EX_DEV[$i]}" & pids+=($!)
  done
  for i in "${!pids[@]}"; do
    wait "${pids[$i]}" || [ -n "$msg" ] || msg=${msgs[$i]}
  done
  [ -z "$msg" ] || { echo "$msg"; return 1; }
}
dns() { [ -n "$(d example.com A | grep -E '^[0-9.]+$' | head -1)" ] || { echo "dns: upstream resolution failed"; return 1; }; }
spoof() { [ "$(d probe.sniexit.local A | head -1)" = "${EXTERNAL_IP:-}" ] || { echo "spoof: probe name not answered with EXTERNAL_IP"; return 1; }; }
up() { [ -s "$NGINX_PID" ] && kill -0 "$(cat "$NGINX_PID")" 2>/dev/null; }

# country_status <actual loc>: the EXPECTED_COUNTRY part of status (exit-health/02, see country.sh); nothing when unset.
# It only reports: the Probe's health checks never read it.
country_status() {
  local want=${EXPECTED_COUNTRY:-} act=$1
  [ -n "$want" ] || return 0
  [[ $want =~ ^[A-Za-z]{2}$ ]] || { echo " expected_country=invalid(ignored)"; return 0; }
  want=${want^^}
  if [[ $act =~ ^[A-Z]{2}$ && $act != XX ]]; then
    if [ "$act" = "$want" ]; then echo " expected_country=$want actual_country=$act match"
    else echo " expected_country=$want actual_country=$act mismatch"; fi
  else
    echo " expected_country=$want actual_country=unobserved"
  fi
}

status() {
  local pingok age cn ep ip loc hs trace def exits="" i st problem=""
  load_exits || problem=$EX_ERR
  def=${EX_DEV[0]:-wg0}
  if ip link show "$def" >/dev/null 2>&1; then
    hs=$(wg show "$def" latest-handshakes 2>/dev/null | awk '{print $2}' | head -1)
    if [ -n "$hs" ] && [ "$hs" != 0 ]; then age="$(( $(date +%s) - hs ))s ago"; else age="never"; fi
    pingok=down; tunnel_ok "$def" && pingok=up
    cn=$(sed -n 's/^PEER_CN=//p' /run/tunnel/peer.env 2>/dev/null)
    ep=$(wg show "$def" endpoints 2>/dev/null | awk '{print $2}' | head -1)
    trace=$(curl -s --max-time 5 --interface "$def" https://1.1.1.1/cdn-cgi/trace 2>/dev/null)
    ip=$(sed -n 's/^ip=//p' <<<"$trace"); loc=$(sed -n 's/^loc=//p' <<<"$trace")
  else
    pingok=no-$def; age=-; cn=-; ep=-; ip=""; loc=""
  fi
  local upstream=down dd=down nn=down
  dns >/dev/null && upstream=ok
  pgrep -x dnsdist >/dev/null && dd=up
  up && nn=up
  for i in "${!EX_DEV[@]}"; do
    [ -n "${EX_NAME[$i]}" ] || continue
    st=down; tunnel_ok "${EX_DEV[$i]}" && st=up
    exits="$exits exit:${EX_NAME[$i]}=$st($(sed -n 's/^PEER_CN=//p' "/run/tunnel/exit/${EX_NAME[$i]}/peer.env" 2>/dev/null))"
  done
  [ -z "$problem" ] || exits="$exits exits=unreadable($problem)"
  echo "tunnel=$pingok server=${cn:--}(${ep:--}) handshake=$age exit_ip=${ip:-?}(${loc:-?})$exits upstream_dns=$upstream dnsdist=$dd nginx=$nn$(country_status "$loc")"
}

cmd=${1:-}
[ "$(basename "$0")" = status ] && cmd=status
case "$cmd" in
  tunnel|dns|spoof) "$cmd" ;;
  ping) ping_ok "${2:-wg0}" ;;
  all) spoof && dns && tunnel ;;
  status) status ;;
  *) echo "usage: probe.sh tunnel|ping|dns|spoof|all|status" >&2; exit 2 ;;
esac
