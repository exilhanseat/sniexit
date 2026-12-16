#!/bin/bash
# Tunnel (see GLOSSARY.md; ADR-0002, 0003, 0004, 0006): the WireGuard connections, set up once per container start.
# Provider-neutral: TUNNEL (default pia) names the provider, tunnel/providers/$TUNNEL.sh, whose only job is
# `register`: leave a Peer description (tunnel/lib.sh) in /run/tunnel.
#   tunnel.sh up        the Default exit (wg0), then one Exit per subfolder of the Domain list (DOMAINS_DIR), each
#                       register + connect; transient failures (5, 7, 9) are retried every RETRY_DELAY (10 s) until
#                       TUNNEL_TIMEOUT (240 s, per Exit); others end it at once. Exit 0 once every Tunnel carries
#                       traffic. Exits are listed in /run/tunnel/exits ("<name> <interface> <table> <address>").
#   tunnel.sh register  run the provider's register only
#   tunnel.sh connect   bring up wg0 from the Peer description: route everything through it, only the server itself
#                       via the original gateway (while the Egress policy's Setup window is open, `egress.sh endpoint`
#                       first lets WireGuard reach exactly this server); succeed once `probe.sh ping` passes
#                       (CONNECT_TIMEOUT, 30 s): a handshake alone does not prove the server routes our traffic.
#                       On failure wg0 is removed and the original default route restored.
# An Exit (ADR-0006) is the same with its own directory (TUNNEL_DIR=/run/tunnel/exit/<name>), interface wgN and
# routing table 100+N: its default route lives only in that table, chosen by `ip rule from <its address>`, with an
# unreachable route behind it, so its traffic never falls through to another Tunnel. Its address must therefore be
# its own: one already in use (by the Default exit, another Exit, eth0) is exit 2. An Exit is WireGuard if
# $SECRETS_DIR/wg_conf.<name> exists, otherwise the PIA region <name>; a folder named like LOC is the Default exit.
# Exit codes (providers use the same): 0 ok · 2 configuration (credentials, region, missing files, unknown TUNNEL)
#             3 authentication refused · 4 server list not trusted · 5 no server accepted the key
#             6 WireGuard unavailable (kernel module?) · 7 no traffic through the tunnel
#             9 provider API unreachable (worth retrying)
set -u
LIB=${SNIEXIT_LIB:-/usr/local/lib/sniexit}
# shellcheck source=tunnel/lib.sh
. "$LIB/lib.sh"
IFACE=${WG_IFACE:-wg0} TABLE=${WG_TABLE:-}   # an Exit's interface and routing table; none: the Default exit
ROOT=/run/tunnel                             # the Default exit's directory, which also holds the Exits
DOMAINS_DIR=${DOMAINS_DIR:-/etc/sniexit/domains.d} SECRETS_DIR=${SECRETS_DIR:-/run/secrets}

register() {
  local provider=${TUNNEL:-pia}
  [[ $provider =~ ^[a-z0-9-]+$ ]] && [ -x "$LIB/providers/$provider.sh" ] \
    || die 2 "unknown TUNNEL '$provider' (providers: $(cd "$LIB/providers" && ls -- *.sh 2>/dev/null | sed 's/\.sh$//' | paste -sd' '))"
  "$LIB/providers/$provider.sh" register
}

# The route the container had before the Tunnel ("via <gateway> dev <iface>"), kept for retries and the endpoint.
original_route() {
  if [ ! -s "$ROOT/original-route" ]; then
    mkdir -p "$ROOT"
    ip -4 route show default | awk '$1 == "default" && $2 == "via" { print "via " $3 " dev " $5; exit }' \
      > "$ROOT/original-route"
  fi
  cat "$ROOT/original-route"
}

teardown() {
  ip link del "$IFACE" 2>/dev/null
  if [ -n "$TABLE" ]; then
    while ip -4 rule del lookup "$TABLE" 2>/dev/null; do :; done
    ip -4 route flush table "$TABLE" 2>/dev/null
  else
    # shellcheck disable=SC2046
    ip -4 route replace default $(original_route) 2>/dev/null
  fi
}

# address_user <address> : the interface other than $IFACE that has this IPv4 address; nothing if none.
address_user() {
  ip -4 -o address show | awk -v a="$1" -v me="$IFACE" '{ sub("/.*", "", $4) } $4 == a && $2 != me { print $2; exit }'
}

connect() {
  [ -r "$DIR/peer.env" ] && [ -r "$DIR/private.key" ] || die 2 "no peer description in $DIR (register first)"
  local PEER_CN PEER_ENDPOINT PEER_PUBKEY PEER_ADDRESS route user
  # shellcheck disable=SC1091
  . "$DIR/peer.env"
  # An Exit is told apart by its address alone (source rule, proxy_bind, probes): a shared one would silently use
  # another Tunnel. Checked before anything is set up; the Default exit comes up first, so every pair is covered.
  if [ -n "$TABLE" ]; then
    user=$(address_user "$PEER_ADDRESS")
    [ -z "$user" ] || die 2 "tunnel address $PEER_ADDRESS is already used by $user: every Exit needs its own address"
  fi
  route=$(original_route)
  [ -n "$route" ] || die 6 "no default route to reach ${PEER_ENDPOINT%:*} (not a WireGuard fault). Impact: no Tunnel, the container stops. Next: check the container's network, with docker network inspect"
  if [ -e /run/egress/setup-rules ]; then egress.sh endpoint >&2 || die 2 "the Egress policy refused $PEER_ENDPOINT"; fi
  teardown
  ip link add "$IFACE" type wireguard 2>/dev/null \
    || die 6 "cannot create a WireGuard interface (kernel module missing, or NET_ADMIN not granted). Impact: no Tunnel, the container stops. Next: check cap_add NET_ADMIN and modprobe wireguard on the host"
  local psk=()
  [ -s "$DIR/preshared.key" ] && psk=(preshared-key "$DIR/preshared.key")
  # shellcheck disable=SC2086
  wg set "$IFACE" private-key "$DIR/private.key" peer "$PEER_PUBKEY" "${psk[@]}" endpoint "$PEER_ENDPOINT" \
       allowed-ips 0.0.0.0/0 persistent-keepalive "${KEEPALIVE:-25}" \
    && ip -4 address add "$PEER_ADDRESS/32" dev "$IFACE" \
    && ip link set "$IFACE" mtu 1420 up \
    && ip -4 route replace "${PEER_ENDPOINT%:*}/32" $route \
    && if [ -n "$TABLE" ]; then
         ip -4 route replace default dev "$IFACE" table "$TABLE" \
           && ip -4 route replace unreachable default metric 4096 table "$TABLE" \
           && ip -4 rule add from "$PEER_ADDRESS" lookup "$TABLE" pref 10
       else
         ip -4 route replace default dev "$IFACE"
       fi \
    || { teardown; die 6 "could not configure $IFACE (route, address or WireGuard setup failed; see the error above). Impact: no Tunnel, the container stops"; }

  local deadline=$((SECONDS + ${CONNECT_TIMEOUT:-30}))
  until probe.sh ping "$IFACE" >/dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || { teardown; die 7 "no traffic through $IFACE to $PEER_CN ($PEER_ENDPOINT) within ${CONNECT_TIMEOUT:-30}s: no ping to ${PROBE_TARGET:-1.1.1.1} was answered"; }
    sleep 1
  done
  log "up: $PEER_CN ($PEER_ENDPOINT), tunnel address $PEER_ADDRESS${TABLE:+, $IFACE}"
}

# up_one: register + connect this Tunnel, retrying transient failures until TUNNEL_TIMEOUT.
up_one() {
  local deadline=$((SECONDS + ${TUNNEL_TIMEOUT:-240})) rc attempt=0
  EXIT_LABEL=${EXIT_NAME:+Exit $EXIT_NAME: }
  while true; do
    ( register ) && ( connect )
    rc=$?
    case "$rc" in
      0) return 0 ;;
      5|7|9) [ "$SECONDS" -lt "$deadline" ] || die "$rc" "${EXIT_LABEL}tunnel not up after ${TUNNEL_TIMEOUT:-240}s (last failure: exit $rc). Impact: the container stops and Docker restarts it. Next: read the errors above"
             attempt=$((attempt + 1))
             log "WARN: ${EXIT_LABEL}attempt $attempt failed (exit $rc, see above); retrying in ${RETRY_DELAY:-10}s, giving up in $((deadline - SECONDS))s" ;
             sleep "${RETRY_DELAY:-10}" ;;
      *) exit "$rc" ;;
    esac
  done
}

# exit_names: the Exits, one per subfolder of the Domain list (sorted; hidden ones skipped).
exit_names() {
  local d
  for d in "$DOMAINS_DIR"/*/; do [ -d "$d" ] && basename "$d"; done
}

up() {
  # Leftovers of an earlier start (docker restart keeps the container's files) must not open the firewall.
  rm -rf "${ROOT:?}/exit" "$ROOT/exits"
  mkdir -p "$ROOT" && chmod 755 "$ROOT"
  # One PIA login for every PIA Tunnel of this start; the token never outlives `up`.
  export PIA_TOKEN_FILE="$ROOT/.pia-token"
  rm -f "$PIA_TOKEN_FILE"
  trap 'rm -f "$PIA_TOKEN_FILE"' EXIT
  ( up_one ) || exit $?

  local name names n=0 rc addr
  mapfile -t names < <(exit_names)
  for name in "${names[@]}"; do
    [[ $name =~ ^[a-z0-9_-]{1,32}$ ]] || die 2 "Domain list folder '$name' is no valid Exit name ([a-z0-9_-])"
    if [ "$name" = "${LOC:-}" ]; then log "Exit $name: the Default exit"; continue; fi
    n=$((n + 1))
    log "Exit $name: wg$n"
    (
      export EXIT_NAME="$name" TUNNEL_DIR="$ROOT/exit/$name" WG_IFACE="wg$n" WG_TABLE=$((100 + n)) DIP_FILE=/nonexistent
      if [ -e "$SECRETS_DIR/wg_conf.$name" ]; then
        export TUNNEL=wireguard WG_CONF="$SECRETS_DIR/wg_conf.$name"
      else
        export TUNNEL=pia LOC="$name"
      fi
      exec "$0" up-one
    )
    rc=$?
    [ "$rc" = 0 ] || die "$rc" "Exit $name not up (tunnel.sh exit $rc, see above). Impact: the container stops; other Exits are not affected until then. Next: fix this Exit's wg_conf.$name secret or PIA region, or remove its Domain list folder"
    addr=$(sed -n 's/^PEER_ADDRESS=//p' "$ROOT/exit/$name/peer.env")
    echo "$name wg$n $((100 + n)) $addr" >> "$ROOT/exits"
  done
}

case "${1:-}" in
  up|register|connect) "$1" ;;
  up-one) up_one ;;   # one Exit, its environment set by `up`
  *) echo "usage: tunnel.sh up|register|connect" >&2; exit 2 ;;
esac
