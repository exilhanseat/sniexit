#!/bin/bash
# Tunnel tests. No PIA, no internet, no image but ours.
#   register : tunnel.sh register against a fake curl (test/fixtures/pia/bin/curl) and a saved, signed server list
#   connect  : tunnel.sh connect against a real WireGuard peer (ot-peer, our image) on a test network
# Usage: test/tunnel.sh [name-filter]
set -u
cd "$(dirname "$0")/.." || exit 1

IMG=sniexit:test
FILTER=${1:-}
OUT=$(mktemp -d) && chmod 755 "$OUT"   # mounted as /run/tunnel

pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
cleanup() { podman rm -f -t 0 ot-peer ot-tunnel >/dev/null 2>&1; podman network rm -f sniexit-tunnel-test >/dev/null 2>&1; }
trap 'cleanup; rm -rf "$OUT"' EXIT

# register [ENV=VALUE ...] : run `tunnel.sh register` with the fake curl; sets $rc and $log, leaves files in $OUT
register() { run_tunnel register "$@"; }
# run_tunnel <command> [ENV=VALUE ...] : run `tunnel.sh <command>` with the fake curl (no NET_ADMIN)
run_tunnel() {
  local cmd=$1; shift
  rm -rf "${OUT:?}"/*
  local envs=() e
  for e in "$@"; do envs+=(-e "$e"); done
  log=$(podman run --rm -v "$PWD/test/fixtures/pia:/fake:ro" -v "$PWD/tunnel/ca.crt:/fake-ca.crt:ro" -v "$OUT:/run/tunnel" \
    -e PATH=/fake/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    -e LOC=philippines -e USER_FILE=/fake/user -e PASS_FILE=/fake/pass "${envs[@]}" \
    --entrypoint tunnel.sh "$IMG" "$cmd" 2>&1)
  rc=$?
}
peer() { sed -n "s/^$1=//p" "$OUT/peer.env" 2>/dev/null; }

# Real WireGuard peer for `connect`: ot-peer plays the PIA server (tunnel address 10.185.0.1), ot-tunnel runs connect.
NET=sniexit-tunnel-test PFX=10.89.88
PEER_IP=$PFX.10 PEER_TUNNEL_IP=10.185.0.1 CLIENT_TUNNEL_IP=10.185.5.159
start_peer() { # start_peer : fresh keys, fresh ot-peer and ot-tunnel; writes a peer description into $OUT
  cleanup
  rm -rf "${OUT:?}"/*
  podman network create --subnet "$PFX.0/24" "$NET" >/dev/null || exit 1
  local peer_key client_key peer_pub client_pub
  peer_key=$(podman run --rm --entrypoint wg "$IMG" genkey)
  client_key=$(podman run --rm --entrypoint wg "$IMG" genkey)
  peer_pub=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$peer_key")
  client_pub=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$client_key")
  podman run -d --name ot-peer --network "$NET" --ip "$PEER_IP" --cap-add NET_ADMIN --entrypoint sh "$IMG" -c "
    echo $peer_key > /tmp/k && ip link add wg0 type wireguard &&
    wg set wg0 private-key /tmp/k listen-port 1337 peer $client_pub allowed-ips $CLIENT_TUNNEL_IP/32 &&
    ip addr add $PEER_TUNNEL_IP/32 dev wg0 && ip link set wg0 up && ip route add $CLIENT_TUNNEL_IP/32 dev wg0 &&
    exec sleep infinity" >/dev/null || exit 1
  (umask 077; echo "$client_key" > "$OUT/private.key")
  printf 'PEER_CN=Server-test\nPEER_ENDPOINT=%s:1337\nPEER_PUBKEY=%s\nPEER_ADDRESS=%s\n' \
    "$PEER_IP" "$peer_pub" "$CLIENT_TUNNEL_IP" > "$OUT/peer.env"
  podman run -d --name ot-tunnel --network "$NET" --cap-add NET_ADMIN -v "$OUT:/run/tunnel" \
    -e PROBE_TARGET="$PEER_TUNNEL_IP" -e CONNECT_TIMEOUT=10 --entrypoint sleep "$IMG" infinity >/dev/null || exit 1
}
connect() { log=$(podman exec ot-tunnel tunnel.sh connect 2>&1); rc=$?; }
in_tunnel() { podman exec ot-tunnel "$@" 2>&1; }

# ---- tests --------------------------------------------------------------------------------------------------------

test_register_writes_peer_description() {
  register
  expect "exit code" "0" "$rc"
  expect "server key from addKey" "SRVkeySRVkeySRVkeySRVkeySRVkeySRVkeySRVkey0=" "$(peer PEER_PUBKEY)"
  expect "tunnel address from addKey" "10.185.5.159" "$(peer PEER_ADDRESS)"
  case "$(peer PEER_ENDPOINT)" in
    217.145.74.173:1337|217.145.74.157:1337) ok "endpoint is a Philippines WireGuard server" ;;
    *) bad "endpoint is a Philippines WireGuard server" "got '$(peer PEER_ENDPOINT)'" ;;
  esac
  expect "private key kept private" "600" "$(stat -c %a "$OUT/private.key" 2>/dev/null)"
  expect "no credentials or token in output" "0" "$(grep -ciE 'testpass|TESTTOKEN' <<<"$log")"
  [ "$rc" = 0 ] || echo "$log" | tail -5
}

test_register_refused_login() {
  register PASS_FILE=/fake/user   # wrong password
  expect "wrong password -> exit 3" "3" "$rc"
  expect "says PIA refused the login" "1" "$(grep -c 'refused the login' <<<"$log")"
}

test_register_rejects_tampered_server_list() {
  register FAKE_LIST=badsig
  expect "bad signature -> exit 4" "4" "$rc"
  expect "no peer description written" "no" "$([ -e "$OUT/peer.env" ] && echo yes || echo no)"
}

test_register_configuration_errors() {
  register LOC=atlantis
  expect "unknown region -> exit 2" "2" "$rc"
  register USER_FILE=/nonexistent
  expect "missing credentials -> exit 2" "2" "$rc"
}

test_unknown_provider_is_a_configuration_error() {
  register TUNNEL=nosuch
  expect "unknown TUNNEL -> exit 2" "2" "$rc"
  expect "error lists the providers" "1" "$(grep -c "unknown TUNNEL 'nosuch' (providers: pia)" <<<"$log")"
  register TUNNEL=../lib
  expect "TUNNEL with a path -> exit 2" "2" "$rc"
}

test_register_token_refused_by_server() {
  register FAKE_ADDKEY_LOGINFAIL=1
  expect "addKey 'Login failed!' -> exit 3" "3" "$rc"
}

test_register_api_outage_is_not_a_refusal() {
  register FAKE_LOGIN_STATUS=503
  expect "login HTTP 503 -> exit 9 (retried)" "9" "$rc"
  expect "not reported as refused" "0" "$(grep -c 'refused' <<<"$log")"
  register FAKE_LOGIN_STATUS=429
  expect "login HTTP 429 -> exit 9 (retried)" "9" "$rc"
}

test_register_token_refused_with_http_error() {
  register FAKE_ADDKEY_STATUS=401
  expect "addKey HTTP 401 -> exit 3" "3" "$rc"
  expect "stops at the first server" "1" "$(grep -c 'registering key with' <<<"$log")"
}

test_register_rejects_malformed_peer_data() {
  register FAKE_ADDKEY_MALFORMED=missing
  expect "addKey without server_port -> exit 5" "5" "$rc"
  expect "no peer description written" "no" "$([ -e "$OUT/peer.env" ] && echo yes || echo no)"
  register FAKE_ADDKEY_MALFORMED=inject
  expect "shell in server_key -> exit 5" "5" "$rc"
  expect "no peer description written (injection)" "no" "$([ -e "$OUT/peer.env" ] && echo yes || echo no)"
}

test_register_falls_back_to_next_server() {
  register FAKE_ADDKEY_DOWN=Server-12745-0a
  expect "one server down -> exit 0" "0" "$rc"
  expect "the other server is used" "217.145.74.157:1337" "$(peer PEER_ENDPOINT)"
  register "FAKE_ADDKEY_DOWN=Server-12745-0a Server-12744-0a"
  expect "all servers down -> exit 5" "5" "$rc"
  expect "every server in the region tried" "2" "$(grep -c 'registering key with' <<<"$log")"
}

test_connect_routes_everything_through_wg0() {
  start_peer
  connect
  expect "connect exit code" "0" "$rc"
  [ "$rc" = 0 ] || echo "$log" | tail -5
  expect "internet traffic goes via wg0" "dev wg0" "$(in_tunnel ip -4 route get 1.1.1.1 | grep -o 'dev wg0')"
  expect "the server itself is reached via eth0" "dev eth0" "$(in_tunnel ip -4 route get "$PEER_IP" | grep -o 'dev eth0')"
  expect "handshake happened" "yes" "$(in_tunnel wg show wg0 latest-handshakes | awk '$2 ~ /^[0-9]+$/ && $2 > 0 {print "yes"}')"
}

test_probe_tolerates_dropped_ping_while_handshake_is_fresh() {
  start_peer
  connect
  expect "connect exit code" "0" "$rc"
  # The server drops ICMP from now on; WireGuard still works.
  podman exec ot-peer sh -c 'nft add table inet t && nft add chain inet t in "{ type filter hook input priority 0; }" \
    && nft add rule inet t in iifname wg0 icmp type echo-request drop' || bad "block ping on peer" "nft failed"
  expect "probe ping fails" "1" "$(in_tunnel probe.sh ping >/dev/null; echo $?)"
  expect "ping blocked, handshake fresh -> tunnel healthy" "0" "$(in_tunnel probe.sh tunnel >/dev/null; echo $?)"
  sleep 2
  expect "ping blocked, handshake stale -> tunnel down" "1" \
    "$(podman exec -e HANDSHAKE_MAX_AGE=1 ot-tunnel probe.sh tunnel >/dev/null; echo $?)"
}

test_connect_without_traffic_fails_and_restores_routing() {
  start_peer
  sed -i 's/^PEER_PUBKEY=.*/PEER_PUBKEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=/' "$OUT/peer.env"   # wrong server key
  connect
  expect "no handshake -> exit 7" "7" "$rc"
  expect "wg0 removed" "no" "$(in_tunnel ip link show wg0 >/dev/null 2>&1 && echo yes || echo no)"
  expect "default route back on eth0" "dev eth0" "$(in_tunnel ip -4 route get 1.1.1.1 | grep -o 'dev eth0')"
  connect
  expect "second attempt behaves the same (no leftovers)" "7" "$rc"
}

test_up_stops_at_once_on_fatal_errors() {
  run_tunnel up PASS_FILE=/fake/user TUNNEL_TIMEOUT=30 RETRY_DELAY=1
  expect "wrong password -> exit 3" "3" "$rc"
  expect "not retried" "1" "$(grep -c 'refused the login' <<<"$log")"
}

test_up_retries_transient_errors_until_timeout() {
  local start=$SECONDS
  run_tunnel up "FAKE_ADDKEY_DOWN=Server-12745-0a Server-12744-0a" TUNNEL_TIMEOUT=4 RETRY_DELAY=1
  expect "all servers down -> exit 5 after the timeout" "5" "$rc"
  expect "retried" "yes" "$([ "$(grep -c 'registering key with' <<<"$log")" -gt 2 ] && echo yes || echo no)"
  expect "gave up within ~timeout" "yes" "$([ $((SECONDS - start)) -lt 30 ] && echo yes || echo no)"
}

# ---- runner -------------------------------------------------------------------------------------------------------
podman build --format docker -q -t "$IMG" . >/dev/null || { echo "build failed"; exit 1; }
for t in $(declare -F | awk '{print $3}' | grep '^test_' | grep -- "$FILTER"); do
  echo "$t"; "$t"
done
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
