#!/bin/bash
# Tunnel (see GLOSSARY.md; ADR-0002, 0003, 0004): the WireGuard connection, set up once per container start.
# Provider-neutral: TUNNEL (default pia) names the provider, tunnel/providers/$TUNNEL.sh, whose only job is
# `register`: leave a Peer description (tunnel/lib.sh) in /run/tunnel.
#   tunnel.sh up        register + connect; transient failures (5, 7, 9) are retried every RETRY_DELAY (10 s)
#                       until TUNNEL_TIMEOUT (240 s); others end it at once. Exit 0 once wg0 carries traffic.
#   tunnel.sh register  run the provider's register only
#   tunnel.sh connect   bring up wg0 from the Peer description: route everything through it, only the server itself
#                       via the original gateway (while the Egress policy's Setup window is open, `egress.sh endpoint`
#                       first lets WireGuard reach exactly this server); succeed once `probe.sh ping` passes
#                       (CONNECT_TIMEOUT, 30 s): a handshake alone does not prove the server routes our traffic.
#                       On failure wg0 is removed and the original default route restored.
# Exit codes (providers use the same): 0 ok · 2 configuration (credentials, region, missing files, unknown TUNNEL)
#             3 authentication refused · 4 server list not trusted · 5 no server accepted the key
#             6 WireGuard unavailable (kernel module?) · 7 no traffic through the tunnel
#             9 provider API unreachable (worth retrying)
set -u
LIB=${SNIEXIT_LIB:-/usr/local/lib/sniexit}
# shellcheck source=tunnel/lib.sh
. "$LIB/lib.sh"

register() {
  local provider=${TUNNEL:-pia}
  [[ $provider =~ ^[a-z0-9-]+$ ]] && [ -x "$LIB/providers/$provider.sh" ] \
    || die 2 "unknown TUNNEL '$provider' (providers: $(cd "$LIB/providers" && ls -- *.sh 2>/dev/null | sed 's/\.sh$//' | paste -sd' '))"
  "$LIB/providers/$provider.sh" register
}

# The route the container had before the Tunnel ("via <gateway> dev <iface>"), kept for retries and the endpoint.
original_route() {
  if [ ! -s "$DIR/original-route" ]; then
    ip -4 route show default | awk '$1 == "default" && $2 == "via" { print "via " $3 " dev " $5; exit }' \
      > "$DIR/original-route"
  fi
  cat "$DIR/original-route"
}

teardown() {
  ip link del wg0 2>/dev/null
  # shellcheck disable=SC2046
  ip -4 route replace default $(original_route) 2>/dev/null
}

connect() {
  [ -r "$DIR/peer.env" ] && [ -r "$DIR/private.key" ] || die 2 "no peer description in $DIR (register first)"
  local PEER_CN PEER_ENDPOINT PEER_PUBKEY PEER_ADDRESS route
  # shellcheck disable=SC1091
  . "$DIR/peer.env"
  route=$(original_route)
  [ -n "$route" ] || die 6 "no default route to reach ${PEER_ENDPOINT%:*}"
  if [ -e /run/egress/setup-rules ]; then egress.sh endpoint >&2 || die 2 "the Egress policy refused $PEER_ENDPOINT"; fi
  teardown
  ip link add wg0 type wireguard 2>/dev/null || die 6 "cannot create a WireGuard interface (kernel module missing?)"
  local psk=()
  [ -s "$DIR/preshared.key" ] && psk=(preshared-key "$DIR/preshared.key")
  # shellcheck disable=SC2086
  wg set wg0 private-key "$DIR/private.key" peer "$PEER_PUBKEY" "${psk[@]}" endpoint "$PEER_ENDPOINT" \
       allowed-ips 0.0.0.0/0 persistent-keepalive "${KEEPALIVE:-25}" \
    && ip -4 address add "$PEER_ADDRESS/32" dev wg0 \
    && ip link set wg0 mtu 1420 up \
    && ip -4 route replace "${PEER_ENDPOINT%:*}/32" $route \
    && ip -4 route replace default dev wg0 \
    || { teardown; die 6 "could not configure wg0"; }

  local deadline=$((SECONDS + ${CONNECT_TIMEOUT:-30}))
  until probe.sh ping >/dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || { teardown; die 7 "no traffic through wg0 to $PEER_CN ($PEER_ENDPOINT)"; }
    sleep 1
  done
  log "up: $PEER_CN ($PEER_ENDPOINT), tunnel address $PEER_ADDRESS"
}

up() {
  local deadline=$((SECONDS + ${TUNNEL_TIMEOUT:-240})) rc
  while true; do
    ( register ) && ( connect )
    rc=$?
    case "$rc" in
      0) return 0 ;;
      5|7|9) [ "$SECONDS" -lt "$deadline" ] || die "$rc" "tunnel not up after ${TUNNEL_TIMEOUT:-240}s"
             log "retrying in ${RETRY_DELAY:-10}s"; sleep "${RETRY_DELAY:-10}" ;;
      *) exit "$rc" ;;
    esac
  done
}

case "${1:-}" in
  up|register|connect) "$1" ;;
  *) echo "usage: tunnel.sh up|register|connect" >&2; exit 2 ;;
esac
