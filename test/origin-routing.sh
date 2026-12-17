#!/bin/bash
# Origin routing test (exit-health/05): client traffic really crosses the Tunnel its name selects. No PIA, no internet,
# no image but ours. One isolated test network:
#   ot-or-peer1 : WireGuard server of the Default exit (tunnel address 10.185.0.1) and its "internet": the origin
#                 192.0.2.80 (HTTP 80, HTTPS 443, answers "origin-default") and the stand-in Upstream 192.0.2.53
#   ot-or-peer2 : WireGuard server of the Exit "ch", with its own origin on the very same address 192.0.2.80
#                 (answers "origin-ch"); only the Tunnel a connection leaves through decides which origin it reaches
#   ot-or-client: the Allowed client 192.0.2.20 (an address on loopback) and sniexit's gateway, as in test/egress.sh:
#                 on one subnet the replies would hairpin through the bridge, whose conntrack drops them
#   ot-or-sniexit: the whole container (supervisor.sh: Egress policy, both Tunnels, Smart DNS), as deployed
# Each origin logs what it receives (scheme, Host, SNI, source address); the checks read those logs.
# Usage: test/origin-routing.sh
set -u
cd "$(dirname "$0")/.." || exit 1

IMG=sniexit:test
NET=sniexit-origin-test PFX=10.89.86
PEER1_IP=$PFX.10 PEER2_IP=$PFX.11 CLIENT_IP=$PFX.20 SNIEXIT_IP=$PFX.30 REMOTE_IP=192.0.2.20
PEER_TUNNEL_IP=10.185.0.1                         # inside both Tunnels (the Probe's target)
DEFAULT_ADDR=10.185.5.159 EXIT_ADDR=10.186.5.1    # our tunnel addresses at peer1 (Default exit) and peer2 (Exit ch)
DEFAULT_NAME=default.test EXIT_NAME=exit.test     # a name for each Exit (moved around by the tests)
SECRETS_D=$(mktemp -d) && chmod 755 "$SECRETS_D"  # mounted as /run/secrets
DOMAINS_D=$(mktemp -d) && chmod 755 "$DOMAINS_D"  # mounted as /etc/sniexit/domains.d

pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
cleanup() {
  podman rm -f -t 0 ot-or-peer1 ot-or-peer2 ot-or-client ot-or-sniexit >/dev/null 2>&1
  podman network rm -f "$NET" >/dev/null 2>&1
}
# Whatever happens (a failed setup, a failed check, Ctrl-C), containers, network and temporary files go.
trap 'cleanup; rm -rf "$SECRETS_D" "$DOMAINS_D"' EXIT
trap 'exit 1' INT TERM

# via_sni <name> [path] / via_http <name> [path] : fetch from the client through Smart DNS' proxies (body, or nothing)
via_sni()  { podman exec ot-or-client curl -sk --max-time 5 --interface "$REMOTE_IP" --resolve "$1:8443:$SNIEXIT_IP" "https://$1:8443/${2:-}" 2>/dev/null; }
via_http() { podman exec ot-or-client curl -s --max-time 5 --interface "$REMOTE_IP" -H "Host: $1" "http://$SNIEXIT_IP:8080/${2:-}" 2>/dev/null; }
# code_http <name> : the HTTP status of the same request
code_http() { podman exec ot-or-client curl -s -o /dev/null -w '%{http_code}' --max-time 5 --interface "$REMOTE_IP" -H "Host: $1" "http://$SNIEXIT_IP:8080/" 2>/dev/null; }
# seen <peer> <scheme> <name> : how many requests that origin logged for that name over that scheme (TLS: the SNI too)
seen() {
  podman exec "$1" cat /tmp/access.log 2>/dev/null |
    awk -v s="$2" -v n="$3" '$1 == s && $2 == n && (s == "http" || $3 == n) {c++} END {print c + 0}'
}
# from <peer> <scheme> <name> : the distinct source addresses that origin saw for that name over that scheme
from() {
  podman exec "$1" cat /tmp/access.log 2>/dev/null |
    awk -v s="$2" -v n="$3" '$1 == s && $2 == n {print $4}' | sort -u | paste -sd' '
}
# reload : apply the Domain list now (the answer 127.0.0.7 means the new list is active in nginx too)
reload() { podman exec ot-or-client dig +short +time=3 +tries=1 -b "$REMOTE_IP" @"$SNIEXIT_IP" -p 5300 reload.domainlist.sniexit.local A 2>&1; }
# spoofed <name> : what Smart DNS (at SNIEXIT_IP) answers the client for the name
spoofed() { podman exec ot-or-client dig +short +time=3 +tries=1 -b "$REMOTE_IP" @"$SNIEXIT_IP" -p 5300 "$1" A 2>&1; }
# converged <name> <1|exit address> : wait until nginx runs the map that sends the name that way (the reload answer
# only proves DNS); prints yes or no
converged() {
  for _ in $(seq 1 30); do
    podman exec ot-or-sniexit grep -qE "^\.?$1 $2;" /run/sniexit/domains.nginx.applied 2>/dev/null && { echo yes; return; }
    sleep 1
  done
  echo no
}
# lists <default names> / <exit names> : the Domain list on disk (a name of one list is removed from the other)
lists() {
  rm -rf "${DOMAINS_D:?}"/*.lst "${DOMAINS_D:?}"/ch/*.lst
  mkdir -p "$DOMAINS_D/ch" && chmod 755 "$DOMAINS_D/ch"
  local n
  : > "$DOMAINS_D/00-default.lst"; : > "$DOMAINS_D/ch/00-exit.lst"
  for n in $1; do echo "$n" >> "$DOMAINS_D/00-default.lst"; done
  for n in $2; do echo "$n" >> "$DOMAINS_D/ch/00-exit.lst"; done
  chmod 644 "$DOMAINS_D"/*.lst "$DOMAINS_D"/ch/*.lst
}
# wg_peer <name> <ip> <our tunnel address> <peer key> <our public key> <extra start commands> <origin label> :
# a WireGuard server with that label's origin on 192.0.2.80
wg_peer() {
  local name=$1 ip=$2 addr=$3 key=$4 cpub=$5 extra=$6 label=$7
  podman run -d --name "$name" --network "$NET" --ip "$ip" --cap-add NET_ADMIN \
    -v "$PWD/test/fixtures:/fx:ro,z" --entrypoint sh "$IMG" -c "
    echo $key > /tmp/k && ip link add wg0 type wireguard &&
    wg set wg0 private-key /tmp/k listen-port 1337 peer $cpub allowed-ips $addr/32 &&
    ip addr add $PEER_TUNNEL_IP/32 dev wg0 && ip link set wg0 up && ip route add $addr/32 dev wg0 &&
    ip addr add 192.0.2.80/32 dev lo || exit 1
    openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=origin.test -keyout /tmp/origin.key -out /tmp/origin.crt \
      -days 1 2>/dev/null &&
    sed 's/@LABEL@/$label/' /fx/origin-routing-nginx.conf > /tmp/origin.conf || exit 1
    nginx -c /tmp/origin.conf &
    $extra
    wait" >/dev/null
}
# conf <our key> <our address> <peer public key> <peer ip> : a wg-quick configuration
conf() {
  printf '%s\n' "[Interface]" "PrivateKey = $1" "Address = $2/32" "[Peer]" "PublicKey = $3" "AllowedIPs = 0.0.0.0/0" "Endpoint = $4:1337"
}

wait_ready() { # readiness only (the container is up when it says so); the tests assert through the real path
  for _ in $(seq 1 90); do
    podman logs ot-or-sniexit 2>&1 | grep -q "\[allowed-clients\] ready" && sleep 2 && return 0
    podman inspect -f '{{.State.Running}}' ot-or-sniexit 2>/dev/null | grep -q true || break
    sleep 1
  done
  echo "sniexit did not come up; logs:"; podman logs ot-or-sniexit 2>&1 | tail -40; return 1
}

setup() {
  cleanup
  podman build --format docker -q -t "$IMG" . >/dev/null || { echo "build failed"; exit 1; }
  podman network create --subnet "$PFX.0/24" "$NET" >/dev/null || exit 1
  local k1 k2 c1 c2 p1 p2
  k1=$(podman run --rm --entrypoint wg "$IMG" genkey);  p1=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$k1")
  k2=$(podman run --rm --entrypoint wg "$IMG" genkey);  p2=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$k2")
  c1=$(podman run --rm --entrypoint wg "$IMG" genkey)
  c2=$(podman run --rm --entrypoint wg "$IMG" genkey)
  # peer1 also runs the stand-in Upstream, which Smart DNS reaches through the Default exit
  wg_peer ot-or-peer1 "$PEER1_IP" "$DEFAULT_ADDR" "$k1" "$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$c1")" \
    "ip addr add 192.0.2.53/32 dev lo && dnsdist -C /fx/origin-routing-dnsdist.conf --supervised --disable-syslog &" \
    default || exit 1
  wg_peer ot-or-peer2 "$PEER2_IP" "$EXIT_ADDR" "$k2" "$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$c2")" \
    "" ch || exit 1
  podman run -d --name ot-or-client --network "$NET" --ip "$CLIENT_IP" --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 \
    --entrypoint sh "$IMG" -c "ip addr add $REMOTE_IP/32 dev lo && exec sleep infinity" >/dev/null || exit 1
  # Secrets as an operator keeps them: wg_conf for the Default exit, wg_conf.ch for the Exit; the folder ch is the Exit
  conf "$c1" "$DEFAULT_ADDR" "$p1" "$PEER1_IP" > "$SECRETS_D/wg_conf"
  conf "$c2" "$EXIT_ADDR" "$p2" "$PEER2_IP" > "$SECRETS_D/wg_conf.ch"
  chmod 600 "$SECRETS_D"/wg_conf*
  lists "$DEFAULT_NAME" "$EXIT_NAME"
  # MONITOR_INTERVAL: one test removes a Tunnel on purpose; the watch must not restart the container meanwhile
  podman run -d --name ot-or-sniexit --network "$NET" --ip "$SNIEXIT_IP" --cap-add NET_ADMIN \
    --sysctl net.ipv4.conf.all.src_valid_mark=1 \
    -e EXTERNAL_IP=203.0.113.7 -e ALLOWED_CLIENTS="$REMOTE_IP,127.0.0.1" -e TUNNEL=wireguard \
    -e UPSTREAMS=192.0.2.53:53 -e PROBE_TARGET="$PEER_TUNNEL_IP" -e MONITOR_INTERVAL=3600 -e TUNNEL_TIMEOUT=30 \
    -v "$SECRETS_D:/run/secrets:ro,Z" -v "$DOMAINS_D:/etc/sniexit/domains.d:Z" \
    --entrypoint sh "$IMG" -c "ip route replace default via $CLIENT_IP dev eth0 &&
      exec /sbin/tini -- /usr/local/bin/supervisor.sh" >/dev/null || exit 1
  wait_ready || exit 1
}

# ---- tests (run in name order, which the last one relies on: it removes a Tunnel) -----------------------------------------------------

test_each_name_reaches_only_its_own_origin() {
  expect "setup: two Tunnels up" "wg0 wg1" "$(podman exec ot-or-sniexit ip -o link show type wireguard | sed -n 's/^[0-9]*: \([a-z0-9]*\)[:@].*/\1/p' | paste -sd' ')"
  expect "Default exit's name over HTTP: its origin answers" "origin-default http" "$(via_http "$DEFAULT_NAME")"
  expect "Default exit's name over TLS: its origin answers" "origin-default https" "$(via_sni "$DEFAULT_NAME")"
  expect "Exit's name over HTTP: the Exit's origin answers" "origin-ch http" "$(via_http "$EXIT_NAME")"
  expect "Exit's name over TLS: the Exit's origin answers" "origin-ch https" "$(via_sni "$EXIT_NAME")"
  expect "Smart DNS spoofs $DEFAULT_NAME to the External IP" "203.0.113.7" "$(spoofed "$DEFAULT_NAME")"
  expect "Smart DNS spoofs $EXIT_NAME to the External IP" "203.0.113.7" "$(spoofed "$EXIT_NAME")"
  local s
  for s in http https; do
    expect "peer1 saw $DEFAULT_NAME over $s once" "1" "$(seen ot-or-peer1 "$s" "$DEFAULT_NAME")"
    expect "peer1 saw nothing of $EXIT_NAME over $s" "0" "$(seen ot-or-peer1 "$s" "$EXIT_NAME")"
    expect "peer2 saw $EXIT_NAME over $s once" "1" "$(seen ot-or-peer2 "$s" "$EXIT_NAME")"
    expect "peer2 saw nothing of $DEFAULT_NAME over $s" "0" "$(seen ot-or-peer2 "$s" "$DEFAULT_NAME")"
    expect "peer1 saw $DEFAULT_NAME from the Default exit's tunnel address ($s)" "$DEFAULT_ADDR" "$(from ot-or-peer1 "$s" "$DEFAULT_NAME")"
    expect "peer2 saw $EXIT_NAME from the Exit's tunnel address ($s)" "$EXIT_ADDR" "$(from ot-or-peer2 "$s" "$EXIT_NAME")"
  done
}

test_moving_a_name_changes_the_exit_of_new_connections() {
  lists "$DEFAULT_NAME $EXIT_NAME" ""   # both names now leave through the Default exit
  expect "reload applied" "127.0.0.7" "$(reload)"
  expect "proxy runs the new map" "yes" "$(converged "$EXIT_NAME" 1)"
  expect "moved name still spoofed" "203.0.113.7" "$(spoofed "$EXIT_NAME")"
  expect "moved name over HTTP: now the Default exit's origin" "origin-default http" "$(via_http "$EXIT_NAME")"
  expect "moved name over TLS: now the Default exit's origin" "origin-default https" "$(via_sni "$EXIT_NAME")"
  expect "peer1 saw the moved name over HTTP" "1" "$(seen ot-or-peer1 http "$EXIT_NAME")"
  expect "peer1 saw the moved name over TLS" "1" "$(seen ot-or-peer1 https "$EXIT_NAME")"
  expect "peer2 saw no new request for it (HTTP)" "1" "$(seen ot-or-peer2 http "$EXIT_NAME")"
  expect "peer2 saw no new request for it (TLS)" "1" "$(seen ot-or-peer2 https "$EXIT_NAME")"
  lists "$DEFAULT_NAME" "$EXIT_NAME"    # and back
  expect "reload applied (back)" "127.0.0.7" "$(reload)"
  expect "proxy runs the map again" "yes" "$(converged "$EXIT_NAME" "$EXIT_ADDR")"
  expect "moved back over HTTP: the Exit's origin again" "origin-ch http" "$(via_http "$EXIT_NAME")"
  expect "moved back over TLS: the Exit's origin again" "origin-ch https" "$(via_sni "$EXIT_NAME")"
  expect "peer2 saw the name again (HTTP)" "2" "$(seen ot-or-peer2 http "$EXIT_NAME")"
  expect "peer2 saw the name again (TLS)" "2" "$(seen ot-or-peer2 https "$EXIT_NAME")"
  expect "peer1 saw nothing more of it (HTTP)" "1" "$(seen ot-or-peer1 http "$EXIT_NAME")"
  expect "peer1 saw nothing more of it (TLS)" "1" "$(seen ot-or-peer1 https "$EXIT_NAME")"
}

# adopted_in <label> <name> <1|exit address> : the proxy runs the map that sends the name that way within 10 s of the
# edit just made (no reload query was sent)
adopted_in() {
  local t=$SECONDS got
  got=$(converged "$2" "$3")
  expect "$1: the proxy adopts the new map" "yes" "$got"
  if [ $((SECONDS - t)) -le 10 ]; then ok "$1: within ten seconds"; else bad "$1: within ten seconds" "took $((SECONDS - t)) s"; fi
}

# dropped_in <label> <name> : the proxy's map no longer lists the name, within 10 s of the edit just made
dropped_in() {
  local t=$SECONDS
  while podman exec ot-or-sniexit grep -qE "^\.?$2 " /run/sniexit/domains.nginx.applied 2>/dev/null && [ $((SECONDS - t)) -le 30 ]; do sleep 1; done
  if [ $((SECONDS - t)) -le 10 ]; then ok "$1: the proxy adopts the map without the name, within ten seconds"
  else bad "$1: the proxy adopts the map without the name" "took $((SECONDS - t)) s"; fi
}

test_moving_a_name_changes_the_exit_of_new_connections_automatically() {
  # No reload query in this test: the Domain list watch alone must move the name, through both real Tunnels.
  local p1_http p1_tls p2_http p2_tls
  p1_http=$(seen ot-or-peer1 http "$EXIT_NAME") p1_tls=$(seen ot-or-peer1 https "$EXIT_NAME")
  p2_http=$(seen ot-or-peer2 http "$EXIT_NAME") p2_tls=$(seen ot-or-peer2 https "$EXIT_NAME")
  lists "$DEFAULT_NAME $EXIT_NAME" ""
  adopted_in "move to the Default exit" "$EXIT_NAME" 1
  expect "moved name over HTTP: the Default exit's origin" "origin-default http" "$(via_http "$EXIT_NAME")"
  expect "moved name over TLS: the Default exit's origin" "origin-default https" "$(via_sni "$EXIT_NAME")"
  expect "peer1 saw it over HTTP, from the Default exit's address" "$((p1_http + 1)) $DEFAULT_ADDR" "$(seen ot-or-peer1 http "$EXIT_NAME") $(from ot-or-peer1 http "$EXIT_NAME")"
  expect "peer1 saw it over TLS, from the Default exit's address" "$((p1_tls + 1)) $DEFAULT_ADDR" "$(seen ot-or-peer1 https "$EXIT_NAME") $(from ot-or-peer1 https "$EXIT_NAME")"
  lists "$DEFAULT_NAME" "$EXIT_NAME"
  adopted_in "move back to Exit ch" "$EXIT_NAME" "$EXIT_ADDR"
  expect "moved back over HTTP: the Exit's origin" "origin-ch http" "$(via_http "$EXIT_NAME")"
  expect "moved back over TLS: the Exit's origin" "origin-ch https" "$(via_sni "$EXIT_NAME")"
  expect "peer2 saw it again over HTTP" "$((p2_http + 1))" "$(seen ot-or-peer2 http "$EXIT_NAME")"
  expect "peer2 saw it again over TLS" "$((p2_tls + 1))" "$(seen ot-or-peer2 https "$EXIT_NAME")"
  expect "peer1 saw nothing more of it (HTTP)" "$((p1_http + 1))" "$(seen ot-or-peer1 http "$EXIT_NAME")"
  expect "peer1 saw nothing more of it (TLS)" "$((p1_tls + 1))" "$(seen ot-or-peer1 https "$EXIT_NAME")"
  # Removal: the name is refused, and neither Tunnel sees a connection for it.
  lists "$DEFAULT_NAME" ""
  dropped_in "removal" "$EXIT_NAME"
  expect "removed name over HTTP: refused" "403" "$(code_http "$EXIT_NAME")"
  expect "removed name over TLS: no answer" "" "$(via_sni "$EXIT_NAME")"
  expect "removed name: peer1 saw nothing more (HTTP)" "$((p1_http + 1))" "$(seen ot-or-peer1 http "$EXIT_NAME")"
  expect "removed name: peer2 saw nothing more (HTTP)" "$((p2_http + 1))" "$(seen ot-or-peer2 http "$EXIT_NAME")"
  lists "$DEFAULT_NAME" "$EXIT_NAME"   # as the next test expects it
  adopted_in "restored" "$EXIT_NAME" "$EXIT_ADDR"
}

test_removed_exit_never_falls_back_to_the_default_exit() {
  local p1_http p1_tls p2_http p2_tls
  p1_http=$(seen ot-or-peer1 http "$EXIT_NAME") p1_tls=$(seen ot-or-peer1 https "$EXIT_NAME")
  p2_http=$(seen ot-or-peer2 http "$EXIT_NAME") p2_tls=$(seen ot-or-peer2 https "$EXIT_NAME")
  podman exec ot-or-sniexit ip link del wg1 || bad "remove the Exit's Tunnel" "ip link del wg1 failed"
  # (the address went with the interface, so nginx cannot even bind: 500; a 502 would be as good, a 200 never)
  expect "Exit's Tunnel gone: HTTP is refused with a 5xx error" "5xx" "$(code_http "$EXIT_NAME" | sed 's/^\(5\)..$/\1xx/')"
  expect "Exit's Tunnel gone: TLS gets no answer" "" "$(via_sni "$EXIT_NAME")"
  expect "peer1 (Default exit) never saw the Exit's name over HTTP" "$p1_http" "$(seen ot-or-peer1 http "$EXIT_NAME")"
  expect "peer1 (Default exit) never saw the Exit's name over TLS" "$p1_tls" "$(seen ot-or-peer1 https "$EXIT_NAME")"
  expect "peer2 saw nothing more of it (HTTP)" "$p2_http" "$(seen ot-or-peer2 http "$EXIT_NAME")"
  expect "peer2 saw nothing more of it (TLS)" "$p2_tls" "$(seen ot-or-peer2 https "$EXIT_NAME")"
  expect "the Default exit's own name still works (HTTP)" "origin-default http" "$(via_http "$DEFAULT_NAME")"
  expect "the Default exit's own name still works (TLS)" "origin-default https" "$(via_sni "$DEFAULT_NAME")"
}

# ---- runner -------------------------------------------------------------------------------------------------------
FILTER=${1:-}
setup
for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
  case "$t" in *"$FILTER"*) echo "$t"; "$t" ;; esac
done
echo "passed=$pass failed=$fail"
if [ "$fail" -gt 0 ]; then echo "--- ot-or-sniexit (tail) ---"; podman logs ot-or-sniexit 2>&1 | tail -20; fi
[ "$fail" -eq 0 ]
