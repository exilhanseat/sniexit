# shellcheck shell=bash
# Shared by tunnel.sh and the providers (tunnel/providers/*.sh). Sourced, not run.
#
# The Peer description is the whole interface between a provider and tunnel.sh: a provider's `register` leaves
#   $DIR/peer.env     written only through write_peer: PEER_CN, PEER_ENDPOINT (ip:port), PEER_PUBKEY, PEER_ADDRESS
#   $DIR/private.key  our WireGuard private key, mode 600
#   $DIR/preshared.key  optional WireGuard preshared key, mode 600 (absent when the server uses none)
# and exits with one of the Tunnel exit codes (see tunnel.sh). peer.env is sourced as shell by tunnel.sh and
# egress.sh, so only values that pass the checks below ever reach it.
DIR=${TUNNEL_DIR:-/run/tunnel}   # an Exit has its own (tunnel.sh, ADR-0006)

log() { echo "[tunnel] $*" >&2; }
die() { log "ERROR: $2"; exit "$1"; }
is_ipv4() { [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] \
  && (( BASH_REMATCH[1] < 256 && BASH_REMATCH[2] < 256 && BASH_REMATCH[3] < 256 && BASH_REMATCH[4] < 256 )); }
is_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
is_wgkey() { [[ $1 =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]]; }
is_name() { [[ $1 =~ ^[A-Za-z0-9.-]+$ ]]; }

# write_peer <name> <endpoint ip> <endpoint port> <server public key> <our tunnel address> <private key file>
#            [preshared key file]
# Checks every value, then installs the Peer description. Returns 1, writing nothing, if a value is malformed.
write_peer() {
  is_name "$1" && is_ipv4 "$2" && is_port "$3" && is_wgkey "$4" && is_ipv4 "$5" && [ -s "$6" ] || return 1
  [ -z "${7:-}" ] || [ -s "$7" ] || return 1
  mkdir -p "$DIR" && chmod 755 "$DIR"
  install -m 600 "$6" "$DIR/private.key" || return 1
  if [ -n "${7:-}" ]; then install -m 600 "$7" "$DIR/preshared.key" || return 1; else rm -f "$DIR/preshared.key"; fi
  printf '%s=%q\n' PEER_CN "$1" PEER_ENDPOINT "$2:$3" PEER_PUBKEY "$4" PEER_ADDRESS "$5" > "$DIR/peer.env.tmp" \
    && chmod 644 "$DIR/peer.env.tmp" && mv "$DIR/peer.env.tmp" "$DIR/peer.env"
}
