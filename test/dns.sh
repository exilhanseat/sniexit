#!/bin/bash
# Smart DNS tests. Runs on the host with Podman, needs no PIA credentials and no image but ours:
#   upstream  : our image running dnsdist with test/fixtures/stub-dnsdist.conf (stand-in Upstream)
#   smartdns  : our image in `smartdns` mode (no Tunnel), pointed at the stand-in
#   origin    : our image running nginx as tls.test (HTTP 80, HTTPS 443, self-signed), resolved by the stand-in
#   clients   : our image idling at fixed addresses: ot-client (allowed by IP), ot-stranger (not allowed),
#               ot-home-a / ot-home-b (allowed only while the DynDNS name home.dyn.test points at them)
# Usage: test/dns.sh [name-filter]
set -u
cd "$(dirname "$0")/.." || exit 1

IMG=sniexit:test
NET=sniexit-dns-test
PFX=10.89.87
UPSTREAM_IP=$PFX.10 SMARTDNS_IP=$PFX.2 CLIENT_IP=$PFX.20 STRANGER_IP=$PFX.30 HOME_A_IP=$PFX.40 HOME_B_IP=$PFX.41 ORIGIN_IP=$PFX.50
EXTERNAL_IP=203.0.113.7
EXIT_IP=$PFX.3   # stands in for an Exit's tunnel address (ADR-0006): a second address of ot-smartdns
FILTER=${1:-}
CUSTOM_D=$(mktemp -d) && chmod 755 "$CUSTOM_D"   # mounted as the operator's domains.d (dnsdist runs as its own user)
STUB_D=$(mktemp -d) && chmod 755 "$STUB_D"       # stand-in's answer for home.dyn.test: an IPv4 address or "fail"
TUNNEL_D=$(mktemp -d) && chmod 755 "$TUNNEL_D"   # mounted as /run/tunnel: the Exits list tunnel.sh would write
CLIENTS="ot-client:$CLIENT_IP ot-stranger:$STRANGER_IP ot-home-a:$HOME_A_IP ot-home-b:$HOME_B_IP"

pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
# expect <name> <expected> <actual>
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }

cleanup() {
  podman rm -f -t 0 ot-upstream ot-smartdns ot-client ot-stranger ot-home-a ot-home-b ot-origin ot-life ot-access >/dev/null 2>&1
  podman network rm -f "$NET" >/dev/null 2>&1
}
trap 'cleanup; rm -rf "$CUSTOM_D" "$STUB_D" "$TUNNEL_D"' EXIT

# q <type> <name> : query Smart DNS from the allowed client, print the answer section (short form)
q() { podman exec ot-client dig +short +time=2 +tries=1 @"$SMARTDNS_IP" -p 5300 "$2" "$1" 2>&1; }
# rcode <type> <name> [client] : print the response code; empty if no response
rcode() { podman exec "${3:-ot-client}" dig +time=2 +tries=1 @"$SMARTDNS_IP" -p 5300 "$2" "$1" 2>&1 | sed -n 's/.*status: \([A-Z]*\).*/\1/p'; }
# answered <client> : "yes" if Smart DNS answers this client at all
answered() { [ -n "$(rcode A example.com "$1")" ] && echo yes || echo no; }
# via_sni <client> : fetch https://tls.test through the SNI proxy; via_http <client> : http://tls.test via 8080
# (optional second argument: the host name to ask for, default tls.test)
via_sni() { podman exec "$1" curl -sk --max-time 5 --resolve "${2:-tls.test}:8443:$SMARTDNS_IP" "https://${2:-tls.test}:8443/" 2>/dev/null; }
via_http() { podman exec "$1" curl -s --max-time 5 -H "Host: ${2:-tls.test}" "http://$SMARTDNS_IP:8080/" 2>/dev/null; }
# whoami_sni / whoami_http <name> : the address the origin saw the proxy connect from, for that host name
whoami_sni() { podman exec ot-client curl -sk --max-time 5 --resolve "$1:8443:$SMARTDNS_IP" "https://$1:8443/whoami" 2>/dev/null; }
whoami_http() { podman exec ot-client curl -s --max-time 5 -H "Host: $1" "http://$SMARTDNS_IP:8080/whoami" 2>/dev/null; }
http_code() { podman exec "$1" curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: $2" "http://$SMARTDNS_IP:8080/" 2>/dev/null; }
# home_at <ip|fail> : what the stand-in answers for home.dyn.test from now on
home_at() { echo "$1" > "$STUB_D/home"; }

wait_dns() { # wait until Smart DNS has started and resolved Allowed clients (readiness only; tests assert via DNS)
  for _ in $(seq 1 30); do
    podman logs ot-smartdns 2>&1 | grep -q "\[allowed-clients\] ready" && sleep 2 && return 0
    sleep 1
  done
  echo "Smart DNS did not come up; logs:"; podman logs ot-smartdns 2>&1 | tail -30; return 1
}

setup() {
  cleanup
  podman build --format docker -q -t "$IMG" . >/dev/null || { echo "build failed"; exit 1; }
  podman network create --subnet "$PFX.0/24" "$NET" >/dev/null || exit 1
  podman run -d --name ot-upstream --network "$NET" --ip "$UPSTREAM_IP" \
    -v "$PWD/test/fixtures/stub-dnsdist.conf:/etc/stub-dnsdist.conf:ro,Z" -v "$STUB_D:/stub:ro,Z" \
    --entrypoint dnsdist "$IMG" -C /etc/stub-dnsdist.conf --supervised --disable-syslog >/dev/null || exit 1
  local c
  for c in $CLIENTS; do
    podman run -d --name "${c%%:*}" --network "$NET" --ip "${c#*:}" --entrypoint sleep "$IMG" infinity >/dev/null || exit 1
  done
  home_at "$HOME_A_IP"
  podman run -d --name ot-origin --network "$NET" --ip "$ORIGIN_IP" \
    -v "$PWD/test/fixtures/origin-nginx.conf:/etc/origin-nginx.conf:ro,Z" --entrypoint sh "$IMG" -c \
    'openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=tls.test -keyout /tmp/origin.key -out /tmp/origin.crt \
       -days 1 2>/dev/null && exec nginx -c /etc/origin-nginx.conf' >/dev/null || exit 1
  printf "listed.test\ntls.test\n" > "$CUSTOM_D/00-test.lst"
  echo "ch wg1 101 $EXIT_IP" > "$TUNNEL_D/exits"
  podman run -d --name ot-smartdns --network "$NET" --ip "$SMARTDNS_IP" \
    -e EXTERNAL_IP="$EXTERNAL_IP" -e UPSTREAMS="$UPSTREAM_IP:53" -e ALLOWED_CLIENTS="$CLIENT_IP, home.dyn.test" \
    -e DISCOVERY_SUFFIXES="watched.test, bad..name" \
    -e LOC=philippines --cap-add NET_ADMIN \
    -v "$CUSTOM_D:/etc/sniexit/domains.d:Z" -v "$TUNNEL_D:/run/tunnel:ro,Z" \
    "$IMG" smartdns >/dev/null || exit 1
  wait_dns || { cleanup; exit 1; }
}

# ---- tests --------------------------------------------------------------------------------------------------------

test_listed_name_is_spoofed() {
  expect "listed name -> EXTERNAL_IP" "$EXTERNAL_IP" "$(q A listed.test)"
}

test_unlisted_name_goes_upstream() {
  expect "unlisted name -> Upstream's answer" "192.0.2.1" "$(q A example.com)"
}

test_name_under_listed_name_is_spoofed() {
  expect "sub.listed.test -> EXTERNAL_IP" "$EXTERNAL_IP" "$(q A sub.listed.test)"
}

test_listed_name_other_types_are_empty() {
  # Never NXDOMAIN: caches (dnsmasq) would then deny the name's A record too.
  local t
  for t in AAAA HTTPS MX TXT; do
    expect "$t for listed name: NOERROR" "NOERROR" "$(rcode "$t" listed.test)"
    expect "$t for listed name: no answer" "" "$(q "$t" listed.test)"
  done
}

# ttl <client> <server> <name> : TTL of the first A record in the answer
ttl() { podman exec "$1" dig +noall +answer +time=2 +tries=1 @"$2" -p 5300 "$3" A 2>/dev/null | awk '{print $2; exit}'; }

test_upstream_answers_cached() {
  local first second
  first=$(ttl ot-client "$SMARTDNS_IP" example.com)
  sleep 2
  second=$(ttl ot-client "$SMARTDNS_IP" example.com)
  if [ -n "$first" ] && [ -n "$second" ] && [ "$second" -lt "$first" ]; then ok "repeat query answered from cache (TTL $first -> $second)"
  else bad "repeat query answered from cache" "TTL '$first' then '$second'"; fi
  ttl ot-smartdns 127.0.0.1 example.com >/dev/null; sleep 2
  expect "loopback queries skip the cache (full TTL)" "60" "$(ttl ot-smartdns 127.0.0.1 example.com)"
}

test_default_upstreams_config_is_valid() {
  local out
  out=$(podman run --rm -e EXTERNAL_IP="$EXTERNAL_IP" -e ALLOWED_CLIENTS=192.0.2.5 --entrypoint sh "$IMG" \
        -c 'mkdir -p /run/sniexit && allowed-clients.sh init && dnsdist --check-config -C /etc/dnsdist/dnsdist.conf' 2>&1)
  expect "config without UPSTREAMS passes --check-config" "0" "$?"
  [ "$fail" -gt 0 ] && echo "$out" | tail -5
}

test_reload_picks_up_new_custom_name() {
  expect "new name before reload -> Upstream (NXDOMAIN)" "NXDOMAIN" "$(rcode A added.example)"
  echo "added.example" > "$CUSTOM_D/50-test.lst"
  expect "reload query answer" "127.0.0.7" "$(q A reload.domainlist.sniexit.local)"
  expect "new name after reload -> EXTERNAL_IP" "$EXTERNAL_IP" "$(q A added.example)"
  expect "existing name still listed after reload" "$EXTERNAL_IP" "$(q A listed.test)"
}

test_discovery_logs_unlisted_name_once() {

  for _ in 1 2 3; do q A new-host.watched.test >/dev/null; q A listed.test >/dev/null; done
  q A www.example.com >/dev/null
  local logs; logs=$(podman logs ot-smartdns 2>&1 | grep DISCOVER)
  expect "unlisted name under a Discovery suffix logged once" "1" "$(grep -c 'new-host.watched.test' <<<"$logs")"
  expect "log line names the client" "1" "$(grep 'new-host.watched.test' <<<"$logs" | grep -c "$CLIENT_IP")"
  expect "listed name not logged" "0" "$(grep -cF ': listed.test' <<<"$logs")"
  expect "unrelated name not logged" "0" "$(grep -c 'www.example.com' <<<"$logs")"
  expect "invalid suffix skipped with a warning" "1" "$(podman logs ot-smartdns 2>&1 | grep -c "invalid DISCOVERY_SUFFIXES entry 'bad..name'")"
}

test_allowed_clients() {
  expect "client allowed by IP is answered" "yes" "$(answered ot-client)"
  expect "stranger is not answered" "no" "$(answered ot-stranger)"
  expect "home (DynDNS name -> A) is answered" "yes" "$(answered ot-home-a)"
  expect "B not yet allowed" "no" "$(answered ot-home-b)"

  home_at "$HOME_B_IP"
  expect "reload.acl query answer" "127.0.0.7" "$(q A reload.acl.sniexit.local)"
  sleep 8
  expect "after DynDNS change + reload: B answered" "yes" "$(answered ot-home-b)"
  expect "after DynDNS change + reload: A no longer" "no" "$(answered ot-home-a)"
  expect "after DynDNS change + reload: B may use the SNI proxy" "origin-ok https" "$(via_sni ot-home-b)"
  expect "after DynDNS change + reload: A may not" "" "$(via_sni ot-home-a)"

  home_at fail
  q A reload.acl.sniexit.local >/dev/null
  sleep 8
  expect "DynDNS lookup fails: last known address (B) kept" "yes" "$(answered ot-home-b)"
  expect "DynDNS failure explains fallback and next step" "1" \
    "$(podman logs ot-smartdns 2>&1 | grep -c 'home.dyn.test.*keeping last known.*Next:')"
  expect "client allowed by IP still answered" "yes" "$(answered ot-client)"
}

test_sni_proxy_forwards_to_named_host() {
  expect "HTTPS via SNI proxy reaches the host named in SNI" "origin-ok https" "$(via_sni ot-client)"
  expect "HTTP via 8080 reaches the host named in Host" "origin-ok http" "$(via_http ot-client)"
}

test_proxy_resolver_gives_real_addresses() {
  # nginx's resolver (127.0.0.1:5301) must answer listed names with the Upstream's address, never EXTERNAL_IP.
  expect "listed name on the proxy resolver -> Upstream's answer" "192.0.2.99" \
    "$(podman exec ot-smartdns dig +short +time=2 +tries=1 @127.0.0.1 -p 5301 listed.test A 2>&1)"
  expect "proxy resolver not reachable from clients" "" "$(podman exec ot-client dig +short +time=2 +tries=1 \
    @"$SMARTDNS_IP" -p 5301 example.com A 2>/dev/null | grep -E '^[0-9.]+$')"
}

test_http_proxy_accepts_large_uploads() {
  expect "2 MB POST via 8080 is not refused (nginx default limit is 1 MB)" "200" \
    "$(podman exec ot-client sh -c "head -c 2000000 /dev/zero | curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
       -H 'Host: tls.test' --data-binary @- http://$SMARTDNS_IP:8080/" 2>/dev/null)"
}

test_proxy_forwards_only_listed_names() {
  expect "SNI for an unlisted name: closed" "" "$(via_sni ot-client unlisted.test)"
  expect "HTTP Host of an unlisted name: 403" "403" "$(http_code ot-client unlisted.test)"
  expect "HTTP Host as an address: 403" "403" "$(http_code ot-client 10.89.87.50)"
  expect "SNI for a listed name still forwarded" "origin-ok https" "$(via_sni ot-client)"
  sleep 1
  expect "refused SNI leaves no nginx error" "0" "$(podman logs ot-smartdns 2>&1 | grep -c '\[error\].*8444')"
}

test_proxy_reload_follows_domain_list() {
  echo "unlisted.test" > "$CUSTOM_D/70-proxy.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "after reload: SNI for the added name forwarded" "origin-ok https" "$(via_sni ot-client unlisted.test)"
  expect "after reload: HTTP for the added name forwarded" "origin-ok http" "$(via_http ot-client unlisted.test)"
  rm -f "$CUSTOM_D/70-proxy.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "after removal and reload: SNI closed again" "" "$(via_sni ot-client unlisted.test)"
}

# sni_via <container-ip> <client> [name] : connect to the SNI proxy at that address; no name: no SNI (a bare address)
sni_via() { podman exec "$2" curl -sk --max-time 5 ${3:+--resolve "$3:8443:$1"} "https://${3:-$1}:8443/" 2>/dev/null; }
# access_records <container> : the SNI proxy's access records in its log (empty when there are none)
access_records() { podman logs "$1" 2>&1 | grep '^{"time"'; }

test_access_log_is_off_by_default() {
  sni_via "$SMARTDNS_IP" ot-client tls.test >/dev/null
  sni_via "$SMARTDNS_IP" ot-client unlisted.test >/dev/null
  sni_via "$SMARTDNS_IP" ot-client >/dev/null
  sleep 1
  expect "no access records without ACCESS_LOG" "" "$(access_records ot-smartdns)"
}

test_access_log_records_each_session() {
  # A separate address keeps the origin's neighbor cache independent of ot-smartdns.
  local d=$CUSTOM_D/.access ip=$PFX.60 access_exit=$PFX.61 recs
  mkdir -p "$d/ch" "$d/.tunnel" && chmod 755 "$d" "$d/ch" "$d/.tunnel"
  echo "ch wg1 101 $access_exit" > "$d/.tunnel/exits"
  echo "tls.test" > "$d/default.lst"
  echo "exit.test" > "$d/ch/sites.lst"
  podman rm -f -t 0 ot-access >/dev/null 2>&1
  podman run -d --name ot-access --network "$NET" --ip "$ip" --cap-add NET_ADMIN -e EXTERNAL_IP="$EXTERNAL_IP" \
    -e UPSTREAMS="$UPSTREAM_IP:53" -e ALLOWED_CLIENTS="$CLIENT_IP" -e ACCESS_LOG=1 \
    -v "$d:/etc/sniexit/domains.d:z" -v "$d/.tunnel:/run/tunnel:ro,z" "$IMG" smartdns >/dev/null
  for _ in $(seq 1 30); do podman logs ot-access 2>&1 | grep -q "\[allowed-clients\] ready" && break; sleep 1; done
  podman exec ot-access ip addr add "$access_exit/32" dev eth0
  expect "Default exit name forwarded" "origin-ok https" "$(sni_via "$ip" ot-client tls.test)"
  expect "Exit name forwarded" "origin-ok https" "$(sni_via "$ip" ot-client exit.test)"
  sni_via "$ip" ot-client unlisted.test >/dev/null
  sni_via "$ip" ot-client >/dev/null
  sleep 1
  recs=$(access_records ot-access)
  expect "one record per session" "4" "$(echo "$recs" | grep -c .)"
  expect "forwarded: client, SNI, listed, upstream" "1" \
    "$(echo "$recs" | grep -c "\"client\":\"$CLIENT_IP\",\"sni\":\"tls.test\",\"listed\":true,\"upstream\":\"$ORIGIN_IP:443\"")"
  expect "forwarded: bytes each way and duration" "1" \
    "$(echo "$recs" | grep 'sni":"tls.test"' | grep -Ec '"bytes_in":[1-9][0-9]*,"bytes_out":[1-9][0-9]*,"duration":[0-9.]+\}$')"
  expect "an Exit's name is listed too" "1" "$(echo "$recs" | grep -c '"sni":"exit.test","listed":true')"
  expect "unlisted name: refused, no upstream" "1" \
    "$(echo "$recs" | grep -c '"sni":"unlisted.test","listed":false,"upstream":""')"
  expect "no SNI: refused" "1" "$(echo "$recs" | grep -c '"sni":"","listed":false,"upstream":""')"
  podman rm -f -t 0 ot-access >/dev/null 2>&1
  rm -rf "$d"
}

test_failed_publication_keeps_the_prior_list_and_recovers() {
  echo "pubold.test" > "$CUSTOM_D/71-recover.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "before: forwarded" "origin-ok https" "$(via_sni ot-client pubold.test)"
  podman exec ot-smartdns mkdir /run/sniexit/domains.nginx.tmp   # the map can no longer be written
  echo "pubnew.test" > "$CUSTOM_D/71-recover.lst"
  expect "failed reload is reported" "SERVFAIL" "$(rcode A reload.domainlist.sniexit.local)"
  expect "prior list kept for DNS" "$EXTERNAL_IP" "$(q A pubold.test)"
  expect "new name not listed yet" "NXDOMAIN" "$(rcode A pubnew.test)"
  expect "prior list kept for the proxy" "origin-ok https" "$(via_sni ot-client pubold.test)"
  sleep 6   # let a retry fail with the same cause
  expect "publication failure gives advice once" "1" \
    "$(podman logs ot-smartdns 2>&1 | grep -c 'cannot publish Domain list:.*Next:')"
  echo "publatest.test" > "$CUSTOM_D/71-recover.lst"   # edited again while failing: the latest wins
  podman exec ot-smartdns rmdir /run/sniexit/domains.nginx.tmp
  sleep 9   # no reload query: the pending update is retried by itself
  expect "recovered: DNS has the latest list" "$EXTERNAL_IP" "$(q A publatest.test)"
  expect "recovered: intermediate edit never listed" "NXDOMAIN" "$(rcode A pubnew.test)"
  expect "recovered: removed name goes upstream again" "$ORIGIN_IP" "$(q A pubold.test)"
  expect "recovered: new connections forwarded" "origin-ok https" "$(via_sni ot-client publatest.test)"
  expect "recovered: removed name no longer forwarded" "" "$(via_sni ot-client pubold.test)"
  rm -f "$CUSTOM_D/71-recover.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
}

test_generation_marker_is_never_a_listed_name() {
  local marker; marker=$(podman exec ot-smartdns sed -n '1s/ generation;$//p' /run/sniexit/domains.nginx.applied)
  expect "map starts with a generation marker" "yes" "$([ -n "$marker" ] && echo yes)"
  expect "loopback check confirms the loaded map" "generation" \
    "$(podman exec ot-smartdns curl -s -H "Host: $marker" http://127.0.0.1:8081/)"
  expect "check is not reachable from clients" "" "$(podman exec ot-client curl -s --max-time 3 -H "Host: $marker" "http://$SMARTDNS_IP:8081/")"
  expect "client asking HTTP for the marker: 403" "403" "$(http_code ot-client "$marker")"
  expect "client asking SNI for the marker: closed" "" "$(via_sni ot-client "$marker")"
  expect "an unknown generation is not confirmed" "0" \
    "$(podman exec ot-smartdns curl -s -H "Host: map-00000000.sniexit.local" http://127.0.0.1:8081/)"
}

test_rejected_nginx_reload_is_never_recorded_as_applied() {
  local before logged
  before=$(podman exec ot-smartdns cat /run/sniexit/domains.nginx.applied)
  logged=$(podman logs ot-smartdns 2>&1 | grep -c 'proxies keep the previous Domain list')
  podman exec ot-smartdns sh -c 'echo "invalid;" > /run/sniexit/domains.nginx'   # a map nginx refuses
  sleep 17   # three sync cycles or more
  expect "applied map unchanged" "$before" "$(podman exec ot-smartdns cat /run/sniexit/domains.nginx.applied)"
  expect "nginx keeps serving the previous list" "origin-ok https" "$(via_sni ot-client)"
  expect "failure logged once, not every cycle" "$((logged + 1))" \
    "$(podman logs ot-smartdns 2>&1 | grep -c 'proxies keep the previous Domain list')"
  echo "rejnew.test" > "$CUSTOM_D/72-rejected.lst"
  q A reload.domainlist.sniexit.local >/dev/null   # dnsdist publishes a good map again
  sleep 7
  expect "recovered without a restart" "origin-ok https" "$(via_sni ot-client rejnew.test)"
  rm -f "$CUSTOM_D/72-rejected.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "removal stops forwarding" "" "$(via_sni ot-client rejnew.test)"
}

test_moving_a_name_between_exits_survives_a_transient_nginx_failure() {
  podman exec ot-smartdns ip addr add "$EXIT_IP/32" dev eth0 2>/dev/null
  echo "exit.test" > "$CUSTOM_D/73-move.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "before: HTTP leaves from the Default exit" "$SMARTDNS_IP" "$(whoami_http exit.test)"
  expect "before: SNI leaves from the Default exit" "$SMARTDNS_IP" "$(whoami_sni exit.test)"
  # A separate include nginx rejects (the resolver file) makes every reload fail, whatever the map says.
  local resolver; resolver=$(podman exec ot-smartdns cat /run/sniexit/nginx-resolver.conf)
  podman exec ot-smartdns sh -c 'echo "invalid;" > /run/sniexit/nginx-resolver.conf'
  rm -f "$CUSTOM_D/73-move.lst"; mkdir -p "$CUSTOM_D/ch" && chmod 755 "$CUSTOM_D/ch"
  echo "exit.test" > "$CUSTOM_D/ch/73-move.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 12
  expect "during: HTTP still the old Exit (nothing applied)" "$SMARTDNS_IP" "$(whoami_http exit.test)"
  expect "during: SNI still the old Exit" "$SMARTDNS_IP" "$(whoami_sni exit.test)"
  expect "rejection logged once, with a next step" "1" \
    "$(podman logs ot-smartdns 2>&1 | grep -c 'nginx rejects its configuration.*nginx -t -c')"
  podman exec ot-smartdns sh -c "echo '$resolver' > /run/sniexit/nginx-resolver.conf"
  sleep 12   # no further edit and no reload query
  expect "recovery logged" "1" "$(podman logs ot-smartdns 2>&1 | grep -c 'nginx accepts its configuration again')"
  expect "recovered: HTTP leaves from the new Exit" "$EXIT_IP" "$(whoami_http exit.test)"
  expect "recovered: SNI leaves from the new Exit" "$EXIT_IP" "$(whoami_sni exit.test)"
  rm -rf "$CUSTOM_D/ch"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "removal stops forwarding" "" "$(whoami_sni exit.test)"
}

test_reload_skips_names_unsafe_for_the_proxy_map() {
  printf 'evil.test;}\nUPPER.Test.\n' > "$CUSTOM_D/80-unsafe.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "unsafe name skipped with a warning" "1" "$(podman logs ot-smartdns 2>&1 | grep -c "skipping invalid name 'evil.test;}'")"
  expect "mixed case and trailing dot accepted" "$EXTERNAL_IP" "$(q A upper.test)"
  expect "nginx still forwards listed names" "origin-ok https" "$(via_sni ot-client)"
  expect "nginx still running" "up" "$(podman exec ot-smartdns sh -c 'kill -0 $(cat /run/sniexit/nginx.pid) && echo up')"
  rm -f "$CUSTOM_D/80-unsafe.lst"; q A reload.domainlist.sniexit.local >/dev/null
}

test_exit_folders_leave_from_the_exit_address() {
  podman exec ot-smartdns ip addr add "$EXIT_IP/32" dev eth0 2>/dev/null
  mkdir -p "$CUSTOM_D/ch" "$CUSTOM_D/philippines" "$CUSTOM_D/nowhere" && chmod 755 "$CUSTOM_D"/*/
  echo "exit.test" > "$CUSTOM_D/ch/sites.lst"
  echo "tls.test" > "$CUSTOM_D/ch/twice.lst"            # also on the Default exit's list
  echo "loc.test" > "$CUSTOM_D/philippines/sites.lst"   # LOC=philippines: the Default exit
  echo "nowhere.test" > "$CUSTOM_D/nowhere/sites.lst"   # no such Exit running
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "Exit's name spoofed" "$EXTERNAL_IP" "$(q A exit.test)"
  expect "SNI proxy connects from the Exit's address" "$EXIT_IP" "$(whoami_sni exit.test)"
  expect "HTTP proxy connects from the Exit's address" "$EXIT_IP" "$(whoami_http exit.test)"
  expect "Default exit's names: no binding" "$SMARTDNS_IP" "$(whoami_sni tls.test)"
  expect "listed twice: the Default exit wins" "$SMARTDNS_IP" "$(whoami_http tls.test)"
  expect "and says so" "yes" \
    "$(podman logs ot-smartdns 2>&1 | grep -q 'tls.test is listed for the Default exit and Exit ch' && echo yes)"
  expect "folder named like LOC: the Default exit" "$SMARTDNS_IP" "$(whoami_sni loc.test)"
  expect "folder without a running Exit: names not listed" "NXDOMAIN" "$(rcode A nowhere.test)"
  expect "and a warning" "yes" "$(podman logs ot-smartdns 2>&1 | grep -q "no Exit 'nowhere' is running" && echo yes)"
  rm -rf "$CUSTOM_D/ch" "$CUSTOM_D/philippines" "$CUSTOM_D/nowhere"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "folder removed: its names no longer forwarded" "" "$(whoami_sni exit.test)"
}

test_default_exit_folder_wins_over_earlier_exits() {
  # ch sorts before philippines (LOC), which is the Default exit and must win all the same.
  podman exec ot-smartdns ip addr add "$EXIT_IP/32" dev eth0 2>/dev/null
  mkdir -p "$CUSTOM_D/ch" "$CUSTOM_D/philippines" && chmod 755 "$CUSTOM_D"/*/
  printf 'loc.test\nexit.test\n' > "$CUSTOM_D/ch/sites.lst"
  echo "loc.test" > "$CUSTOM_D/philippines/sites.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "in LOC's folder and an earlier one: the Default exit wins" "$SMARTDNS_IP" "$(whoami_sni loc.test)"
  expect "and says so" "yes" \
    "$(podman logs ot-smartdns 2>&1 | grep -q 'loc.test is listed for the Default exit and Exit ch: the Default exit used' && echo yes)"
  expect "the other Exit keeps its own names" "$EXIT_IP" "$(whoami_sni exit.test)"
  rm -rf "$CUSTOM_D/ch" "$CUSTOM_D/philippines"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
}

test_proxy_refuses_strangers() {
  expect "stranger: SNI proxy closes" "" "$(via_sni ot-stranger)"
  expect "stranger: HTTP proxy forbidden" "403" \
    "$(podman exec ot-stranger curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H 'Host: tls.test' "http://$SMARTDNS_IP:8080/")"
}

# start_life : a separate Smart DNS container whose processes the lifecycle test may kill
start_life() {
  podman rm -f -t 0 ot-life >/dev/null 2>&1
  podman run -d --name ot-life --network "$NET" -e EXTERNAL_IP="$EXTERNAL_IP" -e UPSTREAMS="$UPSTREAM_IP:53" \
    -e ALLOWED_CLIENTS="$CLIENT_IP" "$IMG" smartdns >/dev/null
  for _ in $(seq 1 30); do podman logs ot-life 2>&1 | grep -q "\[allowed-clients\] ready" && return; sleep 1; done
}
# exit_after <shell command> : run it inside a fresh ot-life, print the container's exit code (or "running")
exit_after() {
  start_life
  podman exec ot-life sh -c "$1"
  timeout 15 podman wait ot-life 2>/dev/null || echo running
}

test_restart_never_loads_the_previous_map() {
  # A restart keeps the container's files: nginx must wait for the new map, not start with the last run's.
  local d=$CUSTOM_D/.restart   # hidden: not part of ot-smartdns's Domain list
  mkdir -p "$d/ch" && chmod 755 "$d" "$d/ch"
  echo "moved.test" > "$d/default.lst"
  podman rm -f -t 0 ot-life >/dev/null 2>&1
  podman run -d --name ot-life --network "$NET" -e EXTERNAL_IP="$EXTERNAL_IP" -e UPSTREAMS="$UPSTREAM_IP:53" \
    -e ALLOWED_CLIENTS="$CLIENT_IP" -v "$d:/etc/sniexit/domains.d:z" -v "$TUNNEL_D:/run/tunnel:ro,z" \
    "$IMG" smartdns >/dev/null
  life_ready 1
  expect "before: the Default exit" ".moved.test 1;" "$(podman exec ot-life grep -v " generation;" /run/sniexit/domains.nginx.applied)"
  mv "$d/default.lst" "$d/ch/sites.lst"
  podman restart -t 5 ot-life >/dev/null
  life_ready 2
  sleep 7   # allowed-clients.sh would by now have replaced an outdated map, and logged it
  expect "after: the Exit" ".moved.test $EXIT_IP;" "$(podman exec ot-life grep -v " generation;" /run/sniexit/domains.nginx.applied)"
  expect "nginx started with the new map, no later correction" "0" \
    "$(podman logs ot-life 2>&1 | grep -c 'Domain list changed')"
  podman rm -f -t 0 ot-life >/dev/null 2>&1
  rm -rf "$d"
}
# life_ready <n> : wait until ot-life has come up for the n-th time
life_ready() {
  for _ in $(seq 1 30); do
    [ "$(podman logs ot-life 2>&1 | grep -c "\[allowed-clients\] ready")" -ge "$1" ] && return
    sleep 1
  done
  bad "ot-life up (start $1)" "not ready after 30 s"
}

# start_with <ALLOWED_CLIENTS> [extra podman args] : print the container's exit code after up to 15 s (or "running")
start_with() {
  local acl=$1; shift
  podman rm -f -t 0 ot-life >/dev/null 2>&1
  podman run -d --name ot-life --network "$NET" -e EXTERNAL_IP="$EXTERNAL_IP" -e UPSTREAMS="$UPSTREAM_IP:53" \
    -e ALLOWED_CLIENTS="$acl" "$@" "$IMG" smartdns >/dev/null
  timeout 15 podman wait ot-life 2>/dev/null || echo running
}

test_allowed_clients_refuse_open_access() {
  expect "0.0.0.0/0 stops the container" "1" "$(start_with "$CLIENT_IP, 0.0.0.0/0")"
  expect "error names the entry" "1" "$(podman logs ot-life 2>&1 | grep -c 'ERROR: .*0.0.0.0/0.*ALLOW_OPEN_ACCESS')"
  expect "0.0.0.0/1 stops the container too" "1" "$(start_with 0.0.0.0/1)"
  expect "/8 is accepted" "running" "$(start_with 10.0.0.0/8)"
  expect "ALLOW_OPEN_ACCESS=1 accepts 0.0.0.0/0" "running" "$(start_with 0.0.0.0/0 -e ALLOW_OPEN_ACCESS=1)"
  expect "and warns" "1" "$(podman logs ot-life 2>&1 | grep -c 'WARN: .*open to everyone')"
  podman rm -f -t 0 ot-life >/dev/null 2>&1
}

test_any_component_exit_stops_container() {
  expect "dnsdist killed -> container exits 1" "1" "$(exit_after 'pkill -x dnsdist')"
  expect "nginx killed -> container exits 1" "1" "$(exit_after 'kill $(cat /run/sniexit/nginx.pid)')"
  expect "allowed-clients loop killed -> container exits 1" "1" "$(exit_after 'pkill -f "allowed-clients.sh loop"')"
}

test_probe_name_is_spoofed_without_list() {
  expect "probe name -> EXTERNAL_IP" "$EXTERNAL_IP" "$(q A probe.sniexit.local)"
  start_life   # no domain list mounted at all
  expect "probe spoof passes with an empty Domain list" "0" \
    "$(podman exec ot-life probe.sh spoof >/dev/null 2>&1; echo $?)"
  podman rm -f -t 0 ot-life >/dev/null 2>&1
}

test_probe() {
  podman exec ot-smartdns probe.sh dns >/dev/null 2>&1;   expect "probe dns ok" "0" "$?"
  podman exec ot-smartdns probe.sh spoof >/dev/null 2>&1; expect "probe spoof ok" "0" "$?"
  podman exec -e EXTERNAL_IP=198.51.100.1 ot-smartdns probe.sh spoof >/dev/null 2>&1
  expect "probe spoof fails when the answer is not EXTERNAL_IP" "1" "$?"
  podman exec ot-smartdns probe.sh tunnel >/dev/null 2>&1; expect "probe tunnel fails without wg0" "1" "$?"
  local line; line=$(podman exec ot-smartdns status 2>&1)
  expect "status line (no tunnel)" \
    "tunnel=no-wg0 server=-(-) handshake=- exit_ip=?(?) exit:ch=down() upstream_dns=ok dnsdist=up nginx=up" "$line"
}

test_unreadable_list_file_is_skipped_with_warning() {
  echo "secret.example" > "$CUSTOM_D/60-unreadable.lst" && chmod 600 "$CUSTOM_D/60-unreadable.lst"
  expect "reload still answered" "127.0.0.7" "$(q A reload.domainlist.sniexit.local)"
  expect "existing name still listed" "$EXTERNAL_IP" "$(q A listed.test)"
  expect "warning names the file" "1" "$(podman logs ot-smartdns 2>&1 | grep -c 'cannot read.*60-unreadable.lst')"
  rm -f "$CUSTOM_D/60-unreadable.lst"
}

test_list_file_names_with_spaces_are_read() {
  echo "spaced.test" > "$CUSTOM_D/70 my list.lst"
  echo "hidden.test" > "$CUSTOM_D/.70-hidden.lst"
  expect "reload query answer" "127.0.0.7" "$(q A reload.domainlist.sniexit.local)"
  expect "name from a file with spaces in its name is listed" "$EXTERNAL_IP" "$(q A spaced.test)"
  expect "hidden file ignored" "NXDOMAIN" "$(rcode A hidden.test)"
  rm -f "$CUSTOM_D/70 my list.lst" "$CUSTOM_D/.70-hidden.lst"
  q A reload.domainlist.sniexit.local >/dev/null
}

# ---- runner -------------------------------------------------------------------------------------------------------
setup
for t in $(declare -F | awk '{print $3}' | grep '^test_' | grep -- "$FILTER"); do
  echo "$t"; "$t"
done
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
