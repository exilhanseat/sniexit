#!/bin/bash
# Smart DNS tests. Runs on the host with Podman, needs no PIA credentials and no image but ours:
#   upstream  : our image running dnsdist with test/fixtures/stub-dnsdist.conf (stand-in Upstream)
#   smartdns  : our image in `smartdns` mode (no Tunnel), pointed at the stand-in
#   origin    : our image running nginx as tls.test (HTTP 80, HTTPS 443, self-signed), resolved by the stand-in
#   clients   : our image idling at fixed addresses: ot-client (allowed by IP), ot-stranger (not allowed),
#               ot-home-a / ot-home-b (allowed only while the DynDNS name home.dyn.test points at them)
# The shared ot-smartdns runs with DOMAIN_LIST_WATCH=0 so its tests decide when a reload happens; the automatic reload
# has its own container (ot-watch, test_auto_reload_*).
# Usage: test/dns.sh [name-filter]
set -u
cd "$(dirname "$0")/.." || exit 1

IMG=sniexit:test
NET=sniexit-dns-test
PFX=10.89.87
UPSTREAM_IP=$PFX.10 SMARTDNS_IP=$PFX.2 CLIENT_IP=$PFX.20 STRANGER_IP=$PFX.30 HOME_A_IP=$PFX.40 HOME_B_IP=$PFX.41 ORIGIN_IP=$PFX.50
EXTERNAL_IP=203.0.113.7
EXIT_IP=$PFX.3   # stands in for an Exit's tunnel address (ADR-0006): a second address of ot-smartdns
EXIT2_IP=$PFX.4  # a second Exit, de (ch sorts first); the Default exit's address is stand-in 10.185.0.2
FILTER=${1:-}
CUSTOM_D=$(mktemp -d) && chmod 755 "$CUSTOM_D"   # mounted as the operator's domains.d (dnsdist runs as its own user)
STUB_D=$(mktemp -d) && chmod 755 "$STUB_D"       # stand-in's answer for home.dyn.test: an IPv4 address or "fail"
TUNNEL_D=$(mktemp -d) && chmod 755 "$TUNNEL_D"   # mounted as /run/tunnel: the Exits list tunnel.sh would write
TLS_D=$(mktemp -d) && chmod 755 "$TLS_D"         # disposable CA and certificates for the DNS over TLS tests
DOT_IP=$PFX.60 DOT2_IP=$PFX.61 DOH_IP=$PFX.64
CLIENTS="ot-client:$CLIENT_IP ot-stranger:$STRANGER_IP ot-home-a:$HOME_A_IP ot-home-b:$HOME_B_IP"

pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
# expect <name> <expected> <actual>
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }

cleanup() {
  podman rm -f -t 0 ot-upstream ot-smartdns ot-client ot-stranger ot-home-a ot-home-b ot-origin ot-life ot-access ot-retry ot-watch ot-dot ot-dot2 ot-doh ot-metrics >/dev/null 2>&1
  podman network rm -f "$NET" >/dev/null 2>&1
}
trap 'cleanup; rm -rf "$CUSTOM_D" "$STUB_D" "$TUNNEL_D" "$TLS_D"' EXIT

# exit_records <dir> <ch address> <de address> [alias] : the running Exits as tunnel.sh up publishes them in
# <dir>/exits: the Default exit (with its folder alias, if any), then the Exits ch and de. Smart DNS gets no LOC.
exit_records() {
  printf 'default wg0 10.185.0.2%s\nexit ch wg1 101 %s\nexit de wg2 102 %s\n' "${4:+ alias=$4}" "$2" "$3" > "$1/exits"
}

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

wait_dns() { # [container]: wait until Smart DNS has started and resolved Allowed clients (readiness only; tests assert via DNS)
  local c=${1:-ot-smartdns}
  for _ in $(seq 1 30); do
    podman logs "$c" 2>&1 | grep -q "\[allowed-clients\] ready" && sleep 2 && return 0
    sleep 1
  done
  echo "Smart DNS did not come up; logs:"; podman logs "$c" 2>&1 | tail -30; return 1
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
  exit_records "$TUNNEL_D" "$EXIT_IP" "$EXIT2_IP" philippines
  podman run -d --name ot-smartdns --network "$NET" --ip "$SMARTDNS_IP" \
    -e EXTERNAL_IP="$EXTERNAL_IP" -e UPSTREAMS="$UPSTREAM_IP:53" -e ALLOWED_CLIENTS="$CLIENT_IP, home.dyn.test" \
    -e DISCOVERY_SUFFIXES="watched.test, bad..name" \
    -e DOMAIN_LIST_WATCH=0 --cap-add NET_ADMIN \
    -v "$CUSTOM_D:/etc/sniexit/domains.d:Z" -v "$TUNNEL_D:/run/tunnel:ro,Z" \
    "$IMG" smartdns >/dev/null || exit 1
  wait_dns || { cleanup; exit 1; }
  podman run --rm -v "$PWD/test/fixtures/make-test-certs.sh:/make.sh:ro,Z" -v "$TLS_D:/out:Z" --entrypoint bash "$IMG" /make.sh /out \
    || { echo "cannot generate the test certificates"; cleanup; exit 1; }
  for c in ot-client ot-stranger; do podman cp "$TLS_D/ca.crt" "$c:/tmp/dot-ca.crt" || exit 1; done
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
  exit_records "$d/.tunnel" "$access_exit" "$EXIT2_IP"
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
  expect "Allowed clients check names its list on loopback" "1" "$(podman exec ot-smartdns curl -s http://127.0.0.1:8081/acl | grep -c '^acl-[0-9]*$')"
  expect "Allowed clients check matches the list's marker" "return 200 $(podman exec ot-smartdns curl -s http://127.0.0.1:8081/acl);" \
    "$(podman exec ot-smartdns cat /run/sniexit/allowed-clients.generation)"
  expect "Allowed clients check is not reachable from clients" "" "$(podman exec ot-client curl -s --max-time 3 "http://$SMARTDNS_IP:8081/acl")"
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

test_exit_ties_and_specificity() {
  # Two Exits that are not the Default exit: the alphabetically first wins a shared name (with a warning); a more
  # specific name on another Exit keeps its own Exit, and the shorter name its own.
  podman exec ot-smartdns ip addr add "$EXIT_IP/32" dev eth0 2>/dev/null
  podman exec ot-smartdns ip addr add "$EXIT2_IP/32" dev eth0 2>/dev/null
  mkdir -p "$CUSTOM_D/ch" "$CUSTOM_D/de" && chmod 755 "$CUSTOM_D"/*/
  printf 'tie.test\nspec.test\n' > "$CUSTOM_D/ch/l.lst"
  printf 'tie.test\nvideo.spec.test\n' > "$CUSTOM_D/de/l.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "tie between two Exits: the alphabetically first (ch)" "$EXIT_IP" "$(whoami_sni tie.test)"
  expect "and says so" "yes" "$(podman logs ot-smartdns 2>&1 | grep -q 'tie.test is listed for Exit ch and Exit de: Exit ch used' && echo yes)"
  expect "more specific name on another Exit keeps that Exit (SNI)" "$EXIT2_IP" "$(whoami_sni video.spec.test)"
  expect "more specific name on another Exit keeps that Exit (HTTP)" "$EXIT2_IP" "$(whoami_http video.spec.test)"
  expect "the shorter name keeps its own Exit" "$EXIT_IP" "$(whoami_sni spec.test)"
  expect "a sibling of the specific name falls to the shorter one" "$EXIT_IP" "$(whoami_sni other.spec.test)"
  rm -rf "$CUSTOM_D/ch" "$CUSTOM_D/de"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
}

# ---- Exclusions (domain-list/03) ----------------------------------------------------------------------------------
# "!name" excludes a subtree; the most specific suffix wins. Names under ex.test resolve at the stand-in Upstream to
# the origin (A 10.89.87.50, AAAA 2001:db8::50), so a Spoof (EXTERNAL_IP, empty AAAA) is told apart from the Upstream.

# excl_settle : wait for the last reload to reach nginx (the proxies adopt a map ~5 s after publication)
excl_settle() { q A reload.domainlist.sniexit.local >/dev/null; sleep 7; }

test_exclusion_longest_suffix_wins() {
  podman exec ot-smartdns ip addr add "$EXIT_IP/32" dev eth0 2>/dev/null
  mkdir -p "$CUSTOM_D/ch" && chmod 755 "$CUSTOM_D/ch"
  printf 'ex.test\n!api.ex.test\n' > "$CUSTOM_D/81-excl.lst"
  echo "pay.api.ex.test" > "$CUSTOM_D/ch/81-excl.lst"   # re-included, and on its own Exit
  excl_settle
  local n
  for n in ex.test www.ex.test; do
    expect "$n: A is spoofed" "$EXTERNAL_IP" "$(q A "$n")"
    expect "$n: AAAA is an empty NOERROR" "NOERROR/" "$(rcode AAAA "$n")/$(q AAAA "$n")"
    expect "$n: HTTP leaves from the Default exit" "$SMARTDNS_IP" "$(whoami_http "$n")"
    expect "$n: SNI leaves from the Default exit" "$SMARTDNS_IP" "$(whoami_sni "$n")"
  done
  for n in api.ex.test v1.api.ex.test deep.v1.api.ex.test; do
    expect "$n: A goes to the Upstream" "10.89.87.50" "$(q A "$n")"
    expect "$n: AAAA goes to the Upstream" "2001:db8::50" "$(q AAAA "$n")"
    expect "$n: HTTP is refused" "403" "$(http_code ot-client "$n")"
    expect "$n: SNI is refused" "" "$(via_sni ot-client "$n")"
  done
  for n in pay.api.ex.test x.pay.api.ex.test; do
    expect "$n: A is spoofed again" "$EXTERNAL_IP" "$(q A "$n")"
    expect "$n: AAAA is an empty NOERROR" "NOERROR/" "$(rcode AAAA "$n")/$(q AAAA "$n")"
    expect "$n: HTTP uses its own Exit" "$EXIT_IP" "$(whoami_http "$n")"
    expect "$n: SNI uses its own Exit" "$EXIT_IP" "$(whoami_sni "$n")"
  done
  rm -rf "$CUSTOM_D/ch" "$CUSTOM_D/81-excl.lst"
  excl_settle
  expect "everything unlisted again" "10.89.87.50" "$(q A www.ex.test)"
}

test_exclusion_added_and_removed_by_manual_reload() {
  printf 'ex.test\n' > "$CUSTOM_D/82-excl.lst"
  excl_settle
  expect "before: A is spoofed" "$EXTERNAL_IP" "$(q A api.ex.test)"
  expect "before: HTTP forwarded" "origin-ok http" "$(via_http ot-client api.ex.test)"
  expect "before: SNI forwarded" "origin-ok https" "$(via_sni ot-client api.ex.test)"
  printf '!api.ex.test\n' > "$CUSTOM_D/83-excl.lst"
  excl_settle
  expect "added: A goes to the Upstream" "10.89.87.50" "$(q A api.ex.test)"
  expect "added: HTTP refused" "403" "$(http_code ot-client api.ex.test)"
  expect "added: SNI refused" "" "$(via_sni ot-client api.ex.test)"
  expect "added: the parent still forwarded" "origin-ok https" "$(via_sni ot-client www.ex.test)"
  printf 'pay.api.ex.test\n' >> "$CUSTOM_D/83-excl.lst"
  excl_settle
  expect "re-included name added: forwarded" "origin-ok https" "$(via_sni ot-client pay.api.ex.test)"
  expect "re-included name added: the excluded name still refused" "" "$(via_sni ot-client api.ex.test)"
  printf '!api.ex.test\n' > "$CUSTOM_D/83-excl.lst"
  excl_settle
  expect "re-included name removed: refused again" "403" "$(http_code ot-client pay.api.ex.test)"
  rm -f "$CUSTOM_D/83-excl.lst"
  excl_settle
  expect "removed: A is spoofed again" "$EXTERNAL_IP" "$(q A api.ex.test)"
  expect "removed: HTTP forwarded again" "origin-ok http" "$(via_http ot-client api.ex.test)"
  expect "removed: SNI forwarded again" "origin-ok https" "$(via_sni ot-client api.ex.test)"
  rm -f "$CUSTOM_D/82-excl.lst"
  excl_settle
}

test_exclusion_tie_excludes_and_warns() {
  podman exec ot-smartdns ip addr add "$EXIT_IP/32" dev eth0 2>/dev/null
  mkdir -p "$CUSTOM_D/ch" && chmod 755 "$CUSTOM_D/ch"
  printf 'tie.ex.test\ntie2.ex.test\n' > "$CUSTOM_D/84-tie.lst"
  printf '!TIE.ex.test.\n' > "$CUSTOM_D/ch/84-tie.lst"        # another folder, case and a trailing dot
  printf '!tie2.ex.test\n' > "$CUSTOM_D/85-tie.lst"            # same folder, another file
  excl_settle
  expect "tie across folders: A goes to the Upstream" "10.89.87.50" "$(q A tie.ex.test)"
  expect "tie across folders: HTTP refused" "403" "$(http_code ot-client tie.ex.test)"
  expect "tie across folders: SNI refused" "" "$(via_sni ot-client tie.ex.test)"
  expect "tie across files: refused" "403" "$(http_code ot-client tie2.ex.test)"
  expect "tie warned (folders)" "yes" \
    "$(podman logs ot-smartdns 2>&1 | grep -q 'tie.ex.test is listed for the Default exit and excluded in Exit ch: excluded' && echo yes)"
  expect "tie warned (files)" "yes" \
    "$(podman logs ot-smartdns 2>&1 | grep -q 'tie2.ex.test is listed for the Default exit and excluded in the Default exit: excluded' && echo yes)"
  rm -rf "$CUSTOM_D/ch" "$CUSTOM_D/84-tie.lst" "$CUSTOM_D/85-tie.lst"
  excl_settle
}

test_untrustworthy_exit_records_forward_nothing() {
  # A missing or malformed list of running Exits must not send a folder's names through a guessed Exit: not through
  # the Default exit (LOC is not consulted: the container has none), not through another Exit. Top-level lists keep
  # working. A repaired list is picked up by the next reload.
  podman exec ot-smartdns ip addr add "$EXIT_IP/32" dev eth0 2>/dev/null
  mkdir -p "$CUSTOM_D/ch" "$CUSTOM_D/philippines" && chmod 755 "$CUSTOM_D"/*/
  echo "exit.test" > "$CUSTOM_D/ch/sites.lst"
  echo "loc.test" > "$CUSTOM_D/philippines/sites.lst"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "good records: Exit folder" "$EXIT_IP" "$(whoami_sni exit.test)"
  expect "good records: alias folder is the Default exit" "$SMARTDNS_IP" "$(whoami_sni loc.test)"
  printf 'ch wg1 101 %s\n' "$EXIT_IP" > "$TUNNEL_D/exits"   # the old format: no Default record
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "malformed records: the Exit folder is not forwarded" "" "$(whoami_sni exit.test)"
  expect "malformed records: the alias folder is not guessed" "" "$(whoami_sni loc.test)"
  expect "malformed records: top-level names still work" "$SMARTDNS_IP" "$(whoami_sni tls.test)"
  expect "malformed records: warned" "yes" "$(podman logs ot-smartdns 2>&1 | grep -q 'cannot trust the list of running Exits' && echo yes)"
  rm -f "$TUNNEL_D/exits"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "no records: the Exit folder is not forwarded" "" "$(whoami_sni exit.test)"
  expect "no records: the alias folder is not guessed" "" "$(whoami_sni loc.test)"
  exit_records "$TUNNEL_D" "$EXIT_IP" "$EXIT2_IP" philippines
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
  expect "repaired records: Exit folder again" "$EXIT_IP" "$(whoami_sni exit.test)"
  expect "repaired records: alias folder again" "$SMARTDNS_IP" "$(whoami_sni loc.test)"
  rm -rf "$CUSTOM_D/ch" "$CUSTOM_D/philippines"
  q A reload.domainlist.sniexit.local >/dev/null
  sleep 7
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
    -e ALLOWED_CLIENTS="$CLIENT_IP" -e DOMAIN_LIST_WATCH=0 -v "$d:/etc/sniexit/domains.d:z" -v "$TUNNEL_D:/run/tunnel:ro,z" \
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
  expect "Domain list watch killed -> container exits 1" "1" "$(exit_after 'pkill -f domainlist-watch.sh')"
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
    "tunnel=no-wg0 server=-(-) handshake=- exit_ip=?(?) exit:ch=down() exit:de=down() upstream_dns=ok dnsdist=up nginx=up" "$line"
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

# ---- Automatic reload (domain-list/02) ----------------------------------------------------------------------------
# ot-watch runs with the Domain list watch on (the default), LOC=philippines and one running Exit "ch". Every check
# waits for what an operator or client would see, never for the log alone; times run from the edit (T0). Each test
# leaves the Domain list empty. The shared ot-smartdns has the watch off, so its tests keep deciding when to reload.
WATCH_IP=$PFX.62 WATCH_EXIT=$PFX.63 WATCH_D=$CUSTOM_D/.watch WATCH_LIMIT=10
T0=0
now() { date +%s.%N; }
wlog() { podman logs ot-watch 2>&1; }
# wcount <extended regex> : how often the log matches
wcount() { wlog | grep -cE "$1"; }
wdns() { podman exec ot-client dig +short +time=2 +tries=1 @"$WATCH_IP" -p 5300 "$1" A 2>&1; }
wsni() { podman exec ot-client curl -sk --max-time 3 --resolve "$1:8443:$WATCH_IP" "https://$1:8443/" 2>/dev/null; }
whttp() { podman exec ot-client curl -s --max-time 3 -H "Host: $1" "http://$WATCH_IP:8080/" 2>/dev/null; }
whttp_code() { podman exec ot-client curl -s -o /dev/null -w '%{http_code}' --max-time 3 -H "Host: $1" "http://$WATCH_IP:8080/" 2>/dev/null; }
wwho_sni() { podman exec ot-client curl -sk --max-time 3 --resolve "$1:8443:$WATCH_IP" "https://$1:8443/whoami" 2>/dev/null; }
wwho_http() { podman exec ot-client curl -s --max-time 3 -H "Host: $1" "http://$WATCH_IP:8080/whoami" 2>/dev/null; }
# settles <label> <expected> <seconds> <command...> : ok once the command prints <expected>, if within <seconds> of T0
settles() {
  local label=$1 want=$2 limit=$3 got el; shift 3
  while :; do
    got=$("$@")
    el=$(awk -v a="$T0" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }')
    if [ "$got" = "$want" ]; then
      if awk -v e="$el" -v l="$limit" 'BEGIN { exit !(e <= l) }'; then ok "$label (${el} s)"
      else bad "$label" "took ${el} s, limit ${limit} s"; fi
      return
    fi
    if awk -v e="$el" -v l="$limit" 'BEGIN { exit !(e > l) }'; then bad "$label" "expected '$want' within ${limit} s, last '$got'"; return; fi
    sleep 0.5
  done
}
# listed_in <seconds> <label> <name> : DNS, SNI proxy and HTTP proxy all serve the name within <seconds> of T0
listed_in() {
  settles "$2: DNS spoofs $3" "$EXTERNAL_IP" "$1" wdns "$3"
  settles "$2: SNI proxy forwards $3" "origin-ok https" "$1" wsni "$3"
  settles "$2: HTTP proxy forwards $3" "origin-ok http" "$1" whttp "$3"
}
# unlisted_in <seconds> <label> <name> : the name is back at the Upstream and both proxies refuse it
unlisted_in() {
  settles "$2: DNS gives $3 to the Upstream" "$ORIGIN_IP" "$1" wdns "$3"
  settles "$2: SNI proxy closes $3" "" "$1" wsni "$3"
  settles "$2: HTTP proxy refuses $3" "403" "$1" whttp_code "$3"
}
# edit_at <command...> : run the edit and start the clock
edit_at() { "$@"; T0=$(now); }

watch_up() {
  podman container exists ot-watch 2>/dev/null && return
  mkdir -p "$WATCH_D/ch" "$WATCH_D/philippines" "$CUSTOM_D/.watch-tunnel" && chmod 755 "$WATCH_D" "$WATCH_D"/*/ "$CUSTOM_D/.watch-tunnel"
  echo "default wg0 10.185.0.2 alias=philippines
exit ch wg1 101 $WATCH_EXIT" > "$CUSTOM_D/.watch-tunnel/exits"
  podman run -d --name ot-watch --network "$NET" --ip "$WATCH_IP" --cap-add NET_ADMIN -e EXTERNAL_IP="$EXTERNAL_IP" \
    -e UPSTREAMS="$UPSTREAM_IP:53" -e ALLOWED_CLIENTS="$CLIENT_IP" \
    -v "$WATCH_D:/etc/sniexit/domains.d:z" -v "$CUSTOM_D/.watch-tunnel:/run/tunnel:ro,z" "$IMG" smartdns >/dev/null
  for _ in $(seq 1 30); do wlog | grep -q "\[allowed-clients\] ready" && break; sleep 1; done
  podman exec ot-watch ip addr add "$WATCH_EXIT/32" dev eth0
}
# watch_reset : empty Domain list (Exit folders ch and philippines present), then let the watch and the proxies settle
watch_reset() {
  find "$WATCH_D" -mindepth 1 -delete
  mkdir -p "$WATCH_D/ch" "$WATCH_D/philippines" && chmod 755 "$WATCH_D"/*/
  watch_settle
}
# watch_settle : wait for the last change to reach nginx (the applied map equals the published one), then a quiet moment
watch_settle() {
  sleep 3
  for _ in $(seq 1 20); do
    podman exec ot-watch cmp -s /run/sniexit/domains.nginx /run/sniexit/domains.nginx.applied && break
    sleep 1
  done
  sleep 3
}

test_auto_reload_follows_create_edit_replace_rename_delete() {
  watch_up; watch_reset
  local d=$WATCH_D mt sz
  edit_at eval 'echo "alpha1.auto.test" > "$d/10-auto.lst"'
  listed_in $WATCH_LIMIT "create" alpha1.auto.test
  # Same size, same second: neither size nor timestamp tells; the content does.
  mt=$(stat -c %Y "$d/10-auto.lst") sz=$(stat -c %s "$d/10-auto.lst")
  edit_at eval 'echo "alpha2.auto.test" > "$d/10-auto.lst"; touch -d "@$mt" "$d/10-auto.lst"'
  expect "the edit kept size and timestamp" "$mt $sz" "$(stat -c '%Y %s' "$d/10-auto.lst")"
  listed_in $WATCH_LIMIT "same-size edit" alpha2.auto.test
  unlisted_in $WATCH_LIMIT "same-size edit" alpha1.auto.test
  # Atomic replacement: an editor writes a hidden temporary file and renames it over the list.
  edit_at eval 'echo "alpha3.auto.test" > "$d/.10-auto.lst.tmp"; mv -f "$d/.10-auto.lst.tmp" "$d/10-auto.lst"'
  listed_in $WATCH_LIMIT "atomic replacement" alpha3.auto.test
  unlisted_in $WATCH_LIMIT "atomic replacement" alpha2.auto.test
  # Renames: out of *.lst the names leave the list, back in they return.
  edit_at mv "$d/10-auto.lst" "$d/10-auto.txt"
  unlisted_in $WATCH_LIMIT "rename away from .lst" alpha3.auto.test
  edit_at mv "$d/10-auto.txt" "$d/20-renamed.lst"
  listed_in $WATCH_LIMIT "rename to a .lst" alpha3.auto.test
  expect "the log names the file that left the list" "yes" "$(wlog | grep -q 'files changed (removed: 10-auto.lst)' && echo yes)"
  expect "the log names the file that joined it" "yes" "$(wlog | grep -q 'files changed (added: 20-renamed.lst)' && echo yes)"
  expect "the log names an edited file" "yes" "$(wlog | grep -q 'files changed (changed: 10-auto.lst)' && echo yes)"
  # Spaces in the file name.
  edit_at eval 'echo "spaced1.auto.test" > "$d/30 my list.lst"'
  listed_in $WATCH_LIMIT "file name with spaces" spaced1.auto.test
  edit_at eval 'echo "spaced2.auto.test" > "$d/30 my list.lst"'
  listed_in $WATCH_LIMIT "edit of a file with spaces" spaced2.auto.test
  expect "the log names a file with spaces" "yes" "$(wlog | grep -q 'changed: 30 my list.lst' && echo yes)"
  # Deletion.
  edit_at rm -f "$d/20-renamed.lst" "$d/30 my list.lst"
  unlisted_in $WATCH_LIMIT "deletion" alpha3.auto.test
  unlisted_in $WATCH_LIMIT "deletion" spaced2.auto.test
  watch_reset
}

test_auto_reload_follows_names_between_exits() {
  watch_up; watch_reset
  local d=$WATCH_D mt sz
  edit_at eval 'echo "mover.auto.test" > "$d/10-move.lst"'
  listed_in $WATCH_LIMIT "default exit" mover.auto.test
  expect "SNI leaves from the Default exit" "$WATCH_IP" "$(wwho_sni mover.auto.test)"
  expect "HTTP leaves from the Default exit" "$WATCH_IP" "$(wwho_http mover.auto.test)"
  # Move into an Exit folder, no reload query sent.
  edit_at mv "$d/10-move.lst" "$d/ch/10-move.lst"
  settles "move to Exit ch: SNI leaves from the Exit's address" "$WATCH_EXIT" $WATCH_LIMIT wwho_sni mover.auto.test
  settles "move to Exit ch: HTTP leaves from the Exit's address" "$WATCH_EXIT" $WATCH_LIMIT wwho_http mover.auto.test
  expect "move to Exit ch: still spoofed" "$EXTERNAL_IP" "$(wdns mover.auto.test)"
  # The folder named like LOC is the Default exit (approved alias): an edit inside it is picked up too.
  edit_at mv "$d/ch/10-move.lst" "$d/philippines/10-move.lst"
  settles "move to the folder named like LOC: SNI leaves from the Default exit" "$WATCH_IP" $WATCH_LIMIT wwho_sni mover.auto.test
  settles "move to the folder named like LOC: HTTP leaves from the Default exit" "$WATCH_IP" $WATCH_LIMIT wwho_http mover.auto.test
  edit_at mv "$d/philippines/10-move.lst" "$d/ch/10-move.lst"
  settles "move back to Exit ch: SNI" "$WATCH_EXIT" $WATCH_LIMIT wwho_sni mover.auto.test
  # An edit inside an Exit folder that keeps size and timestamp.
  mt=$(stat -c %Y "$d/ch/10-move.lst") sz=$(stat -c %s "$d/ch/10-move.lst")
  edit_at eval 'echo "movex.auto.test" > "$d/ch/10-move.lst"; touch -d "@$mt" "$d/ch/10-move.lst"'
  expect "the edit kept size and timestamp" "$mt $sz" "$(stat -c '%Y %s' "$d/ch/10-move.lst")"
  listed_in $WATCH_LIMIT "same-size edit inside an Exit folder" movex.auto.test
  settles "same-size edit inside an Exit folder: SNI from the Exit" "$WATCH_EXIT" $WATCH_LIMIT wwho_sni movex.auto.test
  settles "same-size edit inside an Exit folder: HTTP from the Exit" "$WATCH_EXIT" $WATCH_LIMIT wwho_http movex.auto.test
  unlisted_in $WATCH_LIMIT "same-size edit inside an Exit folder" mover.auto.test
  # Removal.
  edit_at rm -f "$d/ch/10-move.lst"
  unlisted_in $WATCH_LIMIT "deletion inside an Exit folder" movex.auto.test
  watch_reset
}

test_auto_reload_unknown_and_removed_folders() {
  watch_up; watch_reset
  local d=$WATCH_D before
  edit_at eval 'echo "kept.auto.test" > "$d/ch/10-kept.lst"'
  listed_in $WATCH_LIMIT "Exit ch list" kept.auto.test
  settles "Exit ch: leaves from its address" "$WATCH_EXIT" $WATCH_LIMIT wwho_sni kept.auto.test
  # A folder added while running is no Exit: skipped with a restart warning, never sent through another Exit.
  before=$(wcount "no Exit 'nowhere' is running")
  mkdir -p "$d/nowhere" && chmod 755 "$d/nowhere"
  edit_at eval 'echo "orphan.auto.test" > "$d/nowhere/10-orphan.lst"'
  settles "new folder: warned that a restart is needed" "yes" $WATCH_LIMIT \
    eval "[ \"\$(wcount \"no Exit 'nowhere' is running: its lists are skipped until a restart\")\" -gt $before ] && echo yes"
  unlisted_in $WATCH_LIMIT "new folder is skipped" orphan.auto.test
  expect "new folder: other Exits keep their names" "$WATCH_EXIT" "$(wwho_sni kept.auto.test)"
  # A folder removed while running: its names are unlisted, its Tunnel is left alone.
  edit_at rm -rf "$d/ch"
  unlisted_in $WATCH_LIMIT "removed folder" kept.auto.test
  expect "removed folder: the Exit's Tunnel (address) stays up" "1" "$(podman exec ot-watch ip -4 addr show dev eth0 | grep -c "inet $WATCH_EXIT/32")"
  expect "removed folder: the running Exits list is untouched" "default wg0 10.185.0.2 alias=philippines
exit ch wg1 101 $WATCH_EXIT" "$(cat "$CUSTOM_D/.watch-tunnel/exits")"
  expect "removed folder: the container keeps running" "running" "$(podman inspect -f '{{.State.Status}}' ot-watch)"
  expect "removed folder: names never fall back to the Default exit" "" "$(wwho_sni kept.auto.test)"
  # The Exit is still running, so a folder of that name works again without a restart.
  mkdir -p "$d/ch" && chmod 755 "$d/ch"
  edit_at eval 'echo "kept.auto.test" > "$d/ch/10-kept.lst"'
  listed_in $WATCH_LIMIT "folder of a running Exit re-added" kept.auto.test
  settles "re-added folder: leaves from the Exit's address" "$WATCH_EXIT" $WATCH_LIMIT wwho_sni kept.auto.test
  watch_reset
  rm -rf "$d/nowhere"
}

test_auto_reload_coalesces_bursts() {
  watch_up; watch_reset
  local d=$WATCH_D changed requested nginx i
  changed=$(wcount 'Domain list files changed')
  requested=$(wcount 'reload requested')
  nginx=$(wcount 'Domain list changed: proxies follow')
  T0=$(now)
  # Eight edits over about two seconds, across files and folders, one transient file that is gone again.
  for i in 1 2 3 4 5 6 7 8; do
    echo "burst$i.auto.test" > "$d/10-burst-a.lst"
    echo "burstb$i.auto.test" > "$d/ch/10-burst-b.lst"
    echo "transient.auto.test" > "$d/90-transient.lst"; [ "$i" -lt 8 ] || rm -f "$d/90-transient.lst"
    sleep 0.25
  done
  listed_in $((WATCH_LIMIT + 2)) "burst (clock from its first edit)" burst8.auto.test
  listed_in $((WATCH_LIMIT + 2)) "burst (clock from its first edit)" burstb8.auto.test
  sleep 8   # the proxies' follow-up, and any second reload there might wrongly be
  expect "burst: one automatic reload" "$((requested + 1))" "$(wcount 'reload requested')"
  expect "burst: one change logged" "$((changed + 1))" "$(wcount 'Domain list files changed')"
  expect "burst: the log names the files" "1" \
    "$(wlog | grep 'Domain list files changed' | tail -1 | grep -c 'added: .*10-burst-a.lst')"
  expect "burst: nginx reloaded once for it" "$((nginx + 1))" "$(wcount 'Domain list changed: proxies follow')"
  expect "burst: intermediate edit never listed" "$ORIGIN_IP" "$(wdns burst3.auto.test)"
  expect "burst: a file gone before the burst ended never listed" "$ORIGIN_IP" "$(wdns transient.auto.test)"
  expect "burst: removed name not forwarded" "" "$(wsni burst1.auto.test)"
  # An edit that is undone at once changes nothing.
  requested=$(wcount 'reload requested')
  echo "flip.auto.test" > "$d/20-flip.lst"; sleep 0.4; rm -f "$d/20-flip.lst"
  sleep 6
  expect "edit undone within a poll: no reload" "$requested" "$(wcount 'reload requested')"
  watch_reset
}

test_auto_reload_does_nothing_while_idle() {
  watch_up; watch_reset
  local d=$WATCH_D before after
  edit_at eval 'echo "idle.auto.test" > "$d/10-idle.lst"'
  listed_in $WATCH_LIMIT "baseline" idle.auto.test
  watch_settle
  counts() {
    echo "$(wcount 'Domain list files changed') $(wcount 'reload requested') $(wcount 'Domain list changed: proxies follow')" \
      "$(wcount 'domain list reloaded') $(podman exec ot-watch cksum /run/sniexit/domains.nginx.applied) $(wcount 'WARN')"
  }
  before=$(counts)
  sleep 20
  after=$(counts)
  expect "20 s idle: no change detected, no reload, no nginx reload, map and warnings unchanged" "$before" "$after"
  # Touching, hidden files, other extensions and directories' own timestamps are no change.
  touch "$d/10-idle.lst" "$d/ch"
  echo "ignored.auto.test" > "$d/notes.txt"; echo "ignored.auto.test" > "$d/.hidden.lst"; echo "ignored.auto.test" > "$d/ch/readme.md"
  sleep 8
  expect "touch and unrelated files: no reload" "$before" "$(counts)"
  expect "unrelated files do not list names" "$ORIGIN_IP" "$(wdns ignored.auto.test)"
  watch_reset
}

test_manual_reload_still_applies_at_once() {
  watch_up; watch_reset
  local d=$WATCH_D
  echo "manual.auto.test" > "$d/10-manual.lst"
  expect "reload query answer" "127.0.0.7" "$(wdns reload.domainlist.sniexit.local)"
  expect "DNS follows at once, without waiting for the watch" "$EXTERNAL_IP" "$(wdns manual.auto.test)"
  T0=$(now)
  settles "proxies follow a manual reload as before: SNI" "origin-ok https" 7 wsni manual.auto.test
  settles "proxies follow a manual reload as before: HTTP" "origin-ok http" 7 whttp manual.auto.test
  sleep 6   # the watch sees the same edit: whatever it does, the result is the same list
  expect "the watch leaves the manual result in place: DNS" "$EXTERNAL_IP" "$(wdns manual.auto.test)"
  expect "the watch leaves the manual result in place: SNI" "origin-ok https" "$(wsni manual.auto.test)"
  watch_reset
}

test_auto_reload_recovers_from_a_failed_publication() {
  watch_up; watch_reset
  local d=$WATCH_D failed
  edit_at eval 'echo "recold.auto.test" > "$d/10-rec.lst"'
  listed_in $WATCH_LIMIT "before the failure" recold.auto.test
  watch_settle
  failed=$(wcount 'WARN: automatic Domain list reload failed')
  podman exec ot-watch mkdir /run/sniexit/domains.nginx.tmp   # the map can no longer be published
  edit_at eval 'echo "recnew.auto.test" > "$d/10-rec.lst"'
  settles "failed publication is reported by the watch, with a next step" "$((failed + 1))" $WATCH_LIMIT \
    wcount 'WARN: automatic Domain list reload failed.*Next:'
  expect "prior list kept for DNS" "$EXTERNAL_IP" "$(wdns recold.auto.test)"
  expect "new name not listed yet" "$ORIGIN_IP" "$(wdns recnew.auto.test)"
  expect "prior list kept for the proxies" "origin-ok https" "$(wsni recold.auto.test)"
  sleep 12   # several retries fail with the same cause
  expect "the failure is logged once, not on every retry" "$((failed + 1))" "$(wcount 'WARN: automatic Domain list reload failed')"
  echo "reclatest.auto.test" > "$d/10-rec.lst"   # edited again while failing: the latest wins
  podman exec ot-watch rmdir /run/sniexit/domains.nginx.tmp
  T0=$(now)
  listed_in 15 "recovered without a reload query" reclatest.auto.test
  settles "recovered: the intermediate edit was never listed" "$ORIGIN_IP" 15 wdns recnew.auto.test
  unlisted_in 15 "recovered" recold.auto.test
  expect "recovery logged once" "1" "$(wcount 'automatic Domain list reload works again')"
  watch_reset
}

test_auto_reload_warns_again_after_the_files_revert_during_an_outage() {
  watch_up; watch_reset
  local d=$WATCH_D failed recovered
  edit_at eval 'echo "revold.auto.test" > "$d/10-rev.lst"'
  listed_in $WATCH_LIMIT "before the outage" revold.auto.test
  watch_settle
  failed=$(wcount 'WARN: automatic Domain list reload failed') recovered=$(wcount 'automatic Domain list reload works again')
  podman exec ot-watch mkdir /run/sniexit/domains.nginx.tmp
  edit_at eval 'echo "revnew.auto.test" > "$d/10-rev.lst"'
  settles "first outage warned" "$((failed + 1))" $WATCH_LIMIT wcount 'WARN: automatic Domain list reload failed'
  echo "revold.auto.test" > "$d/10-rev.lst"   # back to what was applied, publication still blocked
  sleep 8
  podman exec ot-watch rmdir /run/sniexit/domains.nginx.tmp
  T0=$(now)
  settles "revert during the outage: recovery logged once" "$((recovered + 1))" 15 wcount 'automatic Domain list reload works again'
  expect "revert during the outage: the old list is active" "$EXTERNAL_IP" "$(wdns revold.auto.test)"
  expect "revert during the outage: the edit that was undone is not" "$ORIGIN_IP" "$(wdns revnew.auto.test)"
  watch_settle
  podman exec ot-watch mkdir /run/sniexit/domains.nginx.tmp
  edit_at eval 'echo "revnew2.auto.test" > "$d/10-rev.lst"'
  settles "second outage warns again" "$((failed + 2))" $WATCH_LIMIT wcount 'WARN: automatic Domain list reload failed'
  podman exec ot-watch rmdir /run/sniexit/domains.nginx.tmp
  T0=$(now)
  listed_in 15 "after the second outage" revnew2.auto.test
  watch_reset
}

# wrecord : dnsdist's record of the lists it loaded (domainlist.read)
wrecord() { podman exec ot-watch cat /run/sniexit/domainlist.read 2>/dev/null; }
wrecord_count() { wrecord | grep -c "$1"; }

test_auto_reload_acknowledges_the_bytes_dnsdist_parsed() {
  watch_up; watch_reset
  local d=$WATCH_D marker
  printf 'recA.auto.test\n# comment\n' > "$d/10-rec.lst"
  printf 'recB.auto.test\n' > "$d/ch/10-rec.lst"
  mkdir -p "$d/nowhere" && chmod 755 "$d/nowhere"; echo "recC.auto.test" > "$d/nowhere/10-rec.lst"
  echo "unreadable.auto.test" > "$d/20-secret.lst" && chmod 600 "$d/20-secret.lst"
  T0=$(now)
  settles "lists published" "$EXTERNAL_IP" 12 wdns recA.auto.test
  expect "record starts with the map's generation marker" "$(podman exec ot-watch sed -n 1p /run/sniexit/domains.nginx)" "$(wrecord | sed -n 1p)"
  expect "record: folders, with ch running and nowhere skipped" "D ch run|D nowhere skip|D philippines run" "$(wrecord | grep '^D ' | paste -sd'|')"
  expect "record: the exact bytes of a list" "F 25 10-rec.lst" "$(wrecord | grep '^F .* 10-rec.lst$' | head -1)"
  expect "record: a list in an Exit folder" "F 15 ch/10-rec.lst" "$(wrecord | grep -x 'F [0-9]* ch/10-rec.lst')"
  expect "record: a list dnsdist could not read" "U 20-secret.lst" "$(wrecord | grep '^U ')"
  expect "record: lists of a skipped folder are not in it" "0" "$(wrecord | grep -c 'nowhere/')"
  expect "record: the comment is part of the bytes" "1" "$(wrecord | grep -c '^# comment$')"
  expect "unreadable list: not listed" "$ORIGIN_IP" "$(wdns unreadable.auto.test)"
  # No churn: an unreadable list and a skipped folder cause no request while idle.
  local requested; requested=$(wcount 'reload requested')
  sleep 15
  expect "idle with an unreadable list and a skipped folder: no request" "$requested" "$(wcount 'reload requested')"
  # The permission fix is a change: it reloads and the list is read.
  chmod 644 "$d/20-secret.lst"; T0=$(now)
  settles "after chmod: listed" "$EXTERNAL_IP" 12 wdns unreadable.auto.test
  expect "after chmod: the record has its bytes" "1" "$(wrecord | grep -c '^F 21 20-secret.lst$')"
  watch_reset
  rm -rf "$d/nowhere"
}

test_auto_reload_survives_a_record_that_cannot_be_written() {
  watch_up; watch_reset
  local d=$WATCH_D failed
  edit_at eval 'echo "ackold.auto.test" > "$d/10-ack.lst"'
  listed_in $WATCH_LIMIT "before" ackold.auto.test
  watch_settle
  failed=$(wcount 'Domain list published, but')
  # The record cannot be renamed into place (a directory is in the way) after the map was published.
  podman exec ot-watch sh -c 'rm -f /run/sniexit/domainlist.read && mkdir /run/sniexit/domainlist.read'
  edit_at eval 'echo "acknew.auto.test" > "$d/10-ack.lst"'
  settles "the failure is logged, with a next step" "$((failed + 1))" 15 wcount 'Domain list published, but .* could not be written.*Next:'
  expect "DNS follows the published map" "$EXTERNAL_IP" "$(wdns acknew.auto.test)"
  settles "the proxies follow the published map" "origin-ok https" 15 wsni acknew.auto.test
  expect "the update counts as failed (reload answers SERVFAIL)" "SERVFAIL" \
    "$(podman exec ot-client dig +time=2 +tries=1 @"$WATCH_IP" -p 5300 reload.domainlist.sniexit.local A 2>&1 | sed -n 's/.*status: \([A-Z]*\).*/\1/p')"
  sleep 12
  expect "the failure is logged once" "$((failed + 1))" "$(wcount 'Domain list published, but')"
  podman exec ot-watch rmdir /run/sniexit/domainlist.read
  T0=$(now)
  settles "recovered: the record describes the files again" "1" 20 wrecord_count '^F 17 10-ack.lst$'
  expect "the new list is still active" "$EXTERNAL_IP" "$(wdns acknew.auto.test)"
  expect "the old name is gone" "$ORIGIN_IP" "$(wdns ackold.auto.test)"
  watch_reset
}

test_auto_reload_recovers_from_a_rejected_nginx_configuration() {
  watch_up; watch_reset
  local d=$WATCH_D resolver
  podman exec ot-watch ip addr add "$WATCH_EXIT/32" dev eth0 2>/dev/null
  edit_at eval 'echo "rejmove.auto.test" > "$d/10-rej.lst"'
  listed_in $WATCH_LIMIT "before the failure" rejmove.auto.test
  expect "before: HTTP leaves from the Default exit" "$WATCH_IP" "$(wwho_http rejmove.auto.test)"
  expect "before: SNI leaves from the Default exit" "$WATCH_IP" "$(wwho_sni rejmove.auto.test)"
  watch_settle
  # An include nginx rejects makes every reload fail, whatever the map says.
  resolver=$(podman exec ot-watch cat /run/sniexit/nginx-resolver.conf)
  podman exec ot-watch sh -c 'echo "invalid;" > /run/sniexit/nginx-resolver.conf'
  edit_at mv "$d/10-rej.lst" "$d/ch/10-rej.lst"
  sleep 12
  expect "during: HTTP still leaves from the old Exit (nothing applied)" "$WATCH_IP" "$(wwho_http rejmove.auto.test)"
  expect "during: SNI still leaves from the old Exit" "$WATCH_IP" "$(wwho_sni rejmove.auto.test)"
  expect "rejection logged once, with a next step" "1" "$(wcount 'nginx rejects its configuration.*nginx -t -c')"
  podman exec ot-watch sh -c "echo '$resolver' > /run/sniexit/nginx-resolver.conf"
  T0=$(now)
  settles "recovered without a reload query: HTTP leaves from the new Exit" "$WATCH_EXIT" 15 wwho_http rejmove.auto.test
  settles "recovered without a reload query: SNI leaves from the new Exit" "$WATCH_EXIT" 15 wwho_sni rejmove.auto.test
  expect "recovery logged" "1" "$(wcount 'nginx accepts its configuration again')"
  watch_reset
}

test_auto_reload_can_be_turned_off() {
  expect "the shared Smart DNS runs without the watch" "1" "$(podman logs ot-smartdns 2>&1 | grep -c 'automatic reload is off')"
  echo "off.auto.test" > "$CUSTOM_D/90-off.lst"
  sleep 6
  expect "no automatic reload when off" "$ORIGIN_IP" "$(q A off.auto.test)"
  expect "manual reload still applies" "127.0.0.7" "$(q A reload.domainlist.sniexit.local)"
  expect "after the manual reload" "$EXTERNAL_IP" "$(q A off.auto.test)"
  rm -f "$CUSTOM_D/90-off.lst"; q A reload.domainlist.sniexit.local >/dev/null
}

# ---- Allowed clients: a failed update is retried by each consumer on its own ---------------------------------------
# ot-retry follows the DynDNS name retry.dyn.test (ot-home-a, ot-home-b and ot-stranger take turns as the client). The
# Egress policy is a real nftables set behind the real egress.sh (the policy's drop rules are not needed to see what
# the list holds); shims in front of nft and nginx fail on demand and count their calls.
# Every ot-retry gets an address no earlier one had: netavark gives each container a new random MAC, and a client that
# talked to the previous instance keeps its old MAC for that IP for a while (its packets to the new one are lost for
# several seconds), so reusing an address makes the first check of a test depend on the clients' neighbour caches.
RETRY_IP='' RETRY_NEXT=70
retry_at() { echo "$1" > "$STUB_D/retry"; }
retry_refresh() { podman exec ot-retry dig +short +time=2 +tries=1 @127.0.0.1 -p 5300 reload.acl.sniexit.local >/dev/null; }
retry_logs() { podman logs ot-retry 2>&1; }
# retry_count <extended regex> : how often the log matches
retry_count() { retry_logs | grep -cE "$1"; }
# retry_calls <file> : lines in a shim's call record (0 when none)
retry_calls() { podman exec ot-retry sh -c "cat '$1' 2>/dev/null | wc -l"; }
# retry_set : the Egress policy's list, as one line
retry_set() { podman exec ot-retry nft list set inet egress clients 2>&1 | grep -o 'elements = {.*}' | sed 's/elements = { //; s/ }//; s/,//g' | tr ' ' '\n' | sort | paste -sd' '; }
# retry_fail nft|nginx [mode] / retry_ok nft|nginx : make that consumer fail (nginx: "reload" or "test") or work again
retry_fail() { podman exec ot-retry sh -c "echo '${2:-fail}' > /tmp/fail-$1"; }
retry_ok() { podman exec ot-retry rm -f "/tmp/fail-$1"; }
# retry_via <client> sni|http : the proxy's answer for tls.test
retry_via() {
  if [ "$2" = sni ]; then sni_via "$RETRY_IP" "$1" tls.test
  else podman exec "$1" curl -s --max-time 5 -H "Host: tls.test" "http://$RETRY_IP:8080/" 2>/dev/null; fi
}
retry_dns() { [ -n "$(podman exec "$1" dig +time=2 +tries=1 @"$RETRY_IP" -p 5300 example.com A 2>&1 | sed -n 's/.*status: \([A-Z]*\).*/\1/p')" ] && echo yes || echo no; }
# retry_access <client> : "dns sni http" as yes/no for that client
retry_access() {
  local dns sni http
  dns=$(retry_dns "$1")
  [ "$(retry_via "$1" sni)" = "origin-ok https" ] && sni=yes || sni=no
  [ "$(retry_via "$1" http)" = "origin-ok http" ] && http=yes || http=no
  echo "$dns $sni $http"
}
# retry_sni_only <client> : "yes"/"no": does the SNI proxy serve it
retry_sni_only() { [ "$(retry_via "$1" sni)" = "origin-ok https" ] && echo yes || echo no; }

start_retry() {
  local d=$CUSTOM_D/.retry   # hidden: not part of ot-smartdns's Domain list
  local bin=$CUSTOM_D/.retry-bin   # shims in front of the real nft and nginx (PATH has /usr/local/sbin first)
  mkdir -p "$d" "$bin" && chmod 755 "$d" "$bin" && echo "tls.test" > "$d/default.lst"
  cat > "$bin/nft" <<'SHIM'
#!/bin/sh
if [ "$1" = -f ]; then
  in=$(cat); echo "$in" | tr '\n' ' ' >> /tmp/nft-calls; echo >> /tmp/nft-calls
  [ -e /tmp/fail-nft ] && { echo "nft: injected failure" >&2; exit 1; }
  echo "$in" | /usr/sbin/nft -f -; exit $?
fi
exec /usr/sbin/nft "$@"
SHIM
  cat > "$bin/nginx" <<'SHIM'
#!/bin/sh
mode=$(cat /tmp/fail-nginx 2>/dev/null); t= r=
for a; do case $a in -t) t=1;; reload) r=1;; esac; done
[ -n "$t" ] && [ "$mode" = test ] && { echo "nginx: [emerg] injected rejection in /etc/nginx/sniexit.conf:1" >&2; exit 1; }
[ -n "$r" ] && [ "$mode" = reload ] && { echo "nginx: [error] injected reload failure" >&2; echo fail >> /tmp/nginx-reloads; exit 1; }
[ -n "$r" ] && [ "$mode" = silent ] && { echo fail >> /tmp/nginx-reloads; exit 1; }
[ -n "$r" ] && [ "$mode" = noop ] && { echo noop >> /tmp/nginx-reloads; exit 0; }   # exit 0, no signal sent
/usr/sbin/nginx "$@"; rc=$?
[ -n "$r" ] && echo "ok$rc" >> /tmp/nginx-reloads
exit $rc
SHIM
  chmod 755 "$bin/nft" "$bin/nginx"
  retry_at "$HOME_A_IP"
  podman rm -f -t 0 ot-retry >/dev/null 2>&1
  [ "$RETRY_NEXT" -le 99 ] || { echo "start_retry: out of fixture addresses"; exit 1; }
  RETRY_IP=$PFX.$RETRY_NEXT RETRY_NEXT=$((RETRY_NEXT + 1))
  podman run -d --name ot-retry --network "$NET" --ip "$RETRY_IP" --cap-add NET_ADMIN -e EXTERNAL_IP="$EXTERNAL_IP" \
    -e UPSTREAMS="$UPSTREAM_IP:53" -e ALLOWED_CLIENTS="retry.dyn.test" -v "$d:/etc/sniexit/domains.d:z" \
    -v "$bin:/usr/local/sbin:ro,z" "$IMG" smartdns >/dev/null
  # Nothing may be cached about the new address yet (see RETRY_IP above).
  local c held=""
  for c in ot-home-a ot-home-b ot-stranger; do held="$held$(podman exec "$c" ip neigh show "$RETRY_IP")"; done
  expect "retry fixture: no client holds a neighbour entry for the new ot-retry address" "" "$held"
  for _ in $(seq 1 30); do retry_logs | grep -q "\[allowed-clients\] ready" && break; sleep 1; done
  # The Egress policy: its real list, without the drop rules. egress.sh clients only needs this state.
  retry_policy
  podman exec ot-retry egress.sh clients /run/sniexit/allowed-clients.acl >/dev/null
}
# retry_policy : the Egress policy as setup and `egress.sh closed` leave it: the table, and the last list egress.sh kept
retry_policy() {
  podman exec -i ot-retry sh -c 'mkdir -p /run/egress && echo eth0 > /run/egress/iface && nft -f -' <<'RULES'
table inet egress
delete table inet egress
table inet egress {
  set clients { type ipv4_addr; flags interval; auto-merge; }
}
RULES
  podman exec ot-retry sh -c 'l=$(paste -sd, /run/egress/clients 2>/dev/null); [ -z "$l" ] || nft add element inet egress clients "{ $l }"'
}

# A failing consumer must not stay out of date because the desired addresses stopped changing.
test_allowed_clients_retry_egress_policy() {
  local a b c calls shown
  a=$HOME_A_IP b=$HOME_B_IP c=$STRANGER_IP
  start_retry
  sleep 7   # the list reaches the Egress policy as soon as it exists
  expect "Egress policy holds the list" "$a 127.0.0.0/8" "$(retry_set)"
  expect "before: A has DNS, SNI and HTTP" "yes yes yes" "$(retry_access ot-home-a)"
  expect "before: B has none" "no no no" "$(retry_access ot-home-b)"

  retry_fail nft
  retry_at "$b"; retry_refresh; sleep 8
  expect "Egress policy failure: warned once, naming the next step" "1" "$(retry_count 'WARN: Egress policy.*Allowed clients.*Next:')"
  expect "failure: the old list stays in the Egress policy" "$a 127.0.0.0/8" "$(retry_set)"
  calls=$(retry_calls /tmp/nft-calls)
  sleep 12   # the DynDNS address is unchanged now
  if [ "$(retry_calls /tmp/nft-calls)" -gt "$calls" ]; then ok "unchanged input: the update is attempted again"
  else bad "unchanged input: the update is attempted again" "no attempt in 12 s"; fi
  shown=$(( $(retry_calls /tmp/nft-calls) - calls ))
  if [ "$shown" -le 4 ]; then ok "retries are paced (no tight loop)"; else bad "retries are paced (no tight loop)" "$shown attempts in 12 s"; fi
  expect "repeated failures are not logged again" "1" "$(retry_count 'WARN: Egress policy.*Allowed clients')"
  expect "failure: DNS already follows (B yes, A no)" "yes no" "$(retry_dns ot-home-b) $(retry_dns ot-home-a)"

  # A newer change supersedes the pending retry: only the latest list is ever applied.
  retry_at "$c"; retry_refresh; sleep 7
  retry_ok nft; sleep 7
  expect "recovery: the latest list is in the Egress policy" "$c 127.0.0.0/8" "$(retry_set)"
  expect "recovery logged once" "1" "$(retry_count 'Egress policy accepts the Allowed clients list again')"
  expect "recovery: the latest client has DNS, SNI and HTTP" "yes yes yes" "$(retry_access ot-stranger)"
  expect "recovery: the superseded client has none" "no no no" "$(retry_access ot-home-b)"
  expect "recovery: the previous client has none" "no no no" "$(retry_access ot-home-a)"
  expect "recovery: loopback still answered" "NOERROR" \
    "$(podman exec ot-retry dig +time=2 +tries=1 @127.0.0.1 -p 5300 example.com A | sed -n 's/.*status: \([A-Z]*\).*/\1/p')"

  # Idle: nothing is applied again.
  calls=$(retry_calls /tmp/nft-calls); shown=$(retry_count 'Allowed clients on the service ports')
  retry_refresh; sleep 12
  expect "idle refreshes do not touch the Egress policy" "$calls" "$(retry_calls /tmp/nft-calls)"
  expect "idle refreshes log no update" "$shown" "$(retry_count 'Allowed clients on the service ports')"

  # The last known address survives a failed lookup, and the policy keeps it.
  retry_at fail; retry_refresh; sleep 7
  expect "lookup failure: last known address kept in the Egress policy" "$c 127.0.0.0/8" "$(retry_set)"
  expect "lookup failure: last known client still served" "yes yes yes" "$(retry_access ot-stranger)"
  podman rm -f -t 0 ot-retry >/dev/null 2>&1
  rm -rf "$CUSTOM_D/.retry" "$CUSTOM_D/.retry-bin"
}

test_allowed_clients_retry_nginx() {
  local a b n shown
  a=$HOME_A_IP b=$HOME_B_IP
  start_retry
  sleep 7
  expect "before: A has DNS, SNI and HTTP" "yes yes yes" "$(retry_access ot-home-a)"
  retry_fail nginx reload
  retry_at "$b"; retry_refresh; sleep 8
  expect "nginx failure: warned once, naming the next step" "1" \
    "$(retry_count 'WARN: .*proxies keep the previous Allowed clients.*Next:')"
  expect "nginx failure: DNS already follows" "yes no" "$(retry_dns ot-home-b) $(retry_dns ot-home-a)"
  expect "nginx failure: the proxies still serve the old list (B, A)" "no yes" "$(retry_sni_only ot-home-b) $(retry_sni_only ot-home-a)"
  n=$(retry_calls /tmp/nginx-reloads)
  sleep 12
  if [ "$(retry_calls /tmp/nginx-reloads)" -gt "$n" ]; then ok "unchanged input: the reload is attempted again"
  else bad "unchanged input: the reload is attempted again" "no attempt in 12 s"; fi
  shown=$(( $(retry_calls /tmp/nginx-reloads) - n ))
  if [ "$shown" -le 4 ]; then ok "reload retries are paced"; else bad "reload retries are paced" "$shown attempts in 12 s"; fi
  expect "repeated failures are not logged again" "1" "$(retry_count 'WARN: .*proxies keep the previous Allowed clients')"
  retry_ok nginx; sleep 7
  expect "recovery: new client has DNS, SNI and HTTP" "yes yes yes" "$(retry_access ot-home-b)"
  expect "recovery: old client has none" "no no no" "$(retry_access ot-home-a)"
  expect "recovery logged once" "1" "$(retry_count 'proxies follow Allowed clients again')"
  n=$(retry_calls /tmp/nginx-reloads)
  retry_refresh; sleep 12
  expect "idle refreshes do not reload nginx" "$n" "$(retry_calls /tmp/nginx-reloads)"

  # A rejected configuration is retried the same way, and a newer change supersedes the pending one.
  retry_fail nginx test
  retry_at "$a"; retry_refresh; sleep 8
  expect "nginx -t rejection: warned once with its error" "1" "$(retry_count 'nginx rejects its configuration.*injected rejection')"
  sleep 12
  expect "unchanged rejection is not logged again" "1" "$(retry_count 'nginx rejects its configuration.*injected rejection')"
  expect "rejection: the proxies still serve the previous list (A, B)" "no yes" "$(retry_sni_only ot-home-a) $(retry_sni_only ot-home-b)"
  retry_at "$STRANGER_IP"; retry_refresh; sleep 7
  retry_ok nginx; sleep 7
  expect "after the rejection: the latest client is served" "yes yes yes" "$(retry_access ot-stranger)"
  expect "after the rejection: the superseded client is refused" "no no no" "$(retry_access ot-home-a)"
  expect "after the rejection: the earlier client is refused" "no no no" "$(retry_access ot-home-b)"
  podman rm -f -t 0 ot-retry >/dev/null 2>&1
  rm -rf "$CUSTOM_D/.retry" "$CUSTOM_D/.retry-bin"
}

test_allowed_clients_retry_survives_restart() {
  # The Egress policy failed before a restart; the files are unchanged afterwards and nothing may stay out of date.
  local a b
  a=$HOME_A_IP b=$HOME_B_IP
  start_retry
  sleep 7
  retry_fail nft
  retry_at "$b"; retry_refresh; sleep 8
  expect "before the restart: the Egress policy is out of date" "$a 127.0.0.0/8" "$(retry_set)"
  retry_ok nft
  podman restart -t 5 ot-retry >/dev/null
  for _ in $(seq 1 30); do [ "$(retry_count '\[allowed-clients\] ready')" -ge 2 ] && break; sleep 1; done
  retry_policy   # a restart finds a fresh network namespace: the policy is rebuilt (egress.sh closed) from its last list
  sleep 8
  expect "after the restart with unchanged files: the Egress policy has the current list" "$b 127.0.0.0/8" "$(retry_set)"
  expect "after the restart: the current client is served" "yes yes yes" "$(retry_access ot-home-b)"
  expect "after the restart: the old client is not" "no no no" "$(retry_access ot-home-a)"
  podman rm -f -t 0 ot-retry >/dev/null 2>&1
  rm -rf "$CUSTOM_D/.retry" "$CUSTOM_D/.retry-bin"
}

test_allowed_clients_retry_edges() {
  local a b c before
  a=$HOME_A_IP b=$HOME_B_IP c=$STRANGER_IP
  start_retry
  sleep 7
  # A applied, B fails, back to A (nothing left to apply), B fails again: the second outage is logged too.
  retry_fail nft
  retry_at "$b"; retry_refresh; sleep 8
  retry_at "$a"; retry_refresh; sleep 7
  expect "back to the applied list: the earlier failure is closed" "1" "$(retry_count 'Egress policy holds the current Allowed clients list again')"
  retry_at "$b"; retry_refresh; sleep 8
  expect "the same failure after a reversion is logged again" "2" "$(retry_count 'WARN: Egress policy.*Allowed clients.*Next:')"
  retry_ok nft; sleep 7
  expect "recovered to B" "$b 127.0.0.0/8" "$(retry_set)"
  retry_fail nginx reload
  retry_at "$a"; retry_refresh; sleep 8
  retry_at "$b"; retry_refresh; sleep 7
  retry_at "$a"; retry_refresh; sleep 8
  expect "nginx: the same failure after a reversion is logged again" "2" "$(retry_count 'WARN: nginx reload failed')"
  retry_ok nginx; sleep 7

  # A reload that fails without a word is a failure too.
  retry_fail nginx silent
  retry_at "$c"; retry_refresh; sleep 8
  expect "silent nginx reload failure warns, with the exit status" "1" "$(retry_count 'WARN: nginx reload failed \(no output, exit status 1\)')"
  retry_ok nginx; sleep 7
  expect "silent failure recovered: client served" "yes yes yes" "$(retry_access ot-stranger)"

  # A refresh request that arrives while a retry is pending is read first: the superseded list is not retried again.
  retry_fail nft
  retry_at "$a"; retry_refresh; sleep 8      # A is pending (and failing)
  retry_at "$b"; retry_refresh
  # Counted once the refresh is requested: a retry the loop began just before the request is still legitimate.
  before=$(podman exec ot-retry sh -c "grep -c '$a' /tmp/nft-calls")
  sleep 7
  expect "newer input: the superseded list is not attempted again" "$before" "$(podman exec ot-retry sh -c "grep -c '$a' /tmp/nft-calls")"
  retry_ok nft; sleep 7
  expect "newer input wins" "$b 127.0.0.0/8" "$(retry_set)"
  podman rm -f -t 0 ot-retry >/dev/null 2>&1
  rm -rf "$CUSTOM_D/.retry" "$CUSTOM_D/.retry-bin"
}

test_allowed_clients_retry_unconfirmed_reload() {
  # `nginx -s reload` exiting 0 only means the signal was sent. The new list counts as applied once the running nginx
  # proves it loaded exactly that list, even though the Domain list map (and its own proof) did not change.
  local a b n shown
  a=$HOME_A_IP b=$HOME_B_IP
  start_retry
  sleep 7
  retry_fail nginx noop
  retry_at "$b"; retry_refresh; sleep 12
  expect "unconfirmed reload: the proxies still serve the old list (B, A)" "no yes" "$(retry_sni_only ot-home-b) $(retry_sni_only ot-home-a)"
  expect "unconfirmed reload: warned once" "1" "$(retry_count 'WARN: .*proxies keep the previous Allowed clients.*Next:')"
  n=$(retry_calls /tmp/nginx-reloads)
  sleep 20
  if [ "$(retry_calls /tmp/nginx-reloads)" -gt "$n" ]; then ok "unconfirmed reload: tried again on unchanged input"
  else bad "unconfirmed reload: tried again on unchanged input" "no attempt in 20 s"; fi
  shown=$(( $(retry_calls /tmp/nginx-reloads) - n ))
  if [ "$shown" -le 3 ]; then ok "unconfirmed reload: retries are bounded"; else bad "unconfirmed reload: retries are bounded" "$shown attempts in 20 s"; fi
  expect "unconfirmed reload: still warned once" "1" "$(retry_count 'WARN: .*proxies keep the previous Allowed clients')"
  retry_ok nginx; sleep 12
  expect "confirmed: new client has DNS, SNI and HTTP" "yes yes yes" "$(retry_access ot-home-b)"
  expect "confirmed: old client has none" "no no no" "$(retry_access ot-home-a)"
  expect "confirmed: recovery logged once" "1" "$(retry_count 'proxies follow Allowed clients again')"
  n=$(retry_calls /tmp/nginx-reloads)
  retry_refresh; sleep 12
  expect "confirmed: idle refreshes do not reload nginx" "$n" "$(retry_calls /tmp/nginx-reloads)"
  podman rm -f -t 0 ot-retry >/dev/null 2>&1
  rm -rf "$CUSTOM_D/.retry" "$CUSTOM_D/.retry-bin"
}

# ---- DNS over TLS (encrypted-dns/01) ---------------------------------------------------------------------------------
# Disposable CA and certificates (test/fixtures/make-test-certs.sh), the stand-in Upstream, one Allowed client and one
# stranger. Containers run `smartdns` mode, as the other tests do; the Egress policy and Reply routing over TLS are in
# test/egress.sh.

# dot_secrets <name> <cert file> <key file> : a secrets directory with those files as tls_cert and tls_key (mode 600)
dot_secrets() {
  local d=$TLS_D/$1; mkdir -p "$d"; chmod 755 "$d"
  [ -z "$2" ] || cp "$TLS_D/$2" "$d/tls_cert"
  [ -z "$3" ] || cp "$TLS_D/$3" "$d/tls_key"
  chmod 600 "$d"/tls_* 2>/dev/null; echo "$d"
}
# dot_run <container> <ip> <podman run args> : Smart DNS with those secrets, started in the background and awaited
dot_run() {
  local name=$1 ip=$2; shift 2
  podman run -d --name "$name" --network "$NET" --ip "$ip" \
    -e EXTERNAL_IP="$EXTERNAL_IP" -e UPSTREAMS="$UPSTREAM_IP:53" -e ALLOWED_CLIENTS="$CLIENT_IP" -e DOMAIN_LIST_WATCH=0 \
    --cap-add NET_ADMIN -v "$CUSTOM_D:/etc/sniexit/domains.d:Z" -v "$TUNNEL_D:/run/tunnel:ro,Z" "$@" "$IMG" smartdns >/dev/null \
    && wait_dns "$name"
}
# dot <type> <name> [client] [server ip] [tls hostname] : the short answer over DNS over TLS; the certificate is checked
# against the test CA and the host name (default dns.test)
dot() {
  podman exec "${3:-ot-client}" dig +tls +tls-ca=/tmp/dot-ca.crt +tls-hostname="${5:-dns.test}" +time=3 +tries=1 +short \
    @"${4:-$DOT_IP}" -p 8530 "$2" "$1" 2>&1
}
# dot_rcode <type> <name> [client] [server ip] [tls hostname] : the response code; empty if there is no answer
dot_rcode() {
  podman exec "${3:-ot-client}" dig +tls +tls-ca=/tmp/dot-ca.crt +tls-hostname="${5:-dns.test}" +time=3 +tries=1 \
    @"${4:-$DOT_IP}" -p 8530 "$2" "$1" 2>&1 | sed -n 's/.*status: \([A-Z]*\).*/\1/p'
}
# plain <type> <name> [client] [server ip] : the short answer over plain DNS (UDP) from that server
plain() { podman exec "${3:-ot-client}" dig +short +time=3 +tries=1 @"${4:-$DOT_IP}" -p 5300 "$2" "$1" 2>&1; }
# dot_refuses <label> <phrase> <podman run args> : startup stops with exit 1 and an ERROR [DoT] line containing the
# phrase, and nothing printed contains key data
dot_refuses() {
  local label=$1 phrase=$2 out rc k line; shift 2
  out=$(timeout 90 podman run --rm --network none -e EXTERNAL_IP="$EXTERNAL_IP" -e ALLOWED_CLIENTS="$CLIENT_IP" "$@" "$IMG" smartdns 2>&1); rc=$?
  expect "$label: startup stops (exit 1)" "1" "$rc"
  if grep -F "ERROR [DoT]" <<<"$out" | grep -qF -- "$phrase"; then ok "$label: ERROR [DoT] names the problem ($phrase)"
  else bad "$label: ERROR [DoT] names the problem" "wanted '$phrase' in: $(echo "$out" | tail -3)"; fi
  expect "$label: no service started" "0" "$(grep -c 'Smart DNS started' <<<"$out")"
  local leaked=0
  for k in tls_key other.key encrypted.key; do
    line=$(sed -n 2p "$TLS_D/$k"); grep -qF -- "$line" <<<"$out" && leaked=1
  done
  grep -q 'PRIVATE KEY' <<<"$out" && leaked=1
  expect "$label: no key data in the output" "0" "$leaked"
}

# dot_ensure : ot-dot (Smart DNS with the good pair at the default secrets paths) is running; tests run alphabetically
dot_ensure() {
  [ -n "$(podman ps -q -f name=ot-dot\$)" ] && return 0
  podman rm -f -t 0 ot-dot >/dev/null 2>&1
  dot_run ot-dot "$DOT_IP" -v "$(dot_secrets good tls_cert tls_key):/run/secrets:ro,Z" || { bad "start with a certificate" "see logs above"; return 1; }
}

test_dot_off_without_a_configured_pair() {
  expect "no pair: nothing listens on 8530" "no" "$(podman exec ot-smartdns sh -c 'nc -z -w 2 127.0.0.1 8530 && echo yes || echo no')"
  expect "no pair: a TLS query gets no answer" "" "$(dot_rcode A listed.test ot-client "$SMARTDNS_IP")"
  expect "no pair: no DoT line in the log" "0" "$(podman logs ot-smartdns 2>&1 | grep -c '\[DoT\]')"
  expect "no pair: plain DNS works" "$EXTERNAL_IP" "$(q A listed.test)"
  expect "the dnsdist configuration has no TLS listener without DOT_CERT" "0" \
    "$(podman exec ot-smartdns sh -c 'dnsdist -C /etc/dnsdist/dnsdist.conf --check-config 2>&1 | grep -ci "tls"')"
}

test_dot_startup_errors() {
  local both
  both=$(dot_secrets both tls_cert tls_key)
  dot_refuses "certificate without key" "a certificate (/run/secrets/tls_cert) but no key" -v "$(dot_secrets cert-only tls_cert ""):/run/secrets:ro,Z"
  dot_refuses "key without certificate" "a key (/run/secrets/tls_key) but no certificate" -v "$(dot_secrets key-only "" tls_key):/run/secrets:ro,Z"
  dot_refuses "TLS_CERT set, TLS_KEY not" "half configured" -e TLS_CERT=/run/secrets/tls_cert -v "$(dot_secrets cert-only2 "" ""):/run/secrets:ro,Z"
  dot_refuses "TLS_CERT names a missing file" "/nope/cert.pem is missing" -e TLS_CERT=/nope/cert.pem -v "$both:/run/secrets:ro,Z"
  dot_refuses "TLS_KEY names a missing file" "/nope/key.pem is missing" -e TLS_KEY=/nope/key.pem -v "$both:/run/secrets:ro,Z"
  dot_refuses "certificate is a directory" "not a file" -e TLS_CERT=/etc -v "$both:/run/secrets:ro,Z"
  dot_refuses "unreadable pair" "not readable" --user 65534 -v "$both:/run/secrets:ro,Z"
  dot_refuses "garbage certificate" "not a PEM certificate" -v "$(dot_secrets bad-cert other.key tls_key):/run/secrets:ro,Z"
  dot_refuses "garbage key" "not a usable PEM private key" -v "$(dot_secrets bad-key tls_cert ca.crt):/run/secrets:ro,Z"
  dot_refuses "encrypted key" "encrypted keys are not supported" -v "$(dot_secrets enc-key tls_cert encrypted.key):/run/secrets:ro,Z"
  dot_refuses "key of another certificate" "does not belong to the certificate" -v "$(dot_secrets mismatch tls_cert other.key):/run/secrets:ro,Z"
}

test_dot_serves_listed_and_unlisted_names() {
  dot_ensure || return
  expect "enabled line logged" "1" "$(podman logs ot-dot 2>&1 | grep -c 'INFO \[DoT\] DNS over TLS enabled on container port 8530 (certificate expires')"
  expect "no key data in the log" "0" "$(podman logs ot-dot 2>&1 | grep -c -e 'PRIVATE KEY' -e "$(sed -n 2p "$TLS_D/tls_key")")"
  expect "the mode 600 key was read (dnsdist is listening)" "yes" "$(podman exec ot-dot sh -c 'nc -z -w 2 127.0.0.1 8530 && echo yes || echo no')"
  expect "listed name: Spoof" "$EXTERNAL_IP" "$(dot A listed.test)"
  expect "name under a listed name: Spoof" "$EXTERNAL_IP" "$(dot A sub.listed.test)"
  expect "unlisted name: the Upstream's answer" "192.0.2.1" "$(dot A example.com)"
  expect "unlisted name: same answer as plain DNS" "$(plain A example.com)" "$(dot A example.com)"
  local t
  for t in AAAA HTTPS MX TXT; do
    expect "listed name, $t over TLS: NOERROR" "NOERROR" "$(dot_rcode "$t" listed.test)"
    expect "listed name, $t over TLS: no answer" "" "$(dot "$t" listed.test)"
  done
  for t in AAAA TXT; do
    expect "unlisted name, $t over TLS: same as plain DNS" "$(plain "$t" example.com)" "$(dot "$t" example.com)"
    expect "unlisted name, $t over TLS: same response code" "$(podman exec ot-client dig +time=3 +tries=1 @"$DOT_IP" -p 5300 example.com "$t" | sed -n 's/.*status: \([A-Z]*\).*/\1/p')" "$(dot_rcode "$t" example.com)"
  done
  expect "an unlisted name still goes upstream (not the listed stub's answer)" "NXDOMAIN" "$(dot_rcode A nothere.test)"
  expect "the Probe name over TLS" "$EXTERNAL_IP" "$(dot A probe.sniexit.local)"
}

test_dot_verifies_the_certificate_name() {
  dot_ensure || return
  expect "matching host name: answered" "NOERROR" "$(dot_rcode A listed.test)"
  expect "another host name: verification fails, no answer" "" "$(dot_rcode A listed.test ot-client "$DOT_IP" wrong.test)"
  expect "a client without the test CA: verification fails" "" \
    "$(podman exec ot-client dig +tls +tls-ca=/etc/ssl/certs/ca-certificates.crt +tls-hostname=dns.test +time=3 +tries=1 @"$DOT_IP" -p 8530 listed.test A 2>&1 | sed -n 's/.*status: \([A-Z]*\).*/\1/p')"
  expect "the served certificate is the supplied one" "CN=dns.test" \
    "$(podman exec ot-client sh -c "echo | openssl s_client -connect $DOT_IP:8530 -servername dns.test 2>/dev/null | openssl x509 -noout -subject" | sed 's/^subject=.*CN *= */CN=/')"
  expect "TLS 1.2 or later: TLS 1.1 is refused" "no" \
    "$(podman exec ot-client sh -c "echo | openssl s_client -connect $DOT_IP:8530 -tls1_1 2>&1 | grep -q 'BEGIN CERTIFICATE' && echo yes || echo no")"
}

test_dot_access_and_plain_dns() {
  dot_ensure || return
  expect "Allowed client: answered over TLS" "$EXTERNAL_IP" "$(dot A listed.test ot-client)"
  expect "stranger: no answer over TLS" "" "$(dot_rcode A listed.test ot-stranger)"
  expect "stranger: no answer over plain DNS either" "" "$(podman exec ot-stranger dig +time=2 +tries=1 @"$DOT_IP" -p 5300 listed.test A 2>&1 | sed -n 's/.*status: \([A-Z]*\).*/\1/p')"
  expect "plain DNS (UDP) beside TLS" "$EXTERNAL_IP" "$(plain A listed.test)"
  expect "plain DNS (TCP) beside TLS" "$EXTERNAL_IP" "$(podman exec ot-client dig +tcp +short +time=3 +tries=1 @"$DOT_IP" -p 5300 listed.test A)"
  expect "the SNI proxy beside TLS" "ok" "$(podman exec ot-client curl -sk --max-time 5 --resolve "tls.test:8443:$DOT_IP" https://tls.test:8443/ 2>/dev/null | head -c2 | grep -q . && echo ok || echo none)"
  expect "the loopback resolver for the proxies is untouched" "yes" "$(podman exec ot-dot sh -c 'dig +short +time=2 +tries=1 @127.0.0.1 -p 5301 example.com A | grep -q . && echo yes || echo no')"
}

test_dot_path_overrides_and_expired_certificate() {
  podman rm -f -t 0 ot-dot2 >/dev/null 2>&1
  local d; d=$(dot_secrets custom tls_cert tls_key); mv "$d/tls_cert" "$d/chain.pem"; mv "$d/tls_key" "$d/server.key"
  dot_run ot-dot2 "$DOT2_IP" -e TLS_CERT=/tls/chain.pem -e TLS_KEY=/tls/server.key -v "$d:/tls:ro,Z" || { bad "start with TLS_CERT and TLS_KEY" "see logs above"; return; }
  expect "TLS_CERT and TLS_KEY paths: Spoof over TLS" "$EXTERNAL_IP" "$(dot A listed.test ot-client "$DOT2_IP")"
  podman rm -f -t 0 ot-dot2 >/dev/null 2>&1
  sleep 1   # the certificate with -days 0 expires within the second
  dot_run ot-dot2 "$DOT2_IP" -v "$(dot_secrets expired expired.crt tls_key):/run/secrets:ro,Z" || { bad "start with an expired certificate" "see logs above"; return; }
  expect "expired certificate: warned, with a next step" "1" "$(podman logs ot-dot2 2>&1 | grep -c 'WARN \[DoT\] the certificate .* has expired.*Next:')"
  expect "expired certificate: still listening" "yes" "$(podman exec ot-dot2 sh -c 'nc -z -w 2 127.0.0.1 8530 && echo yes || echo no')"
  podman rm -f -t 0 ot-dot2 >/dev/null 2>&1
}

# ---- Prometheus metrics (observability/02) ----------------------------------------------------------------------------
# ot-metrics runs with METRICS_PORT=9153, the DoT pair and ACCESS_LOG=1 (the three opt-in features together), Allowed
# clients ot-client and the DynDNS name retry.dyn.test (ot-home-a, then ot-home-b). The shared ot-smartdns has no
# METRICS_PORT. Smart DNS mode has no Egress policy, so a stranger reaches nginx and is refused there; the firewall's
# part (drop, Reply routing) is in test/egress.sh. Every check is a real HTTP request, never the configuration.
METRICS_IP=$PFX.65

# metrics_ensure : ot-metrics is running; tests run alphabetically
metrics_ensure() {
  [ -n "$(podman ps -q -f name=ot-metrics\$)" ] && return 0
  podman rm -f -t 0 ot-metrics >/dev/null 2>&1
  retry_at "$HOME_A_IP"
  dot_run ot-metrics "$METRICS_IP" -e METRICS_PORT=9153 -e ACCESS_LOG=1 -e ALLOWED_CLIENTS="$CLIENT_IP, retry.dyn.test" \
    -v "$(dot_secrets good tls_cert tls_key):/run/secrets:ro,Z" || { bad "start with METRICS_PORT" "see logs above"; return 1; }
}
# mget <client> <path> [curl args] : the HTTP status of a request to the metrics port (000: no connection)
mget() {
  local c=$1 path=$2; shift 2
  podman exec "$c" curl -s -o /dev/null -w '%{http_code}' --max-time 5 --path-as-is "$@" "http://$METRICS_IP:9153$path" 2>/dev/null
}
# mbody <client> [path] : the response body
mbody() { podman exec "$1" curl -s --max-time 5 --path-as-is "http://$METRICS_IP:9153${2:-/metrics}" 2>/dev/null; }
# mval <client> <series name> : the value of a series without labels (0 when absent)
mval() { mbody "$1" | awk -v n="$2" '$1 == n { print int($2); found = 1; exit } END { if (!found) print 0 }'; }
# metrics_key : the key nginx sends to dnsdist (read as root inside the container, for the leak checks only)
metrics_key() { podman exec ot-metrics sh -c "sed -n 's/.*X-API-Key \"\\([0-9a-f]*\\)\";.*/\\1/p' /run/sniexit/nginx-metrics.conf"; }

test_metrics_off_by_default() {
  local ports
  ports=$(podman exec ot-smartdns sh -c "netstat -ltn" | awk 'NR > 2 { n = split($4, a, ":"); print a[n] }' | sort -n | paste -sd' ')
  expect "unset: no listener on the metrics, dnsdist web or DoH ports" "0" "$(echo " $ports " | grep -cE ' (9153|8531|8532) ')"
  expect "unset: no metrics port at all (only the known listeners)" "yes" \
    "$(for p in $ports; do case $p in 5300|5301|8080|8081|8443|8444) ;; *) echo "unexpected:$p";; esac; done | grep -q . && echo no || echo yes)"
  expect "unset: nothing answers on 9153 from a client" "000" "$(podman exec ot-client curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://$SMARTDNS_IP:9153/metrics" 2>/dev/null)"
  expect "unset: the nginx include is empty" "0" "$(podman exec ot-smartdns sh -c 'wc -c < /run/sniexit/nginx-metrics.conf')"
  expect "unset: no Metrics line in the log" "0" "$(podman logs ot-smartdns 2>&1 | grep -c '\[Metrics\]')"
}

test_metrics_refuses_bad_ports() {
  local v out rc
  for v in abc 0 99999 09153 "9153 " 443 8530 8531 8443; do
    out=$(timeout 90 podman run --rm --network none -e EXTERNAL_IP="$EXTERNAL_IP" -e ALLOWED_CLIENTS="$CLIENT_IP" -e METRICS_PORT="$v" "$IMG" smartdns 2>&1); rc=$?
    expect "METRICS_PORT='$v': startup stops (exit 1)" "1" "$rc"
    expect "METRICS_PORT='$v': ERROR [Metrics] with a next step" "1" "$(grep -c 'ERROR \[Metrics\] .*Next:' <<<"$out")"
    expect "METRICS_PORT='$v': no service started" "0" "$(grep -c 'Smart DNS started' <<<"$out")"
  done
}

test_metrics_scrape_from_an_allowed_client() {
  metrics_ensure || return
  local code before after hits1 hits2 body
  code=$(mget ot-client /metrics)
  expect "Allowed client: /metrics answers 200" "200" "$code"
  expect "loopback in the container: /metrics answers 200" "200" \
    "$(podman exec ot-metrics curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:9153/metrics)"
  expect "the content type is the Prometheus text format" "yes" \
    "$(podman exec ot-client curl -s -D - -o /dev/null --max-time 5 "http://$METRICS_IP:9153/metrics" | tr -d '\r' | grep -qi '^content-type: text/plain' && echo yes || echo no)"
  before=$(mval ot-client dnsdist_queries)
  for _ in 1 2 3; do podman exec ot-client dig +short +time=2 +tries=1 @"$METRICS_IP" -p 5300 listed.test A >/dev/null; done
  after=$(mval ot-client dnsdist_queries)
  if [ "$after" -ge $((before + 3)) ]; then ok "dnsdist_queries rose with traffic ($before -> $after)"
  else bad "dnsdist_queries rose with traffic" "$before -> $after after 3 queries"; fi
  # Upstream answers are cached: the second query is a hit.
  hits1=$(mval ot-client dnsdist_cache_hits)
  podman exec ot-client dig +short +time=2 +tries=1 @"$METRICS_IP" -p 5300 example.com A >/dev/null
  podman exec ot-client dig +short +time=2 +tries=1 @"$METRICS_IP" -p 5300 example.com A >/dev/null
  hits2=$(mval ot-client dnsdist_cache_hits)
  if [ "$hits2" -gt "$hits1" ]; then ok "dnsdist_cache_hits rose after a repeated Upstream query ($hits1 -> $hits2)"
  else bad "dnsdist_cache_hits rose after a repeated Upstream query" "$hits1 -> $hits2"; fi
  body=$(mbody ot-client)
  for s in dnsdist_cache_misses dnsdist_latency_avg1000 dnsdist_latency_count dnsdist_dyn_blocked dnsdist_dyn_block_nmg_size; do
    expect "the pinned dnsdist exports $s" "1" "$(grep -c "^$s " <<<"$body")"
  done
  expect "latency histogram buckets are exported" "yes" "$(grep -q '^dnsdist_latency_bucket{le=' <<<"$body" && echo yes || echo no)"
  expect "no client address in the metrics" "0" "$(grep -c "$CLIENT_IP" <<<"$body")"
  expect "no queried name in the metrics" "0" "$(grep -c -e 'listed\.test' -e 'example\.com' <<<"$body")"
  expect "scrapes are not written to the access log" "0" "$(access_records ot-metrics | grep -c 9153)"
}

test_metrics_deny_and_dyndns_removal() {
  metrics_ensure || return
  local body
  expect "a stranger is refused (403)" "403" "$(mget ot-stranger /metrics)"
  body=$(mbody ot-stranger)
  expect "a stranger gets no metrics" "0" "$(grep -c '^dnsdist_' <<<"$body")"
  expect "DynDNS client A (current address): allowed" "200" "$(mget ot-home-a /metrics)"
  expect "DynDNS client B (not yet): refused" "403" "$(mget ot-home-b /metrics)"
  retry_at "$HOME_B_IP"
  podman exec ot-client dig +short +time=2 +tries=1 @"$METRICS_IP" -p 5300 reload.acl.sniexit.local A >/dev/null
  local n=0 a b
  while [ "$n" -lt 20 ]; do
    a=$(mget ot-home-a /metrics); b=$(mget ot-home-b /metrics)
    [ "$a $b" = "403 200" ] && break
    sleep 1; n=$((n + 1))
  done
  expect "after the DynDNS change: the old address lost access, the new one has it" "403 200" "$a $b"
  expect "after the change: the static client is unaffected" "200" "$(mget ot-client /metrics)"
  expect "after the change: a stranger is still refused" "403" "$(mget ot-stranger /metrics)"
  retry_at "$HOME_A_IP"
  podman exec ot-client dig +short +time=2 +tries=1 @"$METRICS_IP" -p 5300 reload.acl.sniexit.local A >/dev/null
  n=0
  while [ "$n" -lt 20 ]; do
    a=$(mget ot-home-a /metrics); b=$(mget ot-home-b /metrics)
    [ "$a $b" = "200 403" ] && break
    sleep 1; n=$((n + 1))
  done
  expect "changed back: access follows again" "200 403" "$a $b"
}

test_metrics_expose_no_administration() {
  metrics_ensure || return
  local p key out
  for p in / /index.html /dashboard /api/v1/servers/localhost /api/v1/servers/localhost/config \
           /api/v1/servers/localhost/statistics /api/v1/servers/localhost/jsonstat '/jsonstat?command=stats' \
           '/jsonstat?command=dynblocklist' /api/v1/servers/localhost/cache /metrics/ /metrics.json /metricsx \
           /metrics/../api/v1/servers/localhost/config //api/v1/servers/localhost/config; do
    expect "Allowed client, GET $p: refused (404)" "404" "$(mget ot-client "$p")"
  done
  expect "Allowed client, GET /%2e%2e/api/...: refused (nginx rejects the path, 4xx)" "yes" \
    "$(mget ot-client /%2e%2e/api/v1/servers/localhost/config | grep -q '^4' && echo yes || echo no)"
  for p in POST PUT DELETE PATCH; do
    expect "Allowed client, $p /metrics: refused (403)" "403" "$(mget ot-client /metrics -X "$p")"
  done
  expect "a stranger cannot try the API either (refused, nothing served)" "yes" \
    "$(mget ot-stranger /api/v1/servers/localhost/config | grep -qE '^(403|404)$' && echo yes || echo no)"
  expect "a forged API key header opens nothing" "404" "$(mget ot-client /api/v1/servers/localhost/config -H 'X-API-Key: guess' -H 'Authorization: Basic Og==')"
  expect "the body of a refused request carries no configuration" "0" \
    "$(mbody ot-client /api/v1/servers/localhost/config | grep -c -i -e '"servers"' -e 'acl' -e 'apiKey' -e 'newServer')"
  expect "dnsdist's web server is not reachable from the network" "000" "$(podman exec ot-client curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://$METRICS_IP:8532/metrics" 2>/dev/null)"
  expect "no DNS over HTTPS port is open (8531 is reserved)" "000" "$(podman exec ot-client curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "https://$METRICS_IP:8531/dns-query" 2>/dev/null)"
  # Inside the container, dnsdist itself demands the key for everything, the statistics included.
  for p in /metrics / /api/v1/servers/localhost /api/v1/servers/localhost/config '/jsonstat?command=stats'; do
    out=$(podman exec ot-metrics curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:8532$p")
    expect "dnsdist without the key, GET $p: unauthorized" "401" "$out"
  done
  key=$(metrics_key)
  expect "the key is 48 hex characters" "yes" "$([[ $key =~ ^[0-9a-f]{48}$ ]] && echo yes || echo no)"
  expect "the key is not in the container log" "0" "$(podman logs ot-metrics 2>&1 | grep -c -- "$key")"
  expect "the key is on no command line" "0" "$(podman exec ot-metrics sh -c 'cat /proc/[0-9]*/cmdline | tr "\0" "\n"' | grep -c -- "$key")"
  expect "the nginx include is root-only (mode 600)" "600 root" "$(podman exec ot-metrics stat -c '%a %U' /run/sniexit/nginx-metrics.conf)"
  expect "no scrape response carries the key" "0" "$(mbody ot-client | grep -c -- "$key")"
  expect "a wrong key is unauthorized at dnsdist" "401" \
    "$(podman exec ot-metrics curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H 'X-API-Key: 0000' http://127.0.0.1:8532/metrics)"
  expect "the right key works at dnsdist (so the 401s above are the key, not a broken server)" "200" \
    "$(podman exec ot-metrics curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "X-API-Key: $key" http://127.0.0.1:8532/metrics)"
}

test_metrics_beside_dot_plain_dns_and_proxy() {
  metrics_ensure || return
  expect "DNS over TLS still answers" "$EXTERNAL_IP" "$(dot A listed.test ot-client "$METRICS_IP")"
  expect "plain DNS still answers" "$EXTERNAL_IP" "$(plain A listed.test ot-client "$METRICS_IP")"
  expect "the SNI proxy still forwards" "origin-ok https" "$(sni_via "$METRICS_IP" ot-client tls.test)"
  sleep 1
  expect "the access log still records the session (one record for the one SNI session)" "1" "$(access_records ot-metrics | grep -c '"sni":"tls.test"')"
  expect "the metrics port does not appear in a log record" "0" "$(access_records ot-metrics | grep -c '9153')"
}

# dot_serial <server ip> : the serial of the certificate a NEW TLS connection is given
dot_serial() {
  podman exec ot-client sh -c "echo | openssl s_client -connect $1:8530 -servername dns.test 2>/dev/null | openssl x509 -noout -serial" 2>/dev/null | cut -d= -f2
}
# dot_wait_serial <server ip> <serial> : up to 25 s for new connections to see that serial; prints the last one seen
dot_wait_serial() {
  local i s=""
  for i in $(seq 1 25); do s=$(dot_serial "$1"); [ "$s" = "$2" ] && break; sleep 1; done
  echo "$s"
}

# Renewal (encrypted-dns/02): the pair is mounted as a directory, so the host can replace it atomically. One container
# lives through every step: a restart would hide a failure to adopt.
test_dot_renewal_adopts_a_replaced_pair() {
  podman rm -f -t 0 ot-dot2 >/dev/null 2>&1
  local d; d=$(dot_secrets renew tls_cert tls_key)
  dot_run ot-dot2 "$DOT2_IP" -v "$d:/run/secrets:Z" || { bad "start for renewal" "see logs above"; return; }
  local s0 started
  s0=$(dot_serial "$DOT2_IP"); started=$(podman inspect -f '{{.State.StartedAt}}' ot-dot2)
  adopted() { podman logs ot-dot2 2>&1 | grep -c 'INFO \[DoT\] adopted the renewed'; }
  warned() { podman logs ot-dot2 2>&1 | grep -c 'WARN \[DoT\] the replaced DNS over TLS certificate and key were not adopted'; }
  expect "the reload trigger refuses a client (even an Allowed one)" "REFUSED" "$(podman exec ot-client dig +time=3 +tries=1 @"$DOT2_IP" -p 5300 reload.tls.sniexit.local A | sed -n 's/.*status: \([A-Z]*\).*/\1/p')"
  expect "staged key: root:dnsdist, mode 640, directory 750" "root:dnsdist 640 750" \
    "$(podman exec ot-dot2 sh -c 'echo $(stat -c "%U:%G %a" /run/sniexit-tls/current/key.pem) $(stat -L -c %a /run/sniexit-tls/current)')"
  expect "dnsdist can read the staged key but not write it or the directory" "read no no" \
    "$(podman exec ot-dot2 sh -c 'su -s /bin/sh dnsdist -c "head -c1 /run/sniexit-tls/current/key.pem >/dev/null && echo read || echo noread"; su -s /bin/sh dnsdist -c "echo x >> /run/sniexit-tls/current/key.pem" 2>/dev/null && echo yes || echo no; su -s /bin/sh dnsdist -c "touch /run/sniexit-tls/current/x" 2>/dev/null && echo yes || echo no' | tr '\n' ' ' | sed 's/ $//')"
  expect "the original certificate is served" "yes" "$([ -n "$s0" ] && [ "$s0" != 2002 ] && echo yes)"
  sleep 12
  expect "unchanged files: nothing adopted, nothing reloaded" "0 0" "$(adopted) $(podman logs ot-dot2 2>&1 | grep -c 'certificate reloaded')"
  # atomic replacement of both files (rename), while plain DNS keeps being asked
  cp "$TLS_D/renewed_cert" "$d/cert.new"; cp "$TLS_D/renewed_key" "$d/key.new"; chmod 600 "$d/key.new"
  mv "$d/cert.new" "$d/tls_cert"; mv "$d/key.new" "$d/tls_key"
  local plain_fail=0 i
  for i in 1 2 3 4 5 6; do [ -n "$(plain A listed.test ot-client "$DOT2_IP")" ] || plain_fail=1; sleep 1; done
  expect "atomic replacement: a new TLS connection gets serial 2002, no restart" "2002" "$(dot_wait_serial "$DOT2_IP" 2002)"
  expect "plain DNS answered throughout" "0" "$plain_fail"
  expect "the container was not restarted" "$started 0" "$(podman inspect -f '{{.State.StartedAt}}' ot-dot2) $(podman inspect -f '{{.RestartCount}}' ot-dot2)"
  expect "the renewed pair verifies and answers" "$EXTERNAL_IP" "$(dot A listed.test ot-client "$DOT2_IP")"
  expect "adoption logged once, the container's dnsdist loaded it" "1" "$(adopted)"
  expect "unchanged afterwards: no repeated adoption" "1" "$(sleep 10; adopted)"
  # a mismatched intermediate pair: the certificate of the original with the key of the renewal
  cp "$TLS_D/tls_cert" "$d/cert.new"; mv "$d/cert.new" "$d/tls_cert"
  sleep 8
  expect "mismatched pair: the renewed pair keeps serving" "2002" "$(dot_serial "$DOT2_IP")"
  expect "mismatched pair: one warning, not repeated" "1" "$(sleep 6; warned)"
  expect "mismatched pair: TLS queries still answered" "$EXTERNAL_IP" "$(dot A listed.test ot-client "$DOT2_IP")"
  # an unreadable (missing) certificate
  rm -f "$d/tls_cert"; sleep 6
  expect "missing certificate: still serial 2002, second warning" "2002 2" "$(dot_serial "$DOT2_IP") $(warned)"
  expect "no key data in the log" "0" "$(podman logs ot-dot2 2>&1 | grep -c -e 'PRIVATE KEY' -e "$(sed -n 2p "$TLS_D/tls_key")" -e "$(sed -n 2p "$TLS_D/renewed_key")")"
  # corrected: the original pair again, which differs from the active one
  cp "$TLS_D/tls_cert" "$d/cert.new"; cp "$TLS_D/tls_key" "$d/key.new"; chmod 600 "$d/key.new"
  mv "$d/cert.new" "$d/tls_cert"; mv "$d/key.new" "$d/tls_key"
  expect "corrected pair: the serial changes again, still no restart" "$s0 $started" "$(dot_wait_serial "$DOT2_IP" "$s0") $(podman inspect -f '{{.State.StartedAt}}' ot-dot2)"
  expect "two adoptions in total" "2" "$(adopted)"
  expect "the plain-DNS ACL still refuses a stranger over TLS" "" "$(dot_rcode A listed.test ot-stranger "$DOT2_IP")"
  podman rm -f -t 0 ot-dot2 >/dev/null 2>&1
}

# Mount semantics, as documented in the README: a file mounted on its own follows the host's file only while the host
# rewrites it in place; an atomic replacement (rename) gives the host path a new inode that the container never sees.
test_dot_renewal_single_file_mounts() {
  podman rm -f -t 0 ot-dot2 >/dev/null 2>&1
  local d; d=$(dot_secrets single tls_cert tls_key)
  dot_run ot-dot2 "$DOT2_IP" -v "$d/tls_cert:/run/secrets/tls_cert:Z" -v "$d/tls_key:/run/secrets/tls_key:Z" || { bad "start with single-file mounts" "see logs above"; return; }
  cat "$TLS_D/renewed_cert" > "$d/tls_cert"; cat "$TLS_D/renewed_key" > "$d/tls_key"   # in place: the same inode
  expect "single-file mounts, rewritten in place: adopted" "2002" "$(dot_wait_serial "$DOT2_IP" 2002)"
  cp "$TLS_D/tls_cert" "$d/cert.new"; cp "$TLS_D/tls_key" "$d/key.new"; chmod 600 "$d/key.new"
  mv "$d/cert.new" "$d/tls_cert"; mv "$d/key.new" "$d/tls_key"; sleep 10   # by rename: a new inode on the host only
  expect "single-file mounts, replaced by rename: not seen, still serial 2002" "2002" "$(dot_serial "$DOT2_IP")"
  podman rm -f -t 0 ot-dot2 >/dev/null 2>&1
}

# ---- DNS over HTTPS (encrypted-dns/03) -------------------------------------------------------------------------------
# Opt-in with DOH=1 beside the DoT pair, on its own port 8531 at /dns-query. The client is dig's own DoH (+https, and
# +https-get for the GET form) and curl for status codes, all verifying the disposable CA and the name dns.test.

# doh <type> <name> [client] [server ip] [tls hostname] [path] : the short answer over DNS over HTTPS (POST)
doh() {
  podman exec "${3:-ot-client}" dig +https="${6:-/dns-query}" +tls-ca=/tmp/dot-ca.crt +tls-hostname="${5:-dns.test}" +time=3 +tries=1 +short \
    @"${4:-$DOH_IP}" -p 8531 "$2" "$1" 2>&1
}
# doh_rcode <type> <name> [client] [server ip] [tls hostname] [path] : the response code; empty if there is no answer
doh_rcode() {
  podman exec "${3:-ot-client}" dig +https="${6:-/dns-query}" +tls-ca=/tmp/dot-ca.crt +tls-hostname="${5:-dns.test}" +time=3 +tries=1 \
    @"${4:-$DOH_IP}" -p 8531 "$2" "$1" 2>&1 | sed -n 's/.*status: \([A-Z]*\).*/\1/p'
}
# doh_serial <server ip> : the serial of the certificate a NEW connection to 8531 is given
doh_serial() {
  podman exec ot-client sh -c "echo | openssl s_client -connect $1:8531 -servername dns.test -alpn h2 2>/dev/null | openssl x509 -noout -serial" 2>/dev/null | cut -d= -f2
}
doh_wait_serial() {
  local i s=""
  for i in $(seq 1 25); do s=$(doh_serial "$1"); [ "$s" = "$2" ] && break; sleep 1; done
  echo "$s"
}
# doh_status <path> [client] [server ip] : the HTTP status of a bare GET (HTTP/2, certificate verified) from that client
doh_status() {
  podman exec "${2:-ot-client}" curl -s --http2 --cacert /tmp/dot-ca.crt --resolve dns.test:8531:"${3:-$DOH_IP}" -o /dev/null -w '%{http_code}' --max-time 5 "https://dns.test:8531$1" 2>/dev/null
}
doh_ensure() {
  [ -n "$(podman ps -q -f name=ot-doh\$)" ] && return 0
  podman rm -f -t 0 ot-doh >/dev/null 2>&1
  dot_run ot-doh "$DOH_IP" -e DOH=1 -v "$(dot_secrets doh tls_cert tls_key):/run/secrets:Z" || { bad "start with DOH=1" "see logs above"; return 1; }
}

test_doh_off_unless_opted_in() {
  dot_ensure || return
  expect "a pair without DOH=1: nothing listens on 8531" "no" "$(podman exec ot-dot sh -c 'nc -z -w 2 127.0.0.1 8531 && echo yes || echo no')"
  expect "a pair without DOH=1: DoT still listens" "yes" "$(podman exec ot-dot sh -c 'nc -z -w 2 127.0.0.1 8530 && echo yes || echo no')"
  expect "a pair without DOH=1: no DoH line in the log" "0" "$(podman logs ot-dot 2>&1 | grep -c '\[DoH\]')"
  expect "a pair without DOH=1: no DoH answer" "" "$(doh_rcode A listed.test ot-client "$DOT_IP")"
  expect "no pair and no DOH: nothing listens on 8531" "no" "$(podman exec ot-smartdns sh -c 'nc -z -w 2 127.0.0.1 8531 && echo yes || echo no')"
  local d; d=$(dot_secrets doh-zero tls_cert tls_key)
  podman rm -f -t 0 ot-doh >/dev/null 2>&1
  dot_run ot-doh "$DOH_IP" -e DOH=0 -v "$d:/run/secrets:ro,Z" || { bad "start with DOH=0" "see logs above"; return; }
  expect "DOH=0: off, silent" "no 0" "$(podman exec ot-doh sh -c 'nc -z -w 2 127.0.0.1 8531 && echo yes || echo no') $(podman logs ot-doh 2>&1 | grep -c '\[DoH\]')"
  podman rm -f -t 0 ot-doh >/dev/null 2>&1
  dot_run ot-doh "$DOH_IP" -e DOH=true -v "$d:/run/secrets:ro,Z" || { bad "start with DOH=true" "see logs above"; return; }
  expect "DOH=true (not 1): warned, DoH stays off" "no 1" "$(podman exec ot-doh sh -c 'nc -z -w 2 127.0.0.1 8531 && echo yes || echo no') $(podman logs ot-doh 2>&1 | grep -c 'WARN \[DoH\] DOH is set to something other than 1.*Next:')"
  podman rm -f -t 0 ot-doh >/dev/null 2>&1
}

test_doh_without_a_pair_stops_startup() {
  local out rc
  out=$(timeout 90 podman run --rm --network none -e EXTERNAL_IP="$EXTERNAL_IP" -e ALLOWED_CLIENTS="$CLIENT_IP" -e DOH=1 "$IMG" smartdns 2>&1); rc=$?
  expect "DOH=1 without a pair: startup stops (exit 1)" "1" "$rc"
  expect "DOH=1 without a pair: ERROR [DoH] with a next step" "1" "$(grep -c 'ERROR \[DoH\] .*Next:.*tls_cert and tls_key' <<<"$out")"
  expect "DOH=1 without a pair: no service started" "0" "$(grep -c 'Smart DNS started' <<<"$out")"
  out=$(timeout 90 podman run --rm --network none -e EXTERNAL_IP="$EXTERNAL_IP" -e ALLOWED_CLIENTS="$CLIENT_IP" -e DOH=1 -v "$(dot_secrets doh-bad tls_cert other.key):/run/secrets:ro,Z" "$IMG" smartdns 2>&1); rc=$?
  expect "DOH=1 with a mismatched pair: the DoT check still stops startup" "1 1" "$rc $(grep -c 'ERROR \[DoT\] .*does not belong to the certificate' <<<"$out")"
  expect "DOH=1 with a mismatched pair: no key data in the output" "0" "$(grep -c -e 'PRIVATE KEY' -e "$(sed -n 2p "$TLS_D/other.key")" <<<"$out")"
}

test_doh_serves_listed_and_unlisted_names() {
  doh_ensure || return
  expect "enabled line logged, beside the DoT line" "1 1" "$(podman logs ot-doh 2>&1 | grep -c 'INFO \[DoH\] DNS over HTTPS enabled on container port 8531 at /dns-query') $(podman logs ot-doh 2>&1 | grep -c 'INFO \[DoT\] DNS over TLS enabled')"
  expect "listening on 8531" "yes" "$(podman exec ot-doh sh -c 'nc -z -w 2 127.0.0.1 8531 && echo yes || echo no')"
  expect "listed name: Spoof over DoH (POST)" "$EXTERNAL_IP" "$(doh A listed.test)"
  expect "listed name: Spoof over DoH (GET)" "$EXTERNAL_IP" \
    "$(podman exec ot-client dig +https-get=/dns-query +tls-ca=/tmp/dot-ca.crt +tls-hostname=dns.test +time=3 +tries=1 +short @"$DOH_IP" -p 8531 listed.test A 2>&1)"
  expect "name under a listed name: Spoof" "$EXTERNAL_IP" "$(doh A sub.listed.test)"
  expect "unlisted name: the Upstream's answer" "192.0.2.1" "$(doh A example.com)"
  expect "unlisted name: same answer as plain DNS" "$(plain A example.com ot-client "$DOH_IP")" "$(doh A example.com)"
  expect "an unlisted name that does not exist: NXDOMAIN from the Upstream" "NXDOMAIN" "$(doh_rcode A nothere.test)"
  local t
  for t in AAAA HTTPS MX; do
    expect "listed name, $t over DoH: NOERROR, no answer" "NOERROR " "$(doh_rcode "$t" listed.test) $(doh "$t" listed.test)"
  done
  expect "the Probe name over DoH" "$EXTERNAL_IP" "$(doh A probe.sniexit.local)"
  expect "no key data in the log" "0" "$(podman logs ot-doh 2>&1 | grep -c -e 'PRIVATE KEY' -e "$(sed -n 2p "$TLS_D/tls_key")")"
}

test_doh_path_and_certificate() {
  doh_ensure || return
  expect "a wrong path over HTTP/2: not found" "404" "$(doh_status /other)"
  expect "the root path: not found" "404" "$(doh_status /)"
  expect "a wrong path with the DoH client: no answer" "" "$(doh_rcode A listed.test ot-client "$DOH_IP" dns.test /wrong)"
  expect "/dns-query without a query: refused with a client error, not a success" "yes" \
    "$(c=$(doh_status /dns-query); case $c in 4??) echo yes ;; *) echo "$c" ;; esac)"
  expect "matching host name: answered" "NOERROR" "$(doh_rcode A listed.test)"
  expect "another host name: verification fails, no answer" "" "$(doh_rcode A listed.test ot-client "$DOH_IP" wrong.test)"
  expect "a client without the test CA: verification fails, no answer" "" \
    "$(podman exec ot-client dig +https +tls-ca=/etc/ssl/certs/ca-certificates.crt +tls-hostname=dns.test +time=3 +tries=1 @"$DOH_IP" -p 8531 listed.test A 2>&1 | sed -n 's/.*status: \([A-Z]*\).*/\1/p')"
  expect "the served certificate is the DoT pair" "CN=dns.test $(dot_serial "$DOH_IP")" \
    "$(podman exec ot-client sh -c "echo | openssl s_client -connect $DOH_IP:8531 -servername dns.test 2>/dev/null | openssl x509 -noout -subject" | sed 's/^subject=.*CN *= */CN=/') $(doh_serial "$DOH_IP")"
  expect "TLS 1.1 is refused" "no" \
    "$(podman exec ot-client sh -c "echo | openssl s_client -connect $DOH_IP:8531 -tls1_1 2>&1 | grep -q 'BEGIN CERTIFICATE' && echo yes || echo no")"
}

test_doh_access_and_other_services() {
  doh_ensure || return
  expect "Allowed client: answered over DoH" "$EXTERNAL_IP" "$(doh A listed.test ot-client)"
  expect "stranger: no answer over DoH" "" "$(doh_rcode A listed.test ot-stranger)"
  expect "stranger: no HTTP response on 8531 either" "000" "$(doh_status /dns-query ot-stranger)"
  expect "plain DNS (UDP) beside DoH" "$EXTERNAL_IP" "$(plain A listed.test ot-client "$DOH_IP")"
  expect "DoT beside DoH" "$EXTERNAL_IP" "$(dot A listed.test ot-client "$DOH_IP")"
  expect "the SNI proxy on its own port is unchanged beside DoH" "ok" "$(podman exec ot-client curl -sk --max-time 5 --resolve "tls.test:8443:$DOH_IP" https://tls.test:8443/ 2>/dev/null | head -c2 | grep -q . && echo ok || echo none)"
  expect "the proxy port does not answer DoH (no SNI multiplexing)" "no" \
    "$(podman exec ot-client dig +https +tls-ca=/tmp/dot-ca.crt +tls-hostname=dns.test +time=3 +tries=1 +short @"$DOH_IP" -p 8443 listed.test A 2>&1 | grep -qx "$EXTERNAL_IP" && echo yes || echo no)"
  expect "nothing listens on 8532 (reserved for metrics)" "no" "$(podman exec ot-doh sh -c 'nc -z -w 2 127.0.0.1 8532 && echo yes || echo no')"
}

# Certificate rotation: one container, the pair replaced atomically; DoH and DoT follow the same staged pair.
test_doh_renewal_adopts_a_replaced_pair() {
  podman rm -f -t 0 ot-doh >/dev/null 2>&1
  local d; d=$(dot_secrets doh-renew tls_cert tls_key)
  dot_run ot-doh "$DOH_IP" -e DOH=1 -v "$d:/run/secrets:Z" || { bad "start for DoH renewal" "see logs above"; return; }
  local s0 started
  s0=$(doh_serial "$DOH_IP"); started=$(podman inspect -f '{{.State.StartedAt}}' ot-doh)
  expect "before: DoH and DoT serve the original certificate" "yes" "$([ -n "$s0" ] && [ "$s0" != 2002 ] && [ "$s0" = "$(dot_serial "$DOH_IP")" ] && echo yes)"
  cp "$TLS_D/renewed_cert" "$d/cert.new"; cp "$TLS_D/renewed_key" "$d/key.new"; chmod 600 "$d/key.new"
  mv "$d/cert.new" "$d/tls_cert"; mv "$d/key.new" "$d/tls_key"
  expect "atomic replacement: a new DoH connection gets serial 2002, no restart" "2002" "$(doh_wait_serial "$DOH_IP" 2002)"
  expect "DoT carries the same renewed certificate" "2002" "$(dot_serial "$DOH_IP")"
  expect "the container was not restarted" "$started 0" "$(podman inspect -f '{{.State.StartedAt}}' ot-doh) $(podman inspect -f '{{.RestartCount}}' ot-doh)"
  expect "the renewed pair verifies and answers over DoH" "$EXTERNAL_IP" "$(doh A listed.test)"
  expect "adoption logged once" "1" "$(podman logs ot-doh 2>&1 | grep -c 'INFO \[DoT\] adopted the renewed')"
  # a mismatched pair is never adopted: DoH keeps the renewed one
  cp "$TLS_D/tls_cert" "$d/cert.new"; mv "$d/cert.new" "$d/tls_cert"; sleep 8
  expect "mismatched pair: DoH keeps serving serial 2002 and answering" "2002 $EXTERNAL_IP" "$(doh_serial "$DOH_IP") $(doh A listed.test)"
  cp "$TLS_D/tls_cert" "$d/cert.new"; cp "$TLS_D/tls_key" "$d/key.new"; chmod 600 "$d/key.new"
  mv "$d/cert.new" "$d/tls_cert"; mv "$d/key.new" "$d/tls_key"
  expect "corrected pair: DoH serves the original again, still no restart" "$s0 $started" "$(doh_wait_serial "$DOH_IP" "$s0") $(podman inspect -f '{{.State.StartedAt}}' ot-doh)"
  podman rm -f -t 0 ot-doh >/dev/null 2>&1
}

# ---- runner -------------------------------------------------------------------------------------------------------
setup
for t in $(declare -F | awk '{print $3}' | grep '^test_' | grep -- "$FILTER"); do
  echo "$t"; "$t"
done
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
