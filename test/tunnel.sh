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
CONF_D=$(mktemp -d) && chmod 755 "$CONF_D"   # WireGuard configurations for TUNNEL=wireguard, mounted as /conf

pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
cleanup() { podman rm -f -t 0 ot-peer ot-peer2 ot-tunnel >/dev/null 2>&1; podman network rm -f sniexit-tunnel-test >/dev/null 2>&1; }
trap 'cleanup; rm -rf "$OUT" "$CONF_D"' EXIT

# register [ENV=VALUE ...] : run `tunnel.sh register` with the fake curl; sets $rc and $log, leaves files in $OUT
register() { run_tunnel register "$@"; }
# run_tunnel <command> [ENV=VALUE ...] : run `tunnel.sh <command>` with the fake curl (no NET_ADMIN)
run_tunnel() {
  local cmd=$1; shift
  rm -rf "${OUT:?}"/*
  local envs=() e
  for e in "$@"; do envs+=(-e "$e"); done
  log=$(podman run --rm -v "$PWD/test/fixtures/pia:/fake:ro" -v "$PWD/tunnel/ca.crt:/fake-ca.crt:ro" -v "$OUT:/run/tunnel" \
    -v "$CONF_D:/conf:ro" \
    -e PATH=/fake/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    -e LOC=philippines -e USER_FILE=/fake/user -e PASS_FILE=/fake/pass "${envs[@]}" \
    --entrypoint tunnel.sh "$IMG" "$cmd" 2>&1)
  rc=$?
}
peer() { sed -n "s/^$1=//p" "$OUT/peer.env" 2>/dev/null; }

# Real WireGuard peer for `connect`: ot-peer plays the PIA server (tunnel address 10.185.0.1), ot-tunnel runs connect.
NET=sniexit-tunnel-test PFX=10.89.88
PEER_IP=$PFX.10 PEER_TUNNEL_IP=10.185.0.1 CLIENT_TUNNEL_IP=10.185.5.159
# start_peer [psk] : fresh keys, fresh ot-peer and ot-tunnel; writes a peer description into $OUT. Leaves the keys in
# client_key, peer_pub and (with `psk`, which makes the peer require a preshared key) psk.
start_peer() {
  cleanup
  rm -rf "${OUT:?}"/*
  podman network create --subnet "$PFX.0/24" "$NET" >/dev/null || exit 1
  local peer_key client_pub psk_arg=""
  peer_key=$(podman run --rm --entrypoint wg "$IMG" genkey)
  client_key=$(podman run --rm --entrypoint wg "$IMG" genkey)
  peer_pub=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$peer_key")
  client_pub=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$client_key")
  psk=""
  if [ "${1:-}" = psk ]; then
    psk=$(podman run --rm --entrypoint wg "$IMG" genpsk)
    psk_arg="preshared-key /tmp/psk"
  fi
  podman run -d --name ot-peer --network "$NET" --ip "$PEER_IP" --cap-add NET_ADMIN --entrypoint sh "$IMG" -c "
    echo $peer_key > /tmp/k && echo '$psk' > /tmp/psk && ip link add wg0 type wireguard &&
    wg set wg0 private-key /tmp/k listen-port 1337 peer $client_pub $psk_arg allowed-ips $CLIENT_TUNNEL_IP/32 &&
    ip addr add $PEER_TUNNEL_IP/32 dev wg0 && ip link set wg0 up && ip route add $CLIENT_TUNNEL_IP/32 dev wg0 &&
    exec sleep infinity" >/dev/null || exit 1
  (umask 077; echo "$client_key" > "$OUT/private.key")
  printf 'PEER_CN=Server-test\nPEER_ENDPOINT=%s:1337\nPEER_PUBKEY=%s\nPEER_ADDRESS=%s\n' \
    "$PEER_IP" "$peer_pub" "$CLIENT_TUNNEL_IP" > "$OUT/peer.env"
  podman run -d --name ot-tunnel --network "$NET" --cap-add NET_ADMIN -v "$OUT:/run/tunnel" \
    -e PROBE_TARGET="$PEER_TUNNEL_IP" -e CONNECT_TIMEOUT=10 --entrypoint sleep "$IMG" infinity >/dev/null || exit 1
}
connect() { log=$(podman exec ot-tunnel tunnel.sh connect 2>&1); rc=$?; }
# wg_up <conf file in $OUT> : `tunnel.sh up` with TUNNEL=wireguard in ot-tunnel (after removing start_peer's peer.env)
wg_up() {
  rm -f "$OUT/peer.env" "$OUT/private.key"
  log=$(podman exec -e TUNNEL=wireguard -e WG_CONF="/run/tunnel/$1" -e TUNNEL_TIMEOUT=5 ot-tunnel tunnel.sh up 2>&1)
  rc=$?
}
# wg_conf [endpoint] [extra peer lines] : a wg-quick configuration for start_peer's peer, on stdout
wg_conf() {
  printf '%s\n' "# from a provider's download page" "[Interface]" "PrivateKey = $client_key" \
    "Address = $CLIENT_TUNNEL_IP/32, fd00:185::5/128" "DNS = 10.64.0.1" "" "[Peer]" "PublicKey = $peer_pub" \
    "AllowedIPs = 0.0.0.0/0, ::/0" "Endpoint = ${1:-$PEER_IP:1337}" ${2:+"$2"}
}
# start_exit_peer : a second WireGuard server, ot-peer2 (also 10.185.0.1 inside its tunnel), for an Exit: our tunnel
# address there is 10.186.5.1. Writes its wg-quick configuration as $OUT/secrets/wg_conf.ch and the Domain list
# folder $OUT/domains/ch, so `tunnel.sh up` with exit_env brings it up as the Exit "ch".
EXIT_PEER_IP=$PFX.11 EXIT_CLIENT_IP=10.186.5.1
start_exit_peer() {
  local key client pub cpub
  key=$(podman run --rm --entrypoint wg "$IMG" genkey)
  client=$(podman run --rm --entrypoint wg "$IMG" genkey)
  pub=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$key")
  cpub=$(podman run --rm -i --entrypoint wg "$IMG" pubkey <<<"$client")
  podman run -d --name ot-peer2 --network "$NET" --ip "$EXIT_PEER_IP" --cap-add NET_ADMIN --entrypoint sh "$IMG" -c "
    echo $key > /tmp/k && ip link add wg0 type wireguard &&
    wg set wg0 private-key /tmp/k listen-port 1337 peer $cpub allowed-ips $EXIT_CLIENT_IP/32 &&
    ip addr add $PEER_TUNNEL_IP/32 dev wg0 && ip link set wg0 up && ip route add $EXIT_CLIENT_IP/32 dev wg0 &&
    exec sleep infinity" >/dev/null || exit 1
  mkdir -p "$OUT/secrets" "$OUT/domains/ch"
  printf '%s\n' "[Interface]" "PrivateKey = $client" "Address = $EXIT_CLIENT_IP/32" "[Peer]" "PublicKey = $pub" \
    "Endpoint = ot-peer2:1337" > "$OUT/secrets/wg_conf.ch"
}
# exits_up [ENV=VALUE ...] : `tunnel.sh up` in ot-tunnel, Default exit from wg_conf, Exits from $OUT/domains
exits_up() {
  local envs=() e
  for e in "$@"; do envs+=(-e "$e"); done
  rm -f "$OUT/peer.env" "$OUT/private.key"
  wg_conf > "$OUT/wg.conf"
  log=$(podman exec -e TUNNEL=wireguard -e WG_CONF=/run/tunnel/wg.conf -e TUNNEL_TIMEOUT=5 \
    -e DOMAINS_DIR=/run/tunnel/domains -e SECRETS_DIR=/run/tunnel/secrets "${envs[@]}" ot-tunnel tunnel.sh up 2>&1)
  rc=$?
}
# wg_register <conf text> : `tunnel.sh register` with TUNNEL=wireguard on that configuration (no NET_ADMIN)
wg_register() { printf '%s\n' "$1" > "$CONF_D/wg.conf"; register TUNNEL=wireguard WG_CONF=/conf/wg.conf; }
KEY_A=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= KEY_B=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=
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
  expect "error lists the providers" "1" "$(grep -c "unknown TUNNEL 'nosuch' (providers: pia wireguard)" <<<"$log")"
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

# dip_register <token file text> [ENV=VALUE ...] : `tunnel.sh register` for PIA with a dedicated IP token
DIP_TOKEN=DIPtest0123456789abcdefghijklmn   # the fake curl's dedicated IP (test/fixtures/pia/bin/curl)
dip_register() { printf '%s\n' "$1" > "$CONF_D/dip"; shift; register DIP_FILE=/conf/dip "$@"; }

test_register_dedicated_ip() {
  dip_register "$DIP_TOKEN" FAKE_ARGLOG=/run/tunnel/curl-args
  expect "exit code" "0" "$rc"
  expect "the dedicated server" "Server-99001-0a" "$(peer PEER_CN)"
  expect "its address, port from the server list" "203.0.113.77:1337" "$(peer PEER_ENDPOINT)"
  expect "tunnel address from addKey" "10.185.5.159" "$(peer PEER_ADDRESS)"
  expect "no other server tried" "1" "$(grep -c 'registering key with' <<<"$log")"
  expect "expiry logged" "1" "$(grep -c 'dedicated IP 203.0.113.77 (Server-99001-0a), valid until 2026-12-31' <<<"$log")"
  expect "registration alone does not repeat the alias warning (tunnel.sh up says it once)" "0" "$(grep -c 'LOC=' <<<"$log")"
  expect "curl was called" "yes" "$([ "$(wc -l < "$OUT/curl-args")" -ge 4 ] && echo yes || echo no)"
  expect "no token in any curl argument" "0" "$(grep -cE "$DIP_TOKEN|TESTTOKEN" "$OUT/curl-args")"
  expect "no token in output" "0" "$(grep -cE "$DIP_TOKEN|TESTTOKEN" <<<"$log")"
  [ "$rc" = 0 ] || echo "$log" | tail -5
  dip_register "$DIP_TOKEN" LOC=
  expect "LOC not needed" "0" "$rc"
}

test_register_dedicated_ip_refused() {
  dip_register "$DIP_TOKEN" FAKE_DIP_STATUS=expired
  expect "expired token -> exit 3" "3" "$rc"
  expect "says so" "1" "$(grep -c "status 'expired'" <<<"$log")"
  expect "no peer description written" "no" "$([ -e "$OUT/peer.env" ] && echo yes || echo no)"
  dip_register DIPunknown0123456789abcdefghijk
  expect "unknown token -> exit 3" "3" "$rc"
  dip_register 'DIP $(reboot)'
  expect "malformed token -> exit 2" "2" "$rc"
  dip_register "$DIP_TOKEN" FAKE_ADDKEY_DOWN=Server-99001-0a
  expect "dedicated server down -> exit 5 (retried)" "5" "$rc"
  dip_register "$DIP_TOKEN" FAKE_ADDKEY_LOGINFAIL=1
  expect "dedicated server refuses -> exit 3" "3" "$rc"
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

test_wireguard_provider_connects() {
  start_peer
  wg_conf > "$OUT/wg.conf"
  wg_up wg.conf
  expect "TUNNEL=wireguard: up exit code" "0" "$rc"
  [ "$rc" = 0 ] || echo "$log" | tail -5
  expect "endpoint from the configuration" "$PEER_IP:1337" "$(peer PEER_ENDPOINT)"
  expect "first IPv4 Address used" "$CLIENT_TUNNEL_IP" "$(peer PEER_ADDRESS)"
  expect "DNS and AllowedIPs reported as ignored" "1" "$(grep -c 'ignored in .*: dns allowedips' <<<"$log")"
  expect "internet traffic goes via wg0" "dev wg0" "$(in_tunnel ip -4 route get 1.1.1.1 | grep -o 'dev wg0')"
  expect "private key kept private" "600" "$(stat -c %a "$OUT/private.key" 2>/dev/null)"
  expect "no preshared key file without PresharedKey" "no" "$([ -e "$OUT/preshared.key" ] && echo yes || echo no)"
}

test_wireguard_provider_resolves_endpoint_name() {
  start_peer
  wg_conf "ot-peer:1337" > "$OUT/wg.conf"   # the test network's DNS knows the container's name
  wg_up wg.conf
  expect "Endpoint host name: up exit code" "0" "$rc"
  [ "$rc" = 0 ] || echo "$log" | tail -5
  expect "endpoint resolved to the peer's address" "$PEER_IP:1337" "$(peer PEER_ENDPOINT)"
  expect "server named after the host" "ot-peer" "$(peer PEER_CN)"
}

test_wireguard_provider_uses_preshared_key() {
  start_peer psk
  wg_conf "" "PresharedKey = $psk" > "$OUT/wg.conf"
  wg_up wg.conf
  expect "PresharedKey: up exit code" "0" "$rc"
  [ "$rc" = 0 ] || echo "$log" | tail -5
  expect "preshared key kept private" "600" "$(stat -c %a "$OUT/preshared.key" 2>/dev/null)"
  wg_conf > "$OUT/wg.conf"
  wg_up wg.conf
  expect "same server without the PresharedKey: no traffic -> exit 7" "7" "$rc"
}

test_wireguard_provider_rejects_bad_configurations() {
  local good
  good=$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.2.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 192.0.2.9:51820' "$KEY_A" "$KEY_B")
  wg_register "$good"
  expect "minimal configuration -> exit 0" "0" "$rc"
  expect "any endpoint port" "192.0.2.9:51820" "$(peer PEER_ENDPOINT)"
  wg_register "${good/PublicKey = $KEY_B/}"
  expect "no PublicKey -> exit 2" "2" "$rc"
  expect "nothing written" "no" "$([ -e "$OUT/peer.env" ] && echo yes || echo no)"
  wg_register "$good"$'\n[Peer]\nPublicKey = '"$KEY_A"
  expect "two peers -> exit 2" "2" "$rc"
  wg_register "${good/10.2.0.2\/32/fd00::2/128}"
  expect "no IPv4 Address -> exit 2" "2" "$rc"
  wg_register "${good/192.0.2.9:51820/[2001:db8::1]:51820}"
  expect "IPv6 endpoint -> exit 2" "2" "$rc"
  wg_register "${good/PrivateKey = $KEY_A/PrivateKey = \$(reboot)}"
  expect "malformed key -> exit 2" "2" "$rc"
  wg_register "${good/192.0.2.9/does-not-exist.invalid}"
  expect "unresolvable endpoint name -> exit 9 (retried)" "9" "$rc"
  register TUNNEL=wireguard WG_CONF=/conf/missing.conf
  expect "missing configuration -> exit 2" "2" "$rc"
}

test_exit_routes_only_its_own_traffic() {
  start_peer
  start_exit_peer
  exits_up
  expect "up exit code" "0" "$rc"
  [ "$rc" = 0 ] || echo "$log" | tail -8
  expect "running Exits listed: the Default exit first, then the Exit" "default wg0 $CLIENT_TUNNEL_IP
exit ch wg1 101 $EXIT_CLIENT_IP" "$(cat "$OUT/exits" 2>/dev/null)"
  expect "Exit's peer description in its own directory" "ot-peer2" "$(sed -n 's/^PEER_CN=//p' "$OUT/exit/ch/peer.env")"
  expect "everything else still via wg0" "dev wg0" "$(in_tunnel ip -4 route get 1.1.1.1 | grep -o 'dev wg0')"
  expect "the Exit's address leaves via wg1" "dev wg1" \
    "$(in_tunnel ip -4 route get 1.1.1.1 from "$EXIT_CLIENT_IP" | grep -o 'dev wg1')"
  expect "the Exit's server reached via eth0" "dev eth0" "$(in_tunnel ip -4 route get "$EXIT_PEER_IP" | grep -o 'dev eth0')"
  expect "traffic through the Exit (ot-peer2 knows only that address)" "0" "$(in_tunnel probe.sh ping wg1 >/dev/null; echo $?)"
  expect "probe: all Tunnels up" "0" "$(in_tunnel probe.sh tunnel >/dev/null; echo $?)"
  expect "status lists the Exit" "1" "$(in_tunnel probe.sh status | grep -c ' exit:ch=up(ot-peer2) ')"
  in_tunnel ip link del wg1 >/dev/null
  expect "Exit gone: its traffic does not fall back to wg0" "" \
    "$(in_tunnel ip -4 route get 1.1.1.1 from "$EXIT_CLIENT_IP" | grep -o 'dev wg[0-9]*')"
  expect "Exit gone: probe fails" "1" "$(in_tunnel probe.sh tunnel >/dev/null; echo $?)"
  expect "Exit gone: probe names it" "1" "$(in_tunnel probe.sh tunnel | grep -c 'Exit ch')"
}

test_exit_addresses_must_differ() {
  # Routing and probes tell Tunnels apart by their tunnel address only (ADR-0006).
  start_peer
  start_exit_peer
  sed -i "s/^Address = .*/Address = $CLIENT_TUNNEL_IP\/32/" "$OUT/secrets/wg_conf.ch"
  exits_up
  expect "Exit with the Default exit's address -> exit 2" "2" "$rc"
  expect "says which address and interface" "1" "$(grep -c "tunnel address $CLIENT_TUNNEL_IP is already used by wg0" <<<"$log")"
  expect "Exit not brought up" "no" "$(in_tunnel ip link show wg1 >/dev/null 2>&1 && echo yes || echo no)"
  expect "Exit not listed" "" "$(cat "$OUT/exits" 2>/dev/null)"
  sed -i "s/^Address = .*/Address = $EXIT_CLIENT_IP\/32/" "$OUT/secrets/wg_conf.ch"
  mkdir -p "$OUT/domains/de" && cp "$OUT/secrets/wg_conf.ch" "$OUT/secrets/wg_conf.de"
  exits_up
  expect "two Exits with one address -> exit 2" "2" "$rc"
  expect "says which address and interface" "1" "$(grep -c "tunnel address $EXIT_CLIENT_IP is already used by wg1" <<<"$log")"
  expect "no partial list published" "" "$(cat "$OUT/exits" 2>/dev/null)"
}

test_exit_folders() {
  start_peer
  start_exit_peer
  exits_up LOC=ch
  expect "folder named like LOC -> Default exit, up" "0" "$rc"
  expect "no extra Tunnel" "no" "$(in_tunnel ip link show wg1 >/dev/null 2>&1 && echo yes || echo no)"
  expect "alias recorded, no Exits listed" "default wg0 $CLIENT_TUNNEL_IP alias=ch" "$(cat "$OUT/exits" 2>/dev/null)"
  expect "alias shadows the matching wg_conf.ch (warned, not an error)" "1" "$(grep -c 'wg_conf.ch is not used as an Exit' <<<"$log")"
  expect "alias-only LOC with TUNNEL=wireguard is warned about" "1" "$(grep -c 'LOC=ch does not choose the Default exit' <<<"$log")"
  mkdir -p "$OUT/domains/Bad Name"
  exits_up
  expect "invalid folder name -> exit 2" "2" "$rc"
  expect "says which" "1" "$(grep -c "'Bad Name' is no valid Exit name" <<<"$log")"
  rmdir "$OUT/domains/Bad Name"
  rm "$OUT/secrets/wg_conf.ch"; mkdir -p "$OUT/domains/atlantis"; rm -rf "$OUT/domains/ch"
  exits_up USER_FILE=/nonexistent
  expect "folder without wg_conf is a PIA region (needs credentials) -> exit 2" "2" "$rc"
  expect "tried as PIA" "1" "$(grep -c 'PIA credentials not readable' <<<"$log")"
  rmdir "$OUT/domains/atlantis"
}

test_pia_exits_share_one_login() {
  # Two registrations in one start, as `tunnel.sh up` does them: the second reuses the first's token.
  log=$(podman run --rm -v "$PWD/test/fixtures/pia:/fake:ro" -v "$PWD/tunnel/ca.crt:/fake-ca.crt:ro" \
    -e PATH=/fake/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    -e USER_FILE=/fake/user -e PASS_FILE=/fake/pass -e PIA_TOKEN_FILE=/run/tunnel/.pia-token \
    -e FAKE_ARGLOG=/tmp/args --entrypoint sh "$IMG" -c '
      LOC=philippines tunnel.sh register && TUNNEL_DIR=/run/tunnel/exit/al LOC=al tunnel.sh register &&
      echo "logins=$(grep -c api/client/v2/token /tmp/args)" &&
      echo "addkeys=$(grep -c addKey /tmp/args)" && stat -c "token=%a" /run/tunnel/.pia-token &&
      sed -n "s/^PEER_CN=/al=/p" /run/tunnel/exit/al/peer.env' 2>&1)
  expect "one login" "1" "$(sed -n 's/^logins=//p' <<<"$log")"
  expect "two registrations" "2" "$(sed -n 's/^addkeys=//p' <<<"$log")"
  expect "token kept private" "600" "$(sed -n 's/^token=//p' <<<"$log")"
  expect "second Exit registered in its own directory" "yes" "$(grep -q '^al=Server-' <<<"$log" && echo yes || echo no)"
  expect "says it reused the login" "1" "$(grep -c "reusing this start's PIA login" <<<"$log")"
}

test_up_stops_at_once_on_fatal_errors() {
  run_tunnel up PASS_FILE=/fake/user TUNNEL_TIMEOUT=30 RETRY_DELAY=1
  expect "wrong password -> exit 3" "3" "$rc"
  expect "not retried" "1" "$(grep -c 'refused the login' <<<"$log")"
  expect "names the secrets to check, no provider body" "1" "$(grep -c 'refused the login.*Next:.*secrets' <<<"$log")"
  expect "no provider response text in the log" "0" "$(grep -ciE 'Unauthorized|Login failed' <<<"$log")"
}

test_up_retries_transient_errors_until_timeout() {
  local start=$SECONDS
  run_tunnel up "FAKE_ADDKEY_DOWN=Server-12745-0a Server-12744-0a" TUNNEL_TIMEOUT=4 RETRY_DELAY=1
  expect "all servers down -> exit 5 after the timeout" "5" "$rc"
  expect "retried" "yes" "$([ "$(grep -c 'registering key with' <<<"$log")" -gt 2 ] && echo yes || echo no)"
  expect "each retry says its number and delay" "yes" "$(grep -qE 'attempt [0-9]+ failed.*retrying in 1s' <<<"$log" && echo yes || echo no)"
  expect "gave up within ~timeout" "yes" "$([ $((SECONDS - start)) -lt 30 ] && echo yes || echo no)"
}

# ---- runner -------------------------------------------------------------------------------------------------------
podman build --format docker -q -t "$IMG" . >/dev/null || { echo "build failed"; exit 1; }
for t in $(declare -F | awk '{print $3}' | grep '^test_' | grep -- "$FILTER"); do
  echo "$t"; "$t"
done
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
