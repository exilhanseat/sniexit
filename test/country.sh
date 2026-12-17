#!/bin/bash
# Default exit country check without Podman, a network or a real clock (exit-health/02): country.sh, probe.sh and
# supervisor.sh run against stand-ins on PATH. curl answers from a queue of traces, one per call, and records the
# interface it was given; sleep moves a fake clock on and ends country.sh's loop after SLEEPS calls, so the six-hourly
# schedule is checked without waiting. The supervisor's other parts are stand-ins, as in test/diagnostics.sh.
# No request leaves the host.
set -u
cd "$(dirname "$0")/.." || exit 1
R=$PWD
T=$(mktemp -d); trap 'kill "${SUP_PID:-}" 2>/dev/null; rm -rf "$T"' EXIT
S=$T/state
REAL_SLEEP=$(command -v sleep)
mkdir -p "$T/bin" "$T/cbin" "$S"
pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
count() { expect "$1" "$2" "$(grep -cE -- "$3" <<<"$4")"; }   # count <label> <n> <regex> <text>

# --- stand-ins ---------------------------------------------------------------------------------------------------
# curl: answers with the next line of $STUB_D/seq (a country code, "noloc" for a trace without loc=, "fail" for a
# timeout) and logs "<fake clock> <interface>" per call. An empty queue is a timeout as well.
cat > "$T/bin/curl" <<'X'
#!/bin/bash
args=("$@") iface=""
for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[i]}" = --interface ] && iface=${args[i+1]}; done
echo "$(cat "$STUB_D/clock") $iface" >> "$STUB_D/calls"
line=$(head -n1 "$STUB_D/seq" 2>/dev/null)
[ -n "$line" ] || exit 28
sed -i 1d "$STUB_D/seq"
case "$line" in
  fail) exit 28 ;;
  noloc) printf 'ip=203.0.113.9\n' ;;
  *) printf 'ip=203.0.113.9\nloc=%s\n' "$line" ;;
esac
X
# sleep (only on the PATH of country.sh): moves the fake clock on; the call that reaches SLEEPS fails, ending the loop
cat > "$T/cbin/sleep" <<'X'
#!/bin/bash
echo "$1" >> "$STUB_D/sleeps"
echo $(( $(cat "$STUB_D/clock") + $1 )) > "$STUB_D/clock"
[ "$(wc -l < "$STUB_D/sleeps")" -lt "${SLEEPS:-1}" ]
X
# wg: a fresh handshake now (status and the Probe need no ping); ip: every interface exists; pgrep: no dnsdist
cat > "$T/bin/wg" <<'X'
#!/bin/sh
[ "$3" = latest-handshakes ] && echo "key $(date +%s)"
exit 0
X
printf '#!/bin/sh\nexit 0\n' > "$T/bin/ip"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/pgrep"
cat > "$T/bin/dig" <<'X'
#!/bin/sh
case "$*" in *probe.sniexit.local*) echo "$EXTERNAL_IP" ;; *) echo 93.184.216.34 ;; esac
X
chmod +x "$T"/bin/* "$T"/cbin/*

export STUB_D=$S EXTERNAL_IP=203.0.113.7 PATH="$T/bin:$PATH"
export COUNTRY_EXITS=$T/exits PROBE_EXITS=$T/exits
unset EXPECTED_COUNTRY SLEEPS

# reset <Default exit record> <trace answers, space-separated>: a fresh fake clock, answer queue and logs
reset() {
  rm -rf "$S"; mkdir -p "$S"
  echo 1000 > "$S/clock"; : > "$S/calls"; : > "$S/sleeps"
  printf '%s\n' $2 > "$S/seq"
  printf '%s\n' "$1" > "$T/exits"
}
calls() { grep -c '' "$S/calls"; }
# watch_run <EXPECTED_COUNTRY, or - for unset> <SLEEPS>: country.sh watch on the fake clock; sets OUT and RC
watch_run() {
  OUT=$(
    if [ "$1" = - ]; then unset EXPECTED_COUNTRY; else export EXPECTED_COUNTRY=$1; fi
    SLEEPS=$2 PATH="$T/cbin:$PATH" bash "$R/country.sh" watch 2>&1
  ); RC=$?
}
# status_run <EXPECTED_COUNTRY, or - for unset> <trace answer>: probe.sh status with handshake, server and nginx
# normalised (they depend on the host); sets OUT
status_run() {
  reset "default wg0 10.9.0.1" "$2"
  OUT=$(
    if [ "$1" = - ]; then unset EXPECTED_COUNTRY; else export EXPECTED_COUNTRY=$1; fi
    bash "$R/probe.sh" status 2>&1 | sed -e 's/handshake=[^ ]* ago/handshake=H/' -e 's/server=[^ ]*/server=S/' -e 's/nginx=[a-z]*/nginx=N/'
  )
}

echo "== unset or empty: nothing is requested, nothing is printed"
reset "default wg0 10.9.0.1" "DE"
watch_run - 1
expect "unset: exits 0" 0 "$RC"
expect "unset: no request" 0 "$(calls)"
expect "unset: no output" "" "$OUT"
reset "default wg0 10.9.0.1" "DE"
watch_run "" 1
expect "empty: exits 0" 0 "$RC"
expect "empty: no request" 0 "$(calls)"
expect "empty: no output" "" "$OUT"

echo "== invalid codes: one warning, no request, exits 0"
for v in DEU D 1A "D E" Germany DE1 "D-"; do
  reset "default wg0 10.9.0.1" "DE"
  watch_run "$v" 1
  expect "'$v': exits 0" 0 "$RC"
  expect "'$v': no request" 0 "$(calls)"
  count "'$v': one warning that it is not checked" 1 '^WARN \[Country\] EXPECTED_COUNTRY is not a two-letter country code' "$OUT"
done

echo "== matching country, case-insensitive"
for v in DE de De; do
  reset "default wg0 10.9.0.1" "DE"
  watch_run "$v" 1
  expect "'$v': exits 0" 0 "$RC"
  count "'$v': one INFO match at startup" 1 '^INFO \[Country\] Default exit country DE matches EXPECTED_COUNTRY DE\.' "$OUT"
  count "'$v': no warning" 0 '^WARN' "$OUT"
done

echo "== mismatch, missing loc, timeout and XX are told apart"
reset "default wg0 10.9.0.1" "SG"
watch_run DE 1
count "mismatch: one WARN with both codes" 1 '^WARN \[Country\] Default exit country is SG but EXPECTED_COUNTRY is DE\.' "$OUT"
count "mismatch: not reported as unobserved" 0 'could not be observed' "$OUT"
expect "mismatch: exits 0" 0 "$RC"
reset "default wg0 10.9.0.1" "noloc"
watch_run DE 1
count "missing loc: one WARN, observation failed" 1 '^WARN \[Country\] Default exit country could not be observed \(the trace answer has no country' "$OUT"
count "missing loc: not a mismatch" 0 ' is [A-Z][A-Z] but |mismatch' "$OUT"
expect "missing loc: exits 0" 0 "$RC"
reset "default wg0 10.9.0.1" "fail"
watch_run DE 1
count "timeout: one WARN naming the interface and time" 1 'could not be observed \(no answer through wg0 within 5 s\)' "$OUT"
count "timeout: not a mismatch" 0 ' is [A-Z][A-Z] but ' "$OUT"
reset "default wg0 10.9.0.1" "XX"
watch_run DE 1
count "XX (unknown country): unobserved, not a mismatch" 1 'could not be observed \(the trace answer has no country' "$OUT"

echo "== the six-hourly schedule on a fake clock"
reset "default wg0 10.9.0.1" "DE DE DE DE"
watch_run DE 4
expect "checks at start, 6 h, 12 h and 18 h" "1000 22600 44200 65800" "$(awk '{print $1}' "$S/calls" | paste -sd' ')"
expect "each request leaves through the Default exit" "wg0 wg0 wg0 wg0" "$(awk '{print $2}' "$S/calls" | paste -sd' ')"
expect "the wait between checks is 21600 s" "21600 21600 21600 21600" "$(paste -sd' ' "$S/sleeps")"
expect "exits 0 when the loop ends" 0 "$RC"

echo "== the Default exit's interface comes from its record"
reset "default wg7 10.9.0.1 alias=zz" "DE"
watch_run DE 1
expect "the request uses wg7" "wg7" "$(awk '{print $2}' "$S/calls")"
reset "exit a wg1 101 10.9.1.1" "DE"
watch_run DE 1
expect "no Default record: no request" 0 "$(calls)"
count "no Default record: unobserved, named" 1 'could not be observed \(no Default exit interface' "$OUT"
expect "no Default record: exits 0" 0 "$RC"
reset "default wg0 10.9.0.1" "DE"
rm -f "$T/exits"
watch_run DE 1
expect "no list at all: no request" 0 "$(calls)"
expect "no list at all: exits 0" 0 "$RC"

echo "== recovery and repeats"
reset "default wg0 10.9.0.1" "DE fail fail DE SG SG DE"
watch_run DE 7
expect "seven checks, exits 0" "7 0" "$(calls) $RC"
expect "levels: match, unobserved, quiet repeat, recovery, mismatch twice, recovery" "INFO WARN INFO WARN WARN INFO" \
  "$(awk '{print $1}' <<<"$OUT" | paste -sd' ')"
count "unobserved warned once" 1 'could not be observed' "$OUT"
count "recovery after unobserved says so" 1 'matches EXPECTED_COUNTRY DE again \(was unobserved\)' "$OUT"
count "mismatch warned at each check" 2 '^WARN \[Country\] Default exit country is SG but' "$OUT"
count "recovery after mismatch says so" 1 'matches EXPECTED_COUNTRY DE again \(was mismatch\)' "$OUT"

echo "== the Probe is unaffected: its health checks never ask for a trace"
reset "default wg0 10.9.0.1" "SG"
for mode in all tunnel; do
  out=$(EXPECTED_COUNTRY=DE bash "$R/probe.sh" $mode 2>&1); rc=$?
  expect "EXPECTED_COUNTRY=DE: probe.sh $mode passes" "0|" "$rc|$out"
done
expect "and asks for no trace" 0 "$(calls)"

echo "== status: unchanged when unset, both codes and the verdict when set"
status_run - "DE"
expect "unset: status line as before" \
  "tunnel=up server=S handshake=H exit_ip=203.0.113.9(DE) upstream_dns=ok dnsdist=down nginx=N" "$OUT"
status_run DE "DE"
expect "match" "tunnel=up server=S handshake=H exit_ip=203.0.113.9(DE) upstream_dns=ok dnsdist=down nginx=N expected_country=DE actual_country=DE match" "$OUT"
status_run de "DE"
expect "lower-case expectation" "tunnel=up server=S handshake=H exit_ip=203.0.113.9(DE) upstream_dns=ok dnsdist=down nginx=N expected_country=DE actual_country=DE match" "$OUT"
status_run SG "DE"
expect "mismatch" "tunnel=up server=S handshake=H exit_ip=203.0.113.9(DE) upstream_dns=ok dnsdist=down nginx=N expected_country=SG actual_country=DE mismatch" "$OUT"
status_run DE "noloc"
expect "no country observed" "tunnel=up server=S handshake=H exit_ip=203.0.113.9(?) upstream_dns=ok dnsdist=down nginx=N expected_country=DE actual_country=unobserved" "$OUT"
status_run DE "XX"
expect "XX is unobserved" "tunnel=up server=S handshake=H exit_ip=203.0.113.9(XX) upstream_dns=ok dnsdist=down nginx=N expected_country=DE actual_country=unobserved" "$OUT"
status_run DEU "DE"
expect "invalid value" "tunnel=up server=S handshake=H exit_ip=203.0.113.9(DE) upstream_dns=ok dnsdist=down nginx=N expected_country=invalid(ignored)" "$OUT"

echo "== supervisor: the check starts only when set, and nothing it does stops the container"
# stand-ins for the other parts of supervisor.sh (as in test/diagnostics.sh); its runtime directory moves into $T
sed -e "s#/usr/local/lib/sniexit/tls-lib.sh#$R/smartdns/tls-lib.sh#" -e "s#/run/sniexit#$T/run#g" supervisor.sh > "$T/supervisor.sh"
for c in egress.sh chown tunnel.sh; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; done
printf '#!/bin/sh\n[ "$1" = loop ] && exec sleep 60\nexit 0\n' > "$T/bin/allowed-clients.sh"
printf '#!/bin/sh\ntouch "%s/domains.nginx"; exec sleep 60\n' "$T/run" > "$T/bin/dnsdist"
printf '#!/bin/sh\nexec sleep 60\n' > "$T/bin/nginx"
printf '#!/bin/sh\ntouch "%s/domainlist-watch.ready"; exec sleep 60\n' "$T/run" > "$T/bin/domainlist-watch.sh"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/probe.sh"
# country.sh stand-ins: one that stays up and records its pid, one that fails at once
printf '#!/bin/sh\necho $$ > "%s/country.pid"; exec sleep 60\n' "$T" > "$T/country-up.sh"
printf '#!/bin/sh\nexit 1\n' > "$T/country-fail.sh"
chmod +x "$T"/bin/* "$T"/*.sh

# sup_start <EXPECTED_COUNTRY, or -> <country stand-in>: supervisor.sh in the background, returned once Smart DNS runs
sup_start() {
  rm -f "$T/country.pid" "$T/sup.log"; rm -rf "$T/run"
  cp "$T/$2" "$T/bin/country.sh"
  (
    if [ "$1" = - ]; then unset EXPECTED_COUNTRY; else export EXPECTED_COUNTRY=$1; fi
    exec env EXTERNAL_IP=203.0.113.7 ALLOWED_CLIENTS=192.0.2.1 MONITOR_INTERVAL=60 bash "$T/supervisor.sh"
  ) > "$T/sup.log" 2>&1 &
  SUP_PID=$!
  for _ in $(seq 1 100); do grep -q 'Smart DNS started' "$T/sup.log" 2>/dev/null && break; "$REAL_SLEEP" 0.1; done
}
# sup_stop: TERM the container's supervisor and record its exit status
sup_stop() { kill -TERM "$SUP_PID" 2>/dev/null; wait "$SUP_PID" 2>/dev/null; SUP_RC=$?; }
# proc_state <pid>: the process state letter, empty once it is gone (a zombie shows as Z)
proc_state() { sed -e 's/^.*) //' -e 's/ .*//' "/proc/$1/stat" 2>/dev/null; }

sup_start - country-up.sh
expect "unset: Smart DNS starts" 1 "$(grep -c 'Smart DNS started' "$T/sup.log")"
"$REAL_SLEEP" 0.5
expect "unset: no country check is started" "absent" "$([ -e "$T/country.pid" ] && echo started || echo absent)"
sup_stop
expect "unset: the container stops cleanly on TERM" 0 "$SUP_RC"

sup_start DE country-up.sh
for _ in $(seq 1 50); do [ -s "$T/country.pid" ] && break; "$REAL_SLEEP" 0.1; done
cpid=$(cat "$T/country.pid" 2>/dev/null)
expect "set: the country check is started" "started" "$([ -n "$cpid" ] && echo started)"
sup_stop
for _ in $(seq 1 30); do st=$(proc_state "$cpid"); [ -z "$st" ] || [ "$st" = Z ] && break; "$REAL_SLEEP" 0.1; done
expect "set: the country check ends with the container" "gone" "$(st=$(proc_state "$cpid"); [ -z "$st" ] || [ "$st" = Z ] && echo gone || echo "$st")"
expect "set: the container stops cleanly on TERM" 0 "$SUP_RC"

sup_start DE country-fail.sh
"$REAL_SLEEP" 2
expect "failing country check: the container keeps running" "running" \
  "$(kill -0 "$SUP_PID" 2>/dev/null && echo running || echo stopped)"
count "failing country check: no stop message" 0 'stopping container|a component' "$(cat "$T/sup.log")"
sup_stop
expect "failing country check: stops on TERM only" 0 "$SUP_RC"

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
