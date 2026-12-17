#!/bin/bash
# Egress policy (see GLOSSARY.md; ADR-0003): the one ruleset deciding what may leave the container outside the
# Tunnel. One nftables `inet` table, replaced atomically on every call.
#   egress.sh setup   Setup window: eth0 may carry DNS to the container's resolvers (to any
#                     address if a resolver is on loopback, as Docker's 127.0.0.11), TCP 443 (PIA login, server list)
#                     and TCP 1337 (addKey). Also installs Reply routing.
#   egress.sh endpoint
#                     Setup window only: also let WireGuard reach the registered servers (/run/tunnel/peer.env and
#                     each Exit's /run/tunnel/exit/*/peer.env, ADR-0006), and no other UDP destination. tunnel.sh
#                     connect calls it for every server it tries.
#   egress.sh closed  Setup window closed for good: eth0 carries only WireGuard to the registered servers and Reply
#                     routing. Everything else must use a Tunnel (wg0, or an Exit's wg1...).
#   egress.sh clients <file>
#                     Allowed clients: only these sources (IPv4 or CIDR, one per line; overlaps are fine) may reach
#                     the service ports on eth0. Replaces the previous list atomically; kept across setup/closed.
#                   With METRICS_PORT set, that TCP port is a service port too (metrics for Allowed clients).
# Always: default drop in and out, IPv6 dropped entirely, loopback allowed, service ports on eth0 open to Allowed
# clients only (empty until the first `clients` call); strangers are dropped silently.
#
# Reply routing: a NEW connection arriving on eth0 for a service port gets our bit in its conntrack mark. The bit is
# copied onto its packets in prerouting (so strict rp_filter, with src_valid_mark=1, looks it up in our table and
# accepts the client) and in output (so the reply is routed by our table, i.e. back out of eth0, not into wg0).
set -eu
STATE=/run/egress
SERVICE_PORTS="80, 5300, 8080, 8443, 8530, 8531"   # 8530: DNS over TLS, 8531: DNS over HTTPS (each only listens when enabled; 8532 is reserved for metrics)
# METRICS_PORT (opt-in Prometheus metrics, set by the supervisor after it validated it) joins the service ports, so it
# is open to Allowed clients only and its replies follow Reply routing. Anything else is a configuration error here too.
if [ -n "${METRICS_PORT:-}" ]; then
  case $METRICS_PORT in
    [1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]) SERVICE_PORTS="$SERVICE_PORTS, $METRICS_PORT" ;;
    *) echo "[egress] ERROR: METRICS_PORT must be a port number" >&2; exit 1 ;;
  esac
fi
MARK=0x10000 MASK=0xf0000 KEEP=0xfff0ffff   # our bit; KEEP clears it in a mark
TABLE=100 PREF=5                            # routing table with the original default route; rule preference

log() { echo "[egress] $*"; }
die() { log "ERROR: $*"; exit 1; }

# apply <iface> <phase-specific eth0 output rules>
apply() {
  nft -f - <<EOF
table inet egress
delete table inet egress
table inet egress {
  chain prerouting {
    type filter hook prerouting priority mangle; policy accept;
    iifname "$1" meta l4proto { tcp, udp } th dport { $SERVICE_PORTS } ct state new ct mark set ct mark and $KEEP or $MARK
    iifname "$1" meta mark set ct mark and $MASK
  }
  chain output_mark {
    type route hook output priority mangle; policy accept;
    meta mark set ct mark and $MASK
  }
  set clients {
    type ipv4_addr; flags interval; auto-merge;
  }
  chain input {
    type filter hook input priority filter; policy drop;
    iif lo accept
    meta nfproto ipv6 drop
    ct state established,related accept
    iifname "$1" meta l4proto { tcp, udp } th dport { $SERVICE_PORTS } ip saddr @clients accept
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
  }
  chain output {
    type filter hook output priority filter; policy drop;
    oif lo accept
    meta nfproto ipv6 drop
    oifname "wg*" accept
    oifname "$1" ct mark and $MASK == $MARK ct direction reply accept
$2
  }
}
$(client_elements "$STATE/clients")
EOF
}

# client_elements <file>: the nft command adding the file's addresses to the clients set (nothing if empty/missing).
client_elements() {
  local list
  list=$(paste -sd, "$1" 2>/dev/null)
  if [ -n "$list" ]; then echo "add element inet egress clients { $list }"; fi
}

clients() {
  local file=${1:-}
  [ -n "$file" ] && [ -r "$file" ] || die "usage: egress.sh clients <file> (file not readable: ${file:-none})"
  [ -e "$STATE/iface" ] || die "run 'egress.sh setup' first"
  grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$' "$file" | sort -u > "$STATE/clients.tmp" || true
  if ! nft -f - <<EOF
flush set inet egress clients
$(client_elements "$STATE/clients.tmp")
EOF
  then
    rm -f "$STATE/clients.tmp"; die "nft refused the Allowed clients list"
  fi
  mv "$STATE/clients.tmp" "$STATE/clients"
  log "Allowed clients on the service ports: $(paste -sd' ' "$STATE/clients")"
}

setup() {
  local gw iface resolvers rules
  read -r gw iface < <(ip -4 route show default | awk '$1 == "default" && $2 == "via" { print $3, $5; exit }') || true
  [ -n "${gw:-}" ] && [ -n "${iface:-}" ] || die "no default route via a gateway"
  mkdir -p "$STATE"
  echo "$iface" > "$STATE/iface"

  # Reply routing: marked packets use table $TABLE, whose default route is the original one via eth0.
  ip -4 route replace default via "$gw" dev "$iface" table "$TABLE"
  ip -4 rule show | grep -q "fwmark $MARK/$MASK lookup $TABLE" \
    || ip -4 rule add fwmark "$MARK/$MASK" lookup "$TABLE" pref "$PREF"

  rules="    oifname \"$iface\" tcp dport { 443, 1337 } accept"
  if grep -qE '^[[:space:]]*nameserver[[:space:]]+127\.' /etc/resolv.conf; then
    # A loopback resolver (Docker's embedded 127.0.0.11) answers via lo but forwards from inside this network
    # namespace to upstream servers resolv.conf does not reliably name: DNS to any address, for the Setup window only.
    resolvers=any
    rules="$rules
    oifname \"$iface\" meta l4proto { tcp, udp } th dport 53 accept"
  else
    resolvers=$(awk '$1 == "nameserver" && $2 ~ /^[0-9]+(\.[0-9]+){3}$/ { printf "%s%s", sep, $2; sep = ", " }' /etc/resolv.conf)
    [ -n "$resolvers" ] && rules="$rules
    oifname \"$iface\" ip daddr { $resolvers } meta l4proto { tcp, udp } th dport 53 accept"
  fi
  apply "$iface" "$rules" || die "nft refused the setup ruleset"
  printf '%s\n' "$rules" > "$STATE/setup-rules"   # for `endpoint`; removed when the window closes
  log "Setup window open on $iface (DNS to ${resolvers:-none}, TCP 443/1337)"
}

# peer_endpoints: every registered server's ip:port, one per line, from the Peer descriptions (the Default exit's
# first; Exits registered so far after it).
peer_endpoints() {
  # shellcheck disable=SC2034  # all set by peer.env; local keeps them out of the global scope
  local PEER_CN PEER_ENDPOINT PEER_PUBKEY PEER_ADDRESS f
  [ -r /run/tunnel/peer.env ] || die "no /run/tunnel/peer.env (Tunnel not registered)"
  for f in /run/tunnel/peer.env /run/tunnel/exit/*/peer.env; do
    [ -r "$f" ] || continue
    # shellcheck disable=SC1090
    . "$f"
    echo "$PEER_ENDPOINT"
  done
}
# wg_rules <iface> <ip:port lines>: the eth0 rules for WireGuard to those servers.
wg_rules() {
  local ep
  while read -r ep; do echo "    oifname \"$1\" ip daddr ${ep%:*} udp dport ${ep##*:} accept"; done <<<"$2"
}

endpoint() {
  local iface ep
  iface=$(cat "$STATE/iface" 2>/dev/null) || die "run 'egress.sh setup' first"
  [ -r "$STATE/setup-rules" ] || die "the Setup window is closed"
  ep=$(peer_endpoints) || exit 1
  apply "$iface" "$(cat "$STATE/setup-rules")
$(wg_rules "$iface" "$ep")" || die "nft refused the endpoint rule"
  log "Setup window: WireGuard to $(paste -sd' ' <<<"$ep") allowed"
}

closed() {
  local iface ep
  iface=$(cat "$STATE/iface" 2>/dev/null) || die "run 'egress.sh setup' first"
  ep=$(peer_endpoints) || exit 1
  apply "$iface" "$(wg_rules "$iface" "$ep")" || die "nft refused the closed ruleset"
  rm -f "$STATE/setup-rules"
  log "Setup window closed: untunnelled only WireGuard to $(paste -sd' ' <<<"$ep") and replies to clients"
}

case "${1:-}" in
  setup|endpoint|closed) "$1" ;;
  clients) clients "${2:-}" ;;
  *) echo "usage: egress.sh setup|endpoint|closed|clients <file>" >&2; exit 2 ;;
esac
