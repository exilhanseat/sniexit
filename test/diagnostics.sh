#!/bin/bash
# Operator diagnostics without Podman, a kernel WireGuard or a network: supervisor.sh, tunnel.sh and pia.sh run
# against stand-ins on PATH (paths under /run rewritten into a temp dir). Asserts context and next steps, not exact
# prose, and that sentinel secrets and raw provider response bodies never reach the log.
set -u
cd "$(dirname "$0")/.." || exit 1
R=$PWD
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/run" "$T/lib/providers" "$T/tun"
pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
has()  { if grep -qE -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "no match for '$2' in: $3"; fi; }
hasnt() { if grep -qE -- "$2" <<<"$3"; then bad "$1" "unexpected '$2' in: $3"; else ok "$1"; fi; }
count() { expect "$1" "$2" "$(grep -cE -- "$3" <<<"$4")"; }

# --- stand-ins ---------------------------------------------------------------------------------------------------
# supervisor.sh with its runtime directory in $T/run
sed -e "s#/usr/local/lib/sniexit/tls-lib.sh#$PWD/smartdns/tls-lib.sh#" -e "s#/run/sniexit#$T/run#g" supervisor.sh > "$T/supervisor.sh"
for c in egress.sh chown; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; done
printf '#!/bin/sh\n[ "$1" = loop ] && exec sleep 60\nexit 0\n' > "$T/bin/allowed-clients.sh"
printf '#!/bin/sh\nexit "${TUNNEL_RC:-0}"\n' > "$T/bin/tunnel.sh"
printf '#!/bin/sh\necho "${DOH_ENABLED:-unset}" > "%s/doh-enabled"; touch "%s/domains.nginx"; exec sleep 60\n' "$T" "$T/run" > "$T/bin/dnsdist"
printf '#!/bin/sh\nexec sleep 60\n' > "$T/bin/tls-watch.sh"
printf '#!/bin/sh\nexec sleep 60\n' > "$T/bin/nginx"
printf '#!/bin/sh\ntouch "%s/domainlist-watch.ready"; exec sleep 60\n' "$T/run" > "$T/bin/domainlist-watch.sh"
# probe.sh: pops the first line of $T/seq as the failure reason; "ok" or an empty queue is a pass
cat > "$T/bin/probe.sh" <<'X'
#!/bin/bash
r=$(head -n1 "$STUB_D/seq" 2>/dev/null); sed -i 1d "$STUB_D/seq" 2>/dev/null
[ -z "$r" ] || [ "$r" = ok ] && exit 0
echo "$r"; exit 1
X
# wg: key generation only
printf '#!/bin/sh\ncase "$1" in genkey) echo "cHJpdmF0ZUtleVByaXZhdGVLZXlQcml2YXRlS2V5MDA=";; pubkey) cat >/dev/null; echo "cHVibGljS2V5UHVibGljS2V5UHVibGljS2V5UHVibGk=";; esac\n' > "$T/bin/wg"
# ip: no default route at all
printf '#!/bin/sh\nexit 0\n' > "$T/bin/ip"
# fake curl (PIA) with its fixtures at their real place
sed -e "s#^F=/fake#F=$R/test/fixtures/pia#" -e "s#/fake-ca.crt#$R/tunnel/ca.crt#g" test/fixtures/pia/bin/curl > "$T/bin/curl"
chmod +x "$T"/bin/*
export STUB_D=$T PATH="$T/bin:$PATH" EXTERNAL_IP=203.0.113.7 ALLOWED_CLIENTS=192.0.2.1

# PIA and Tunnel scripts with their fixed paths under $T
cp tunnel/lib.sh "$T/lib/"
sed -e "s#^CA=.*#CA=$R/tunnel/ca.crt#" -e "s#^LIST_KEY=.*#LIST_KEY=$R/tunnel/serverlist.pem#" tunnel/providers/pia.sh > "$T/lib/providers/pia.sh"
cp tunnel/providers/wireguard.sh "$T/lib/providers/"
sed -e "s#^ROOT=/run/tunnel#ROOT=$T/tun#" tunnel/tunnel.sh > "$T/lib/tunnel.sh"
chmod +x "$T"/lib/providers/*.sh "$T/lib/tunnel.sh"
export SNIEXIT_LIB=$T/lib

# Nothing may come from the caller's environment or from /run: every directory is ours.
unset TUNNEL WG_IFACE WG_TABLE WG_CONF TUNNEL_DIR DOMAINS_DIR SECRETS_DIR PIA_TOKEN_FILE DIP_FILE LOC USER_FILE \
  PASS_FILE PROBE_TARGET PROBE_EXITS MONITOR_INTERVAL MONITOR_RETRIES TUNNEL_TIMEOUT RETRY_DELAY CONNECT_TIMEOUT \
  ACCESS_LOG SNI_RESOLVER EXIT_NAME EXPECTED_COUNTRY
export TUNNEL_DIR=$T/tun DOMAINS_DIR=$T/domains SECRETS_DIR=$T/secrets
mkdir -p "$T/domains" "$T/secrets"
SECRET=SENTINELsecret0123
printf 'testuser\n' > "$T/user"; printf '%s\n' "$SECRET" > "$T/badpass"; cp test/fixtures/pia/pass "$T/pass" 2>/dev/null
# no raw provider body, secret, token or key may be in any diagnostic
clean() {
  hasnt "$1: no secret, token or key" "$SECRET|TESTTOKEN|testpass|PrivateKeyPrivate|cHJpdmF0" "$2"
  hasnt "$1: no raw provider body" 'Unauthorized|Login failed|Service Unavailable|"status"' "$2"
}
tun() { # tun <command> [ENV=VALUE ...]: tunnel.sh from $T/lib; sets $out and $rc
  local cmd=$1; shift
  rm -rf "${T:?}/tun"/* "$T/pia.out"
  out=$(env LOC=philippines USER_FILE="$T/user" PASS_FILE="$T/pass" "$@" "$T/lib/tunnel.sh" "$cmd" 2>&1); rc=$?
}

# --- startup: tunnel.sh and the providers -----------------------------------------------------------------------
echo "startup (providers)"
tun register USER_FILE=/nonexistent
expect "missing credentials: exit 2" 2 "$rc"
has "names the secrets and a next step" 'USER_FILE.*Next:|pia_user' "$out"
tun register PASS_FILE="$T/badpass"
expect "rejected credentials: exit 3" 3 "$rc"
has "says PIA refused the login, names the secrets, says no retry" 'refused the login.*Next:.*secrets' "$out"
clean "rejected credentials" "$out"
tun register FAKE_LOGIN_STATUS=503
expect "provider outage: exit 9" 9 "$rc"
hasnt "outage is not reported as a refusal" 'refused' "$out"
clean "outage" "$out"
tun register FAKE_ADDKEY_LOGINFAIL=1
expect "token refused at addKey: exit 3" 3 "$rc"
has "next step given" 'Next:' "$out"
clean "addKey refusal" "$out"
tun register FAKE_ADDKEY_MALFORMED=missing
expect "malformed peer data: exit 5" 5 "$rc"
has "says other servers are tried / what happened" 'malformed peer data' "$out"
clean "malformed data" "$out"

printf 'DIPtest0123456789abcdefghijklmn\n' > "$T/dip"
tun register DIP_FILE="$T/dip" FAKE_DIP_STATUS=expired
expect "expired dedicated IP token: exit 3" 3 "$rc"
has "says expired, with a next step" "status 'expired'.*Next:" "$out"
tun register DIP_FILE="$T/dip" FAKE_DIP_STATUS="<html>SENTINELbody</html>"
expect "hostile dedicated IP status: exit 3" 3 "$rc"
hasnt "provider text not echoed" 'SENTINELbody|html' "$out"
has "reported as unrecognised" "status 'unrecognised'" "$out"

# --- startup: connect without a default route, up with retries --------------------------------------------------
echo "startup (connect, retries)"
mkdir -p "$T/tun"
rc_connect() {
  rm -rf "${T:?}/tun"/*
  printf 'PEER_CN=x\nPEER_ENDPOINT=198.51.100.1:1337\nPEER_PUBKEY=k\nPEER_ADDRESS=10.0.0.2\n' > "$T/tun/peer.env"
  echo privatekey > "$T/tun/private.key"
  out=$("$T/lib/tunnel.sh" connect 2>&1); rc=$?
}
rc_connect
expect "no default route: exit 6" 6 "$rc"
has "says default route, not WireGuard, and the next step" 'default route.*Next:' "$out"
count "mentions the route cause" 1 'no default route' "$out"
hasnt "does not blame the WireGuard module" 'module' "$out"
out=$(printf '#!/bin/sh\ncase "$*" in *"route show default"*) echo "default via 10.0.0.1 dev eth0";; *"link add"*) exit 1;; esac\n' > "$T/bin/ip2"; chmod +x "$T/bin/ip2"
      cp "$T/bin/ip" "$T/bin/ip.bak"; cp "$T/bin/ip2" "$T/bin/ip"; rc_connect; echo "$rc|$out")
rc=${out%%|*}; out=${out#*|}
expect "route present but no WireGuard interface: exit 6" 6 "$rc"
has "names WireGuard / NET_ADMIN as the cause" 'WireGuard.*(NET_ADMIN|module)' "$out"
hasnt "does not claim a missing route" 'no default route' "$out"
cp "$T/bin/ip.bak" "$T/bin/ip"
tun up FAKE_ADDKEY_DOWN="Server-12745-0a Server-12744-0a" TUNNEL_TIMEOUT=3 RETRY_DELAY=1
expect "unreachable servers: exit 5" 5 "$rc"
has "retries state attempt number and interval" 'attempt [0-9]+ failed.*retrying in 1s' "$out"
has "final failure says the container stops" 'not up after 3s.*(container stops|restarts)' "$out"

# --- startup: supervisor guidance, distinct per cause -----------------------------------------------------------
echo "startup (supervisor)"
sup() { # sup <tunnel rc>: supervisor until it exits; $out stdout+stderr, $rc
  out=$(TUNNEL_RC=$1 timeout 20 bash "$T/supervisor.sh" 2>&1); rc=$?
}
declare -A seen
for code in 2 3 4 5 6 7 9; do
  sup $code
  expect "exit $code: the container exits 1" 1 "$rc"
  has "exit $code: severity, symptom, impact and next step" 'ERROR \[Tunnel\].*exit '"$code"'.*Impact:.*Next:' "$out"
  seen[$code]=$(grep -E 'ERROR \[Tunnel\]' <<<"$out")
done
expect "exit 6 and 7 are explained differently" "no" "$([ "${seen[6]}" = "${seen[7]}" ] && echo yes || echo no)"
expect "exit 2 and 3 are explained differently" "no" "$([ "${seen[2]}" = "${seen[3]}" ] && echo yes || echo no)"
has "exit 6 covers a missing route and WireGuard" 'route.*WireGuard|WireGuard.*route' "${seen[6]}"
has "exit 7 says it connected but carries no traffic" 'connected but carries no traffic' "${seen[7]}"
has "exit 4 points at the server list" 'server list' "${seen[4]}"
has "exit 5 points at the key and region" 'key' "${seen[5]}"
has "exit 3 points at credentials" 'credentials|token|password' "${seen[3]}"
has "exit 2 points at configuration" 'configuration|secret' "${seen[2]}"

# --- optional DNS over HTTPS (encrypted-dns/03): the DOH=1 startup check ------------------------------------------
echo "DNS over HTTPS (supervisor)"
mkdir -p "$T/tlsd"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=dns.test -days 2 \
  -keyout "$T/tlsd/key" -out "$T/tlsd/cert" 2>/dev/null || echo "cannot generate a disposable certificate"
doh_sup() { # doh_sup <DOH value or -> [extra env...]: Smart DNS only, until it stops or 4 s pass
  local v=$1; shift
  rm -f "$T/doh-enabled"
  out=$(env ${v:+DOH=$v} "$@" TLS_STAGE="$T/tls-stage" timeout 4 bash "$T/supervisor.sh" smartdns 2>&1); rc=$?
}
export EXTERNAL_IP=${EXTERNAL_IP:-203.0.113.7} ALLOWED_CLIENTS=${ALLOWED_CLIENTS:-198.51.100.1}
doh_sup 1
expect "DOH=1 without a pair: the container stops with 1" 1 "$rc"
has "DOH=1 without a pair: severity, symptom, impact and next step" 'ERROR \[DoH\].*DOH=1.*certificate and key.*Impact:.*Next:.*tls_cert and tls_key' "$out"
hasnt "DOH=1 without a pair: nothing was started" 'Smart DNS started' "$out"
doh_sup "" TLS_CERT="$T/tlsd/cert" TLS_KEY="$T/tlsd/key"
expect "a pair without DOH: dnsdist is told nothing about DoH" "unset" "$(cat "$T/doh-enabled" 2>/dev/null)"
hasnt "a pair without DOH: no [DoH] line" '\[DoH\]' "$out"
doh_sup 0 TLS_CERT="$T/tlsd/cert" TLS_KEY="$T/tlsd/key"
expect "DOH=0: off, dnsdist is told nothing" "unset" "$(cat "$T/doh-enabled" 2>/dev/null)"
hasnt "DOH=0: no [DoH] line" '\[DoH\]' "$out"
doh_sup yes TLS_CERT="$T/tlsd/cert" TLS_KEY="$T/tlsd/key"
expect "DOH=yes: off, dnsdist is told nothing" "unset" "$(cat "$T/doh-enabled" 2>/dev/null)"
has "DOH=yes: one warning with a next step" 'WARN \[DoH\].*other than 1.*Next:' "$out"
doh_sup 1 TLS_CERT="$T/tlsd/cert" TLS_KEY="$T/tlsd/key"
expect "DOH=1 with a pair: dnsdist is told to serve DoH" "1" "$(cat "$T/doh-enabled" 2>/dev/null)"
count "DOH=1 with a pair: enabled line, port and path" 1 'INFO \[DoH\] DNS over HTTPS enabled on container port 8531 at /dns-query' "$out"
count "DOH=1 with a pair: the DoT line too" 1 'INFO \[DoT\] DNS over TLS enabled on container port 8530' "$out"
hasnt "DOH=1 with a pair: no key data in the output" 'PRIVATE KEY' "$out"
echo x > "$T/tlsd/bad"; doh_sup 1 TLS_CERT="$T/tlsd/bad" TLS_KEY="$T/tlsd/key"
expect "DOH=1 with a bad certificate: the DoT check stops startup first" "1" "$rc"
has "DOH=1 with a bad certificate: ERROR [DoT]" 'ERROR \[DoT\].*not a PEM certificate' "$out"
doh_sup 1 TLS_CERT="$T/tlsd/cert"
expect "DOH=1, half a pair: stops with 1" "1" "$rc"
has "DOH=1, half a pair: ERROR [DoT] half configured" 'ERROR \[DoT\].*half configured' "$out"

# --- the Tunnel watch: repeated failure, recovery, shutdown -----------------------------------------------------
echo "tunnel watch"
watch() { # watch <seconds> <reason lines...>: run the supervisor with the watch at 1 s / 3 failures
  local secs=$1; shift
  printf '%s\n' "$@" > "$T/seq"
  out=$(MONITOR_INTERVAL=1 MONITOR_RETRIES=3 timeout "$secs" bash "$T/supervisor.sh" 2>&1); rc=$?
}
A="tunnel: Exit ch: no ping answer and no recent handshake on wg1"
B="tunnel: no ping answer and no recent handshake on wg0"
watch 15 "$A" "$A" "$A"
expect "three failures end the container with 1" 1 "$rc"
count "first warning only, no per-retry repeat" 1 'WARN \[Tunnel\]' "$out"
has "keeps the Probe's reason and the Exit" 'WARN \[Tunnel\] tunnel: Exit ch: .*\(1/3\).*[Rr]etrying in 1s' "$out"
has "final failure: reason, count, why it stops, next step" 'ERROR \[Tunnel\] tunnel: Exit ch:.*\(3/3\).*stopping the container.*Next:' "$out"
has "restart reasoning refers to ADR-0002" 'ADR-0002' "$out"
count "not reported as an unexpected component exit" 0 'exited unexpectedly' "$out"
watch 15 "$A" "$B" "$B"
count "a changed condition warns again" 2 'WARN \[Tunnel\]' "$out"
has "the changed condition is the new reason" 'WARN \[Tunnel\] tunnel: no ping.*wg0.*\(2/3\)' "$out"
watch 6 "$A" "$A" ok ok ok
count "recovery is reported once" 1 'INFO \[Tunnel\].*after 2 failure' "$out"
has "recovery names the failing Exit" 'INFO \[Tunnel\].*Exit ch' "$out"
count "no final failure after recovery" 0 'ERROR \[Tunnel\]' "$out"
count "one warning for the two failures" 1 'WARN \[Tunnel\]' "$out"
watch 5 ok ok ok
hasnt "healthy operation is quiet" 'WARN|ERROR|INFO \[Tunnel\]' "$out"
watch 15 "$A" "$A" ok "$A" "$A" "$A"
count "after recovery a new failure series warns again" 2 'WARN \[Tunnel\]' "$out"
count "and ends with one final failure" 1 'ERROR \[Tunnel\]' "$out"
count "ACCESS_LOG default: access logging off (supervisor unchanged)" 1 '^access_log off;$' "$(cat "$T/run/nginx-access.conf")"

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
