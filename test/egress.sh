#!/bin/bash
# Egress policy tests. No PIA, no internet, no image but ours. One dual-stack test network:
#   ot-peer   : real WireGuard peer (tunnel address 10.185.0.1) that also plays "the internet": TCP 80/443/1337
#   ot-client : ot-egress's internet gateway (forwards packets) and a remote client of our services at 192.0.2.20,
#               an address on no network ot-egress is attached to; also listens on TCP 80. From its own address
#               10.89.89.20 it is a stranger (not in Allowed clients) until the list includes it.
#   ot-egress : runs egress.sh and tunnel.sh connect, strict rp_filter + src_valid_mark as on the VPS, and
#               stand-in services: TCP 8443 answering "pong" (nc), TCP 9153 answering "metrics" (the opt-in METRICS_PORT), DNS on UDP 5300 answering 192.0.2.1 (dnsdist; it also
#               answers the NS query allowed-clients.sh loop uses to see that DNS is up, as the real one does) and the
#               same answer over HTTPS on TCP 8531 (/dns-query), same answer over TLS on TCP 8530 (disposable certificate for dns.test, checked by the client)
# Order matters: Setup window checks, then connect + `egress.sh closed`, then the closed checks, then Allowed clients. The remote client is
# reached only via the default route, as on the VPS: with wg0 as default, its replies would go into the tunnel and
# strict rp_filter would drop its packets, unless Reply routing works.
# Usage: test/egress.sh
set -u
cd "$(dirname "$0")/.." || exit 1

IMG=sniexit:test
NET=sniexit-egress-test PFX=10.89.89 PFX6=fd00:89:89
PEER_IP=$PFX.10 CLIENT_IP=$PFX.20 EGRESS_IP=$PFX.30 REMOTE_IP=192.0.2.20
PEER_IP6=$PFX6::10 EGRESS_IP6=$PFX6::30
PEER_TUNNEL_IP=10.185.0.1 CLIENT_TUNNEL_IP=10.185.5.159
OUT=$(mktemp -d) && chmod 755 "$OUT"   # mounted as /run/tunnel in ot-egress
TLS=$(mktemp -d) && chmod 755 "$TLS"   # disposable CA and certificate (test/fixtures/make-test-certs.sh), mounted as /tls

pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
cleanup() { podman rm -f -t 0 ot-peer ot-client ot-egress >/dev/null 2>&1; podman network rm -f "$NET" >/dev/null 2>&1; }
trap 'cleanup; rm -rf "$OUT" "$TLS"' EXIT

# tcp <from> <ip> <port> [source address] / udp ... : "yes" if a connection gets an answer
tcp() { [ -n "$(podman exec "$1" sh -c "echo x | timeout 5 nc -w 3 ${4:+-s $4} $2 $3" 2>/dev/null)" ] && echo yes || echo no; }
dns() { [ -n "$(podman exec "$1" dig +short +time=3 +tries=1 ${4:+-b $4} @"$2" -p "$3" any.test 2>/dev/null | grep -x 192.0.2.1)" ] && echo yes || echo no; }
# dot <from> <ip> [source address] : "yes" if DNS over TLS on 8530 gets the answer, verifying the certificate for dns.test
dot() { [ -n "$(podman exec "$1" dig +short +tls +tls-ca=/tmp/dot-ca.crt +tls-hostname=dns.test +time=3 +tries=1 ${3:+-b $3} @"$2" -p 8530 any.test 2>/dev/null | grep -x 192.0.2.1)" ] && echo yes || echo no; }
# doh <from> <ip> [source address] : "yes" if DNS over HTTPS on 8531 (/dns-query) gets the answer, verifying the certificate
doh() { [ -n "$(podman exec "$1" dig +short +https=/dns-query +tls-ca=/tmp/dot-ca.crt +tls-hostname=dns.test +time=3 +tries=1 ${3:+-b $3} @"$2" -p 8531 any.test 2>/dev/null | grep -x 192.0.2.1)" ] && echo yes || echo no; }
in_egress() { podman exec ot-egress "$@" 2>&1; }
# udp_rules : the eth0 UDP accept rules in the output chain, one per line ("ip daddr X udp dport P")
udp_rules() { in_egress nft list chain inet egress output | grep -o 'ip daddr [0-9.]* udp dport [0-9]*'; }

setup() {
  cleanup
  podman build --format docker -q -t "$IMG" . >/dev/null || { echo "build failed"; exit 1; }
  podman network create --ipv6 --subnet "$PFX.0/24" --subnet "$PFX6::/64" "$NET" >/dev/null || exit 1
  local peer_key client_key peer_pub client_pub
  podman run --rm -v "$PWD/test/fixtures/make-test-certs.sh:/make.sh:ro,Z" -v "$TLS:/out:Z" --entrypoint bash "$IMG" /make.sh /out \
    || { echo "cannot generate the test certificates"; exit 1; }
  peer_key=$(podman run --rm --entrypoint wg "$IMG" genkey)
  client_key=$(podman run --rm --entrypoint wg "$IMG" genkey)
  peer_pub=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$peer_key")
  client_pub=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$client_key")
  podman run -d --name ot-peer --network "$NET" --ip "$PEER_IP" --ip6 "$PEER_IP6" --cap-add NET_ADMIN \
    --entrypoint sh "$IMG" -c "
    echo $peer_key > /tmp/k && ip link add wg0 type wireguard &&
    wg set wg0 private-key /tmp/k listen-port 1337 peer $client_pub allowed-ips $CLIENT_TUNNEL_IP/32 &&
    ip addr add $PEER_TUNNEL_IP/32 dev wg0 && ip link set wg0 up && ip route add $CLIENT_TUNNEL_IP/32 dev wg0 &&
    for p in 80 443 1337; do nc -lk -p \$p -e echo internet & done; exec sleep infinity" >/dev/null || exit 1
  podman run -d --name ot-client --network "$NET" --ip "$CLIENT_IP" --cap-add NET_ADMIN \
    --sysctl net.ipv4.ip_forward=1 --entrypoint sh "$IMG" \
    -c "ip addr add $REMOTE_IP/32 dev lo && nc -lk -p 80 -e echo client & exec sleep infinity" >/dev/null || exit 1
  podman cp "$TLS/ca.crt" ot-client:/tmp/dot-ca.crt || exit 1
  (umask 077; echo "$client_key" > "$OUT/private.key")
  printf 'PEER_CN=Server-test\nPEER_ENDPOINT=%s:1337\nPEER_PUBKEY=%s\nPEER_ADDRESS=%s\n' \
    "$PEER_IP" "$peer_pub" "$CLIENT_TUNNEL_IP" > "$OUT/peer.env"
  podman run -d --name ot-egress --network "$NET" --ip "$EGRESS_IP" --ip6 "$EGRESS_IP6" --cap-add NET_ADMIN \
    --sysctl net.ipv4.conf.all.rp_filter=1 --sysctl net.ipv4.conf.eth0.rp_filter=1 \
    --sysctl net.ipv4.conf.all.src_valid_mark=1 \
    -v "$OUT:/run/tunnel" -v "$TLS:/tls:ro,Z" -e PROBE_TARGET="$PEER_TUNNEL_IP" -e CONNECT_TIMEOUT=10 --entrypoint sh "$IMG" -c "
    ip route replace default via $CLIENT_IP dev eth0 &&
    nc -lk -p 8443 -e echo pong &
    nc -lk -p 9153 -e echo metrics &
    printf '%s\n' 'setSecurityPollSuffix(\"\")' 'addLocal(\"0.0.0.0:5300\")' 'addTLSLocal(\"0.0.0.0:8530\", \"/tls/tls_cert\", \"/tls/tls_key\")' 'addDOHLocal(\"0.0.0.0:8531\", \"/tls/tls_cert\", \"/tls/tls_key\", \"/dns-query\")' 'setACL({\"0.0.0.0/0\"})' \
      'addAction(QTypeRule(DNSQType.NS), RCodeAction(DNSRCode.NOERROR))' \
      'addAction(AllRule(), SpoofAction(\"192.0.2.1\"))' > /tmp/dns.conf &&
    exec dnsdist -C /tmp/dns.conf --supervised --disable-syslog" >/dev/null || exit 1
  sleep 1
  expect "test topology: strict rp_filter on eth0" "1" "$(in_egress cat /proc/sys/net/ipv4/conf/eth0/rp_filter)"
  expect "test topology: UDP service answers before any policy" "yes" "$(dns ot-client "$EGRESS_IP" 5300 "$REMOTE_IP")"
  expect "test topology: DNS over TLS answers before any policy (certificate verified)" "yes" "$(dot ot-client "$EGRESS_IP" "$REMOTE_IP")"
  expect "test topology: DNS over HTTPS answers before any policy (certificate verified)" "yes" "$(doh ot-client "$EGRESS_IP" "$REMOTE_IP")"
}

# ---- tests (run in this order) ------------------------------------------------------------------------------------

phase_setup_window() {
  local out
  out=$(in_egress egress.sh setup); expect "egress.sh setup exit code" "0" "$?"
  [ "$fail" -gt 0 ] && echo "$out" | tail -5
  expect "setup: TCP 443 out on eth0 allowed (PIA API)" "yes" "$(tcp ot-egress "$PEER_IP" 443)"
  expect "setup: TCP 1337 out on eth0 allowed (addKey)" "yes" "$(tcp ot-egress "$PEER_IP" 1337)"
  expect "setup: TCP 80 out on eth0 dropped" "no" "$(tcp ot-egress "$PEER_IP" 80)"
  expect "setup: new connection to a client dropped" "no" "$(tcp ot-egress "$CLIENT_IP" 80)"
  expect "setup: IPv6 out dropped" "no" "$(tcp ot-egress "$PEER_IP6" 443)"
  expect "setup: no UDP out until a server is registered" "" "$(udp_rules)"
  # Any provider's port: endpoint opens exactly the server in the Peer description.
  cp "$OUT/peer.env" "$OUT/peer.env.saved"
  sed -i "s/^PEER_ENDPOINT=.*/PEER_ENDPOINT=192.0.2.9:51820/" "$OUT/peer.env"
  in_egress egress.sh endpoint >/dev/null
  expect "setup: endpoint opens only the registered server, any port" "ip daddr 192.0.2.9 udp dport 51820" "$(udp_rules)"
  # Exits (ADR-0006): every registered server, the Default exit's first.
  mkdir -p "$OUT/exit/ch"
  printf 'PEER_CN=Server-ch\nPEER_ENDPOINT=192.0.2.11:443\nPEER_PUBKEY=x\nPEER_ADDRESS=10.186.5.1\n' > "$OUT/exit/ch/peer.env"
  in_egress egress.sh endpoint >/dev/null
  expect "setup: endpoint opens every Exit's server too" \
    "ip daddr 192.0.2.9 udp dport 51820 ip daddr 192.0.2.11 udp dport 443" "$(udp_rules | paste -sd' ')"
  rm -rf "$OUT/exit"
  mv "$OUT/peer.env.saved" "$OUT/peer.env"
  out=$(in_egress tunnel.sh connect); expect "setup: WireGuard handshake through the Setup window" "0" "$?"
  [ "$fail" -gt 0 ] && echo "$out" | tail -5
  expect "setup: connect replaced the endpoint with its own server" "ip daddr $PEER_IP udp dport 1337" "$(udp_rules)"
}

phase_closed() {
  local out
  out=$(in_egress egress.sh closed); expect "egress.sh closed exit code" "0" "$?"
  [ "$fail" -gt 0 ] && echo "$out" | tail -5
  expect "closed: tunnel still carries traffic" "0" "$(in_egress probe.sh tunnel >/dev/null; echo $?)"
  expect "closed: TCP 443 out on eth0 dropped (Setup window closed)" "no" "$(tcp ot-egress "$PEER_IP" 443)"
  expect "closed: service port dropped while Allowed clients is empty" "no" "$(tcp ot-client "$EGRESS_IP" 8443 "$REMOTE_IP")"
  expect "closed: new connection to a client dropped" "no" "$(tcp ot-egress "$CLIENT_IP" 80)"
  expect "closed: new connection to the remote client not via eth0" "no" "$(tcp ot-egress "$REMOTE_IP" 80)"
  expect "closed: DNS over TLS port dropped while Allowed clients is empty" "no" "$(dot ot-client "$EGRESS_IP" "$REMOTE_IP")"
  expect "closed: DNS over HTTPS port dropped while Allowed clients is empty" "no" "$(doh ot-client "$EGRESS_IP" "$REMOTE_IP")"
  expect "closed: IPv6 service not reachable" "no" "$(tcp ot-peer "$EGRESS_IP6" 8443)"
  expect "closed: endpoint refused (the Setup window never reopens)" "1" "$(in_egress egress.sh endpoint >/dev/null; echo $?)"
  expect "closed: only WireGuard to the server" "ip daddr $PEER_IP udp dport 1337" "$(udp_rules)"
}

phase_allowed_clients() {
  local out
  out=$(in_egress sh -c "mkdir -p /run/sniexit && ALLOWED_CLIENTS='$REMOTE_IP,127.0.0.1' allowed-clients.sh init")
  expect "allowed-clients.sh init exit code" "0" "$?"
  [ "$fail" -gt 0 ] && echo "$out" | tail -5
  expect "allowed client reaches TCP service, gets the reply (Reply routing)" "yes" "$(tcp ot-client "$EGRESS_IP" 8443 "$REMOTE_IP")"
  expect "allowed client reaches UDP service, gets the reply (Reply routing)" "yes" "$(dns ot-client "$EGRESS_IP" 5300 "$REMOTE_IP")"
  expect "allowed client reaches DNS over TLS, gets the reply (Reply routing)" "yes" "$(dot ot-client "$EGRESS_IP" "$REMOTE_IP")"
  expect "allowed client reaches DNS over HTTPS, gets the reply (Reply routing)" "yes" "$(doh ot-client "$EGRESS_IP" "$REMOTE_IP")"
  expect "allowed client: port 8532 (reserved for metrics) is not a service port" "no" "$(tcp ot-client "$EGRESS_IP" 8532 "$REMOTE_IP")"
  expect "allowed client: non-service port not reachable" "no" "$(tcp ot-client "$EGRESS_IP" 22 "$REMOTE_IP")"
  expect "stranger: TCP service dropped" "no" "$(tcp ot-client "$EGRESS_IP" 8443 "$CLIENT_IP")"
  expect "stranger: UDP service dropped" "no" "$(dns ot-client "$EGRESS_IP" 5300 "$CLIENT_IP")"
  expect "stranger: DNS over TLS dropped" "no" "$(dot ot-client "$EGRESS_IP" "$CLIENT_IP")"
  expect "stranger: DNS over HTTPS dropped" "no" "$(doh ot-client "$EGRESS_IP" "$CLIENT_IP")"

  # A new list replaces the old one; overlapping entries (as 127.0.0.0/8 next to 127.0.0.1) are accepted.
  out=$(in_egress sh -c "printf '%s\n' 127.0.0.0/8 127.0.0.1 $PFX.0/24 $CLIENT_IP > /tmp/clients && egress.sh clients /tmp/clients")
  expect "egress.sh clients with overlapping entries exit code" "0" "$?"
  [ "$fail" -gt 0 ] && echo "$out" | tail -5
  expect "new list: former stranger now reaches TCP service" "yes" "$(tcp ot-client "$EGRESS_IP" 8443 "$CLIENT_IP")"
  expect "new list: removed client dropped" "no" "$(tcp ot-client "$EGRESS_IP" 8443 "$REMOTE_IP")"
  expect "new list: former stranger now reaches DNS over TLS" "yes" "$(dot ot-client "$EGRESS_IP" "$CLIENT_IP")"
  expect "new list: removed client dropped on DNS over TLS" "no" "$(dot ot-client "$EGRESS_IP" "$REMOTE_IP")"
  expect "new list: former stranger now reaches DNS over HTTPS" "yes" "$(doh ot-client "$EGRESS_IP" "$CLIENT_IP")"
  expect "new list: removed client dropped on DNS over HTTPS" "no" "$(doh ot-client "$EGRESS_IP" "$REMOTE_IP")"

  in_egress egress.sh closed >/dev/null
  expect "list survives re-applying the policy" "yes" "$(tcp ot-client "$EGRESS_IP" 8443 "$CLIENT_IP")"
  expect "list survives re-applying the policy: DNS over TLS too" "yes" "$(dot ot-client "$EGRESS_IP" "$CLIENT_IP")"
  expect "list survives re-applying the policy: DNS over HTTPS too" "yes" "$(doh ot-client "$EGRESS_IP" "$CLIENT_IP")"

  # Docker restarts the same container after a failure: the ruleset is gone, runtime files under /run are kept and
  # allowed-clients.sh sees an unchanged list, so the policy itself must bring the list back. (`setup` cannot run
  # again here, wg0 is the default route; on a real restart the namespace is fresh. `closed` rebuilds the same way.)
  in_egress sh -c "ALLOWED_CLIENTS=$PFX.0/24 allowed-clients.sh init" >/dev/null
  in_egress sh -c "nft delete table inet egress && egress.sh closed && ALLOWED_CLIENTS=$PFX.0/24 allowed-clients.sh init" >/dev/null
  expect "ruleset rebuilt, list unchanged (as on a restart): allowed client still reaches TCP service" "yes" "$(tcp ot-client "$EGRESS_IP" 8443 "$CLIENT_IP")"
}

# A failed update of the policy's list is retried by allowed-clients.sh on its own, even when the addresses stay the same.
# The real egress.sh runs behind shims: `nft -f` fails on demand, and the DynDNS lookup answers from /tmp/dyn.
phase_allowed_clients_retry() {
  local loop_log=/tmp/loop.log
  in_egress sh -c 'mkdir -p /usr/local/sbin; printf "%s\n" "#!/bin/sh" "[ \"\$1\" = -f ] && [ -e /tmp/fail-nft ] && { echo \"nft: injected failure\" >&2; exit 1; }" \
      "exec /usr/sbin/nft \"\$@\"" > /usr/local/sbin/nft
    printf "%s\n" "#!/bin/sh" "case \"\$*\" in *home.dyn.test*) cat /tmp/dyn 2>/dev/null | grep -v fail; exit 0;; esac" \
      "exec /usr/bin/dig \"\$@\"" > /usr/local/sbin/dig
    chmod +x /usr/local/sbin/nft /usr/local/sbin/dig; echo "'"$REMOTE_IP"'" > /tmp/dyn'
  podman exec -d ot-egress sh -c 'nc -lk -p 8080 -e echo pong' >/dev/null
  in_egress sh -c "rm -f /tmp/fail-nft; ALLOWED_CLIENTS='home.dyn.test,127.0.0.1' allowed-clients.sh init" >/dev/null
  podman exec -d -e ALLOWED_CLIENTS='home.dyn.test,127.0.0.1' ot-egress sh -c "exec allowed-clients.sh loop >$loop_log 2>&1" >/dev/null
  # "ready" is logged once the first cycle has resolved the DynDNS name and given the policy its list, so the checks
  # below can start right after it. It must come promptly: a slow start-up is a failure, not something to wait out.
  local ready=no
  for _ in $(seq 1 20); do in_egress grep -q '\[allowed-clients\] ready' $loop_log && { ready=yes; break; }; sleep 1; done
  expect "retry: the loop is ready within 20 s (the policy holds the DynDNS address)" "yes" "$ready"
  # access <source> : DNS, SNI-proxy port and HTTP-proxy port as yes/no
  access() { echo "$(dns ot-client "$EGRESS_IP" 5300 "$1") $(tcp ot-client "$EGRESS_IP" 8443 "$1") $(tcp ot-client "$EGRESS_IP" 8080 "$1")"; }
  expect "retry: the DynDNS client reaches DNS, SNI and HTTP ports" "yes yes yes" "$(access "$REMOTE_IP")"
  expect "retry: another address is dropped" "no no no" "$(access "$CLIENT_IP")"

  in_egress sh -c "touch /tmp/fail-nft; echo $CLIENT_IP > /tmp/dyn; touch /run/sniexit/refresh-requested"
  sleep 8
  expect "failing policy: warned once with the next step" "1" "$(in_egress grep -c 'WARN: Egress policy.*Next:' $loop_log)"
  expect "failing policy: the old list still decides (old client)" "yes yes yes" "$(access "$REMOTE_IP")"
  expect "failing policy: the new client is not yet let in" "no no no" "$(access "$CLIENT_IP")"
  sleep 12
  expect "failing policy: unchanged input, no further warning" "1" "$(in_egress grep -c 'WARN: Egress policy' $loop_log)"

  in_egress sh -c "echo $PFX.99 > /tmp/dyn; touch /run/sniexit/refresh-requested"   # a newer change supersedes the pending one
  sleep 7
  in_egress rm -f /tmp/fail-nft
  sleep 7
  expect "recovered: the policy follows the latest address (old client dropped)" "no no no" "$(access "$REMOTE_IP")"
  expect "recovered: the superseded address was never let in" "no no no" "$(access "$CLIENT_IP")"
  expect "recovered: logged once" "1" "$(in_egress grep -c 'Egress policy accepts the Allowed clients list again' $loop_log)"
  in_egress sh -c "echo $CLIENT_IP > /tmp/dyn; touch /run/sniexit/refresh-requested"
  sleep 7
  expect "after recovery: the new client reaches DNS, SNI and HTTP ports" "yes yes yes" "$(access "$CLIENT_IP")"
  expect "after recovery: the old client cannot" "no no no" "$(access "$REMOTE_IP")"
  expect "loopback is always allowed" "127.0.0.0/8" "$(in_egress nft list set inet egress clients | grep -o '127.0.0.0/8')"

  # Idle refreshes change nothing.
  local n; n=$(in_egress grep -c 'Allowed clients on the service ports' $loop_log)
  in_egress sh -c "touch /run/sniexit/refresh-requested"; sleep 12
  expect "idle refresh: the policy is not rewritten" "$n" "$(in_egress grep -c 'Allowed clients on the service ports' $loop_log)"
  # A lookup failure keeps the last known address.
  in_egress sh -c "echo fail > /tmp/dyn; touch /run/sniexit/refresh-requested"; sleep 7
  expect "lookup failure: last known client still allowed" "yes yes yes" "$(access "$CLIENT_IP")"
  in_egress pkill -f 'allowed-clients.sh loop'

  # A restart with unchanged files: the policy failed at start, the files stay as they are, the rebuilt ruleset has
  # the last list egress.sh accepted.
  in_egress sh -c "touch /tmp/fail-nft; ALLOWED_CLIENTS='$REMOTE_IP,127.0.0.1' allowed-clients.sh init" >/dev/null
  in_egress sh -c "rm -f /tmp/fail-nft; nft delete table inet egress && egress.sh closed && ALLOWED_CLIENTS='$REMOTE_IP,127.0.0.1' allowed-clients.sh init" >/dev/null
  expect "restart, files unchanged since the failed update: the list is applied again" "yes yes yes" "$(access "$REMOTE_IP")"
  expect "restart: the former client is dropped" "no no no" "$(access "$CLIENT_IP")"
}

# The opt-in metrics port (observability/02): a service port only while METRICS_PORT is set, open to Allowed clients
# only, with Reply routing. The ruleset is re-applied with and without it, as a container start would.
phase_metrics() {
  local out rules
  in_egress sh -c "printf '%s\n' 127.0.0.1 $REMOTE_IP > /tmp/clients-metrics && egress.sh clients /tmp/clients-metrics" >/dev/null
  in_egress egress.sh closed >/dev/null
  expect "metrics unset: the port is in no rule" "0" "$(in_egress nft list ruleset | grep -c 9153)"
  expect "metrics unset: an Allowed client cannot reach the port" "no" "$(tcp ot-client "$EGRESS_IP" 9153 "$REMOTE_IP")"
  out=$(in_egress env METRICS_PORT=9153 egress.sh closed); expect "METRICS_PORT=9153: egress.sh closed exit code" "0" "$?"
  [ "$fail" -gt 0 ] && echo "$out" | tail -5
  expect "metrics set: an Allowed client reaches the port, gets the reply (Reply routing)" "yes" "$(tcp ot-client "$EGRESS_IP" 9153 "$REMOTE_IP")"
  expect "metrics set: a stranger is dropped" "no" "$(tcp ot-client "$EGRESS_IP" 9153 "$CLIENT_IP")"
  expect "metrics set: loopback reaches it" "yes" "$(tcp ot-egress 127.0.0.1 9153)"
  expect "metrics set: the list still decides the other service ports" "yes no" "$(tcp ot-client "$EGRESS_IP" 8443 "$REMOTE_IP") $(tcp ot-client "$EGRESS_IP" 8443 "$CLIENT_IP")"
  expect "metrics set: only that port was added (a neighbouring port stays closed)" "no" "$(tcp ot-client "$EGRESS_IP" 9154 "$REMOTE_IP")"
  rules=$(in_egress nft list chain inet egress prerouting | grep -c '9153')
  expect "metrics set: Reply routing marks new connections to it" "1" "$rules"
  in_egress sh -c "printf '%s\n' 127.0.0.1 $CLIENT_IP > /tmp/clients-metrics && egress.sh clients /tmp/clients-metrics" >/dev/null
  expect "metrics set: a list change moves access (new client in, old one out)" "yes no" "$(tcp ot-client "$EGRESS_IP" 9153 "$CLIENT_IP") $(tcp ot-client "$EGRESS_IP" 9153 "$REMOTE_IP")"
  out=$(in_egress env METRICS_PORT=abc egress.sh closed); expect "an invalid METRICS_PORT is refused" "1" "$?"
  expect "an invalid METRICS_PORT names the variable" "1" "$(grep -c 'METRICS_PORT must be a port number' <<<"$out")"
  expect "a refused change leaves the working ruleset in place" "yes" "$(tcp ot-client "$EGRESS_IP" 9153 "$CLIENT_IP")"
  in_egress egress.sh closed >/dev/null
  expect "metrics unset again: the port is closed to the Allowed client" "no" "$(tcp ot-client "$EGRESS_IP" 9153 "$CLIENT_IP")"
  expect "metrics unset again: not in any rule" "0" "$(in_egress nft list ruleset | grep -c 9153)"
}

# ---- runner -------------------------------------------------------------------------------------------------------
setup
echo phase_setup_window; phase_setup_window
echo phase_closed; phase_closed
echo phase_allowed_clients; phase_allowed_clients
echo phase_allowed_clients_retry; phase_allowed_clients_retry
echo phase_metrics; phase_metrics
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
