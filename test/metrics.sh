#!/bin/bash
# Opt-in metrics (observability/02) without Podman: supervisor.sh runs in `smartdns` mode against stand-ins on PATH
# (its /run/sniexit rewritten into a temp dir), egress.sh runs against a fake `nft`. Covers what needs no dnsdist or
# nginx: METRICS_PORT validation and conflicts, what is generated (and what is not) when it is unset, the key's
# handling, the generated nginx server (one path, Allowed clients only) and the Egress policy's service ports. Actual
# scrapes, denial and DynDNS removal are in test/dns.sh (test_metrics_*) and test/egress.sh.
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/run"
pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
has()   { if grep -qE -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "no match for '$2' in: $3"; fi; }
hasnt() { if grep -qE -- "$2" <<<"$3"; then bad "$1" "unexpected '$2' in: $3"; else ok "$1"; fi; }

sed -e "s#/usr/local/lib/sniexit/tls-lib.sh#$PWD/smartdns/tls-lib.sh#" -e "s#/run/sniexit#$T/run#g" supervisor.sh > "$T/supervisor.sh"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/chown"
printf '#!/bin/sh\n[ "$1" = loop ] && exec sleep 5\nexit 0\n' > "$T/bin/allowed-clients.sh"
# dnsdist stand-in: what it was given in its environment (never the key itself)
cat > "$T/bin/dnsdist" <<X
#!/bin/sh
touch "$T/run/domains.nginx"
{ echo "port=\${METRICS_PORT:-}"; echo "key_len=\${#METRICS_KEY}"; } > "$T/dnsdist.env"
printf '%s' "\$METRICS_KEY" > "$T/dnsdist.key"
exec sleep 5
X
printf '#!/bin/sh\nexec sleep 5\n' > "$T/bin/nginx"
printf '#!/bin/sh\ntouch "%s/run/domainlist-watch.ready"; exec sleep 5\n' "$T" > "$T/bin/domainlist-watch.sh"
chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH" EXTERNAL_IP=203.0.113.7 ALLOWED_CLIENTS=192.0.2.1
unset METRICS_PORT ACCESS_LOG TLS_CERT TLS_KEY

# start [ENV=VALUE ...]: supervisor.sh in smartdns mode, stopped after a moment; sets $out and $rc
start() {
  rm -rf "${T:?}/run"/* "$T"/dnsdist.*
  out=$(env "$@" timeout 3 bash "$T/supervisor.sh" smartdns 2>&1); rc=$?
}
conf() { cat "$T/run/nginx-metrics.conf" 2>/dev/null; }

echo "unset or empty: nothing exists"
for v in unset empty; do
  if [ "$v" = unset ]; then start; else start METRICS_PORT=; fi
  has "$v: the supervisor starts Smart DNS" 'Smart DNS started' "$out"
  expect "$v: the nginx include is empty" "" "$(conf)"
  expect "$v: dnsdist gets no metrics port" "port=" "$(sed -n 1p "$T/dnsdist.env")"
  expect "$v: dnsdist gets no key" "key_len=0" "$(sed -n 2p "$T/dnsdist.env")"
  hasnt "$v: no Metrics line" 'Metrics' "$out"
done

echo "invalid or conflicting ports stop startup before anything runs"
refused() { # <label> <value> <phrase>
  start METRICS_PORT="$2"
  expect "$1: startup stops (exit 1)" "1" "$rc"
  has "$1: ERROR [Metrics] names the problem and a next step" "ERROR \[Metrics\] .*$3.*Next:" "$out"
  hasnt "$1: nothing started" 'Smart DNS started' "$out"
  expect "$1: no nginx include was written" "no" "$([ -e "$T/run/nginx-metrics.conf" ] && echo yes || echo no)"
}
refused "text" abc "must be a TCP port number"
refused "negative" -1 "must be a TCP port number"
refused "zero" 0 "must be a TCP port number"
refused "leading zero" 09153 "must be a TCP port number"
refused "with a space" "9153 " "must be a TCP port number"
refused "two ports" "9153,9154" "must be a TCP port number"
refused "privileged" 443 "must be a TCP port number"
refused "above 65535" 65536 "must be a TCP port number"
refused "huge" 99999999999999999999 "must be a TCP port number"
for p in "5300:plain DNS" "5301:resolver" "8080:HTTP proxy" "8081:generation checks" "8443:SNI proxy" "8444:refusal server" \
         "8530:DNS over TLS" "8531:DNS over HTTPS" "8532:internal"; do
  refused "port ${p%%:*} conflicts" "${p%%:*}" "METRICS_PORT=${p%%:*} is already used by .*${p#*:}"
done
start METRICS_PORT=8531
has "8531 is reserved for the DoH listener" 'DNS over HTTPS \(reserved\)' "$out"

echo "a valid port"
start METRICS_PORT=9153
has "the supervisor starts Smart DNS" 'Smart DNS started' "$out"
cfg=$(conf)
has "nginx listens on the port" '^    listen 9153;$' "$cfg"
has "access is the Allowed clients' (the file allowed-clients.sh keeps current)" 'include .*allowed-clients\.nginx;' "$cfg"
expect "exactly one location is proxied" "1" "$(grep -c 'proxy_pass http' <<<"$cfg")"
has "only the exact path /metrics is proxied" 'location = /metrics \{' "$cfg"
has "only GET" 'limit_except GET \{ deny all; \}' "$cfg"
has "dnsdist's web server is reached on loopback only" 'proxy_pass http://127\.0\.0\.1:8532/metrics;' "$cfg"
has "everything else is a 404" 'location / \{ return 404; \}' "$cfg"
hasnt "the request body is never forwarded" 'proxy_pass_request_body on' "$cfg"
key=$(cat "$T/dnsdist.key")
expect "dnsdist got a 48-character hex key" "yes" "$([[ $key =~ ^[0-9a-f]{48}$ ]] && echo yes || echo no)"
has "nginx sends that key to dnsdist" "proxy_set_header X-API-Key \"$key\";" "$cfg"
expect "dnsdist sees the port" "port=9153" "$(sed -n 1p "$T/dnsdist.env")"
hasnt "the key is not in the supervisor's output" "$key" "$out"
expect "the nginx include is private (mode 600)" "600" "$(stat -c %a "$T/run/nginx-metrics.conf")"
start METRICS_PORT=9153
expect "a new key at every start" "no" "$([ "$(cat "$T/dnsdist.key")" = "$key" ] && echo yes || echo no)"
start METRICS_PORT=9153 ACCESS_LOG=1
has "metrics and the access log together" 'Smart DNS started' "$out"
has "the access log is on" 'access_log /dev/stdout sniexit_access;' "$(cat "$T/run/nginx-access.conf")"
has "metrics still configured" 'listen 9153;' "$(conf)"
start METRICS_PORT=9153 TLS_CERT=/nonexistent
has "an invalid DoT pair still stops startup first" 'ERROR \[DoT\]' "$out"

echo "the static nginx and dnsdist configuration"
has "nginx includes the metrics server in http {}" 'include /run/sniexit/nginx-metrics\.conf;' "$(cat smartdns/nginx.conf)"
D=$(cat smartdns/dnsdist.conf)
has "dnsdist's web server is on loopback only" 'webserver\("127\.0\.0\.1:8532"\)' "$D"
has "its client list is a string (a table is silently ignored)" 'acl = "127\.0\.0\.1/32"' "$D"
has "every class of access needs the key" 'apiRequiresAuthentication = true, dashboardRequiresAuthentication = true' "$D"
has "statistics need the key too" 'statsRequireAuthentication = true' "$D"
hasnt "no unauthenticated API or dashboard" 'RequiresAuthentication = false|RequireAuthentication = false' "$D"
hasnt "no webserver on a wildcard address" 'webserver\("0\.0\.0\.0' "$D"
hasnt "nothing else enables a web server or control socket" 'controlSocket|setKey|setConsoleACL' "$D"
expect "the web server is configured once" "1" "$(grep -c '^  webserver(' smartdns/dnsdist.conf)"
expect "no webserver call outside the METRICS_PORT block" "0" "$(sed '/^if METRICS_PORT/,/^end/d' smartdns/dnsdist.conf | grep -c 'webserver(')"

echo "the Egress policy"
mkdir -p "$T/eg"
printf '#!/bin/sh\ncat >> "%s/eg/nft.in"\n' "$T" > "$T/bin/nft"
printf '#!/bin/sh\ncase "$*" in "-4 route show default") echo "default via 10.0.0.1 dev eth0";; esac\nexit 0\n' > "$T/bin/ip"
chmod +x "$T/bin/nft" "$T/bin/ip"
sed -e "s#^STATE=.*#STATE=$T/eg#" egress/egress.sh > "$T/egress.sh"
ports() { # [METRICS_PORT=...]: the service ports of a `setup` ruleset
  rm -f "$T/eg/nft.in"
  env "$@" bash "$T/egress.sh" setup >"$T/eg/out" 2>&1; erc=$?
  grep -m1 -o 'th dport { [0-9, ]* } ip saddr @clients accept' "$T/eg/nft.in" 2>/dev/null | sed 's/th dport { \(.*\) } ip.*/\1/'
}
expect "unset: the usual service ports" "80, 5300, 8080, 8443, 8530, 8531" "$(ports X=1)"
expect "empty: the usual service ports" "80, 5300, 8080, 8443, 8530, 8531" "$(ports METRICS_PORT=)"
expect "set: the port is a service port, for Allowed clients only" "80, 5300, 8080, 8443, 8530, 8531, 9153" "$(ports METRICS_PORT=9153)"
expect "set: Reply routing marks it too" "yes" \
  "$(grep -q 'th dport { 80, 5300, 8080, 8443, 8530, 8531, 9153 } ct state new ct mark set' "$T/eg/nft.in" && echo yes || echo no)"
for bad in abc 9153,22 "9153 }" 0 80 99999999 "-1"; do
  ports METRICS_PORT="$bad" >/dev/null
  expect "egress.sh refuses METRICS_PORT='$bad'" "1" "$erc"
  expect "egress.sh applies nothing for METRICS_PORT='$bad'" "no" "$([ -s "$T/eg/nft.in" ] && echo yes || echo no)"
done

echo "documentation and wiring"
has "compose passes METRICS_PORT through" 'METRICS_PORT: "\$\{METRICS_PORT:-\}"' "$(cat compose.yaml)"
has "compose has the publishing line commented out (opt-in)" '^      # - "9153:9153/tcp"$' "$(cat compose.yaml)"
hasnt "compose publishes no metrics port by default" '^      - "[^"]*9153' "$(cat compose.yaml)"
has ".env.example shows it commented out" '^#METRICS_PORT=9153$' "$(cat .env.example)"
H=$(cat README.md)
has "README: configuration table row" '\| `METRICS_PORT` \| unset \(off\)' "$H"
has "README: scrape example" "job_name: sniexit" "$H"
has "README: opt-in publishing" 'uncomment `"9153:9153/tcp"`' "$H"
has "README: DoH reservation" '8531' "$H"
has "CI runs this check" 'test/metrics\.sh' "$(cat .github/workflows/ci.yml)"

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
