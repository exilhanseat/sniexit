#!/bin/bash
# Certificate renewal tests that need no Podman (encrypted-dns/02): smartdns/tls-watch.sh and tls-lib.sh against a fake
# `dig` standing in for dnsdist and a real TLS server (`openssl s_server`) that the fake restarts from the staged pair
# on every reload, as dnsdist's reloadAllCertificates() does for new connections; like dnsdist it keeps the old pair
# when the staged one is unusable. Peer certificates are read with `openssl s_client`, so "the serial changes on a new
# TLS connection" is observed on the wire. Certificates are disposable and generated here; nothing is a real secret.
# The real dnsdist reload and the running container are covered by test/dns.sh.
# Usage: test/tls-watch.sh
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; [ ! -e "$T/server.pid" ] || kill "$(cat "$T/server.pid")" 2>/dev/null; rm -rf "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/src" "$T/certs"
PORT=$((20000 + RANDOM % 20000))
pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }

# Disposable pairs with serials 0x1001, 0x1002 and 0x1003, each with its own key.
for n in 1 2 3; do
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=dns.test -days 2 -set_serial $((4096 + n)) \
    -keyout "$T/certs/key$n" -out "$T/certs/cert$n" 2>/dev/null || { echo "cannot generate certificates"; exit 1; }
done

REALCAT=$(command -v cat)
export TLS_STAGE=$T/stage TLS_LIB=$PWD/smartdns/tls-lib.sh
# shellcheck source=smartdns/tls-lib.sh
. smartdns/tls-lib.sh
sed -e 's|^POLL=[0-9]*|POLL=1|' -e 's|^RETRY=[0-9]*|RETRY=3|' smartdns/tls-watch.sh > "$T/watch.sh"
chmod +x "$T/watch.sh"

# Fake dig = fake dnsdist. Control file in $T: fail (answer SERVFAIL without loading anything).
cat > "$T/bin/dig" <<X
#!/bin/bash
T=$T
echo x >> "\$T/calls"
if [ -e "\$T/fail" ]; then echo ";; ->>HEADER<<- status: SERVFAIL"; exit 0; fi
. "$PWD/smartdns/tls-lib.sh"
TLS_STAGE=$T/stage
# dnsdist keeps its old pair when the new one cannot be loaded
if ! tls_pair_problem "\$TLS_STAGE/current/cert.pem" "\$TLS_STAGE/current/key.pem"; then echo ";; ->>HEADER<<- status: SERVFAIL"; exit 0; fi
[ ! -e "\$T/server.pid" ] || kill "\$(cat "\$T/server.pid")" 2>/dev/null
cp -L "\$TLS_STAGE/current/cert.pem" "\$T/loaded.crt"; cp -L "\$TLS_STAGE/current/key.pem" "\$T/loaded.key"
openssl s_server -accept $PORT -cert "\$T/loaded.crt" -key "\$T/loaded.key" -www >/dev/null 2>&1 &
echo \$! > "\$T/server.pid"
sleep 0.5
[ ! -e "\$T/lostack" ] || { echo ";; ->>HEADER<<- status: SERVFAIL"; exit 0; }   # loaded, but the answer is lost
echo ";; ->>HEADER<<- status: NOERROR"; echo "x. 60 IN A 127.0.0.7"
X
chmod +x "$T/bin/dig"
# Stand-ins on the watch's PATH: cat swaps the source for pair 3 once, before copying (a renewal landing between the
# watch's fingerprint and the copy); mktemp fails while nomktemp exists (a staging area that cannot be written).
cat > "$T/bin/cat" <<X
#!/bin/bash
if [ -e "$T/swap_on_cat" ]; then
  rm -f "$T/swap_on_cat"
  $REALCAT "$T/certs/cert3" > "$T/src/cert.new"; $REALCAT "$T/certs/key3" > "$T/src/key.new"; chmod 600 "$T/src/key.new"
  mv "$T/src/cert.new" "$T/src/cert"; mv "$T/src/key.new" "$T/src/key"
fi
exec $REALCAT "\$@"
X
cat > "$T/bin/mktemp" <<X
#!/bin/bash
[ ! -e "$T/nomktemp" ] || { echo "mktemp: No space left on device" >&2; exit 1; }
exec $(command -v mktemp) "\$@"
X
chmod +x "$T/bin/cat" "$T/bin/mktemp"

calls() { [ -e "$T/calls" ] && wc -l < "$T/calls" || echo 0; }
count() { grep -cE "$1" "$T/log"; }
serial() { openssl s_client -connect "127.0.0.1:$PORT" </dev/null 2>/dev/null | openssl x509 -noout -serial 2>/dev/null | cut -d= -f2; }
# install <n> [dest dir]: the pair n as the operator's files, replaced atomically (temporary names, then rename)
install_pair() {
  local d=${2:-$T/src}
  cp "$T/certs/cert$1" "$d/cert.new"; cp "$T/certs/key$1" "$d/key.new"; chmod 600 "$d/key.new"
  mv "$d/cert.new" "$d/cert"; mv "$d/key.new" "$d/key"
}
start() {   # a container at start: pair 1 checked and staged, dnsdist loaded it
  [ ! -e "$T/server.pid" ] || kill "$(cat "$T/server.pid")" 2>/dev/null
  rm -rf "${T:?}/stage" "${T:?}/calls" "${T:?}/log" "${T:?}/server.pid"; : > "$T/calls"
  rm -f "$T/fail" "$T/lostack" "$T/swap_on_cat" "$T/nomktemp"
  install_pair 1
  tls_stage "$T/src/cert" "$T/src/key" || { echo "cannot stage"; exit 1; }
  PATH=$T/bin:$PATH dig >/dev/null; : > "$T/calls"
  [ -z "${BEFORE_WATCH:-}" ] || eval "$BEFORE_WATCH"
  DOT_SRC_CERT=$T/src/cert DOT_SRC_KEY=$T/src/key PATH=$T/bin:$PATH "$T/watch.sh" > "$T/log" 2>&1 &
  WPID=$!
  sleep 2.5
}
stop() { kill "$WPID" 2>/dev/null; wait "$WPID" 2>/dev/null; }

echo test_unchanged_input_is_idle
start
expect "starts with serial 1001" "1001" "$(serial)"
expect "start line logged" "1" "$(count 'watching .* for a renewed certificate')"
sleep 15
touch "$T/src/cert" "$T/src/key"; sleep 4   # a new timestamp is no new content
expect "15 s idle plus touch: no request" "0" "$(calls)"
expect "nothing logged but the start line" "1" "$(wc -l < "$T/log")"
expect "no staging churn (one generation)" "1" "$(find "$T/stage" -maxdepth 1 -name 'gen.*' | wc -l)"
stop

echo test_atomic_replacement_changes_the_serial
start
install_pair 2; sleep 6
expect "a new TLS connection sees serial 1002" "1002" "$(serial)"
expect "one reload request" "1" "$(calls)"
expect "one adoption line with the serial" "1" "$(count 'INFO \[DoT\] adopted the renewed .*serial 1002')"
sleep 12
expect "idle afterwards: no further request" "1" "$(calls)"
expect "idle afterwards: no further log line" "2" "$(wc -l < "$T/log")"
expect "only the current and the previous generation are kept" "2" "$(find "$T/stage" -maxdepth 1 -name 'gen.*' | wc -l)"
stop

echo test_certificate_then_key_is_judged_as_a_pair
start
cp "$T/certs/cert2" "$T/src/cert"; sleep 0.4; cp "$T/certs/key2" "$T/src/key"; sleep 6   # in place, certificate first
expect "no warning for the half-way state" "0" "$(count 'WARN')"
expect "serial 1002 after one reload" "1002 1" "$(serial) $(calls)"
stop

echo test_symlinked_files_are_followed   # a certbot-style live/ link retargeted atomically
start
mkdir -p "$T/lnk/a" "$T/lnk/b"; install_pair 1 "$T/lnk/a"; install_pair 2 "$T/lnk/b"
ln -s a "$T/lnk/live"; ln -s live/cert "$T/lnk/cert"; ln -s live/key "$T/lnk/key"
stop
DOT_SRC_CERT=$T/lnk/cert DOT_SRC_KEY=$T/lnk/key PATH=$T/bin:$PATH "$T/watch.sh" > "$T/log" 2>&1 &
WPID=$!; sleep 2.5
ln -s b "$T/lnk/live.new"; mv -T "$T/lnk/live.new" "$T/lnk/live"; sleep 6
expect "symlink retargeted: serial 1002" "1002" "$(serial)"
stop

echo test_invalid_replacement_keeps_the_working_pair_and_recovers
start
cp "$T/certs/cert3" "$T/src/cert"; sleep 6        # certificate of pair 3, key of pair 1: a mismatched intermediate pair
expect "mismatch: still serial 1001" "1001" "$(serial)"
expect "mismatch: no request to dnsdist" "0" "$(calls)"
expect "mismatch: one warning naming the problem" "1" "$(count "WARN \[DoT\] .*does not belong to the certificate $T/src/cert")"
expect "the warning says the previous pair stays" "1" "$(count 'dnsdist keeps serving the previous pair')"
sleep 10
expect "unchanged bad files: warned once, never retried" "1 0" "$(count WARN) $(calls)"
echo "not a certificate" > "$T/src/cert"; sleep 5
expect "garbage certificate: second warning, still 1001" "2 1001" "$(count WARN) $(serial)"
rm -f "$T/src/cert"; sleep 5
expect "missing certificate (unreadable): third warning, still 1001" "3 1001 0" "$(count WARN) $(serial) $(calls)"
expect "unreadable warning names the files" "1" "$(count 'is missing or not readable')"
cp "$T/certs/cert3" "$T/src/cert"; cp "$T/certs/key3" "$T/src/key"; sleep 6   # corrected
expect "corrected pair adopted: serial 1003" "1003" "$(serial)"
expect "one reload for the recovery, no more warnings" "1 3" "$(calls) $(count WARN)"
expect "adoption logged" "1" "$(count 'adopted the renewed .*serial 1003')"
stop

echo test_bad_replacement_put_back_is_no_news
start
cp "$T/certs/cert3" "$T/src/cert"; sleep 5; cp "$T/certs/cert1" "$T/src/cert"; sleep 5
expect "original restored: no reload, one warning" "0 1 1001" "$(calls) $(count WARN) $(serial)"
cp "$T/certs/cert3" "$T/src/cert"; sleep 5
expect "the same bad replacement again is warned about again" "2" "$(count WARN)"
stop

echo test_encrypted_key_is_refused
start
openssl pkey -in "$T/certs/key2" -aes256 -passout pass:x -out "$T/src/key.enc"
cp "$T/certs/cert2" "$T/src/cert"; cp "$T/src/key.enc" "$T/src/key"; sleep 6
expect "encrypted key: warned, still 1001" "1 1001" "$(count 'not a usable PEM private key') $(serial)"
stop

echo test_no_key_data_in_the_log
start
cp "$T/certs/cert3" "$T/src/cert"; sleep 4; echo junk > "$T/src/key"; sleep 4; install_pair 2; sleep 5
expect "no PEM markers and no key line in the log" "0" \
  "$(grep -c -e 'PRIVATE KEY' -e "$(sed -n 2p "$T/certs/key1")" -e "$(sed -n 2p "$T/certs/key2")" "$T/log")"
stop

echo test_dnsdist_refusal_is_retried_and_recovers
start
touch "$T/fail"; install_pair 2; sleep 12
expect "serial unchanged while dnsdist refuses" "1001" "$(serial)"
expect "one warning for the outage" "1" "$(count 'did not accept the certificate reload')"
c=$(calls)
expect "repeated about every 3 s (test setting)" "yes" "$([ "$c" -ge 3 ] && [ "$c" -le 6 ] && echo yes)"
rm -f "$T/fail"; sleep 6
expect "recovers: serial 1002" "1002" "$(serial)"
expect "recovery logged once" "1" "$(count 'reloaded the certificate again')"
c=$(calls); sleep 10
expect "idle afterwards" "$c" "$(calls)"
stop

echo test_renewal_during_startup_is_adopted   # between startup's copy and the watch's first poll
BEFORE_WATCH='install_pair 2' start
expect "the baseline is the staged copy: the newer source is adopted" "1002 1" "$(serial) $(calls)"
stop; BEFORE_WATCH=''

echo test_change_during_the_copy_is_acknowledged_as_copied
start
touch "$T/swap_on_cat"; install_pair 2; sleep 8   # the swap to pair 3 lands while pair 2's copy is being made
expect "the copy holds the newer pair: serial 1003" "1003" "$(serial)"
expect "acknowledged as copied: one reload, not a second one for the same pair" "1" "$(calls)"
expect "one adoption" "1" "$(count 'adopted the renewed')"
sleep 8
expect "idle afterwards" "1" "$(calls)"
stop

echo test_restoring_the_old_pair_after_a_lost_acknowledgement
start
touch "$T/lostack"; install_pair 2; sleep 8   # dnsdist loaded pair 2, but its answer was lost
expect "dnsdist serves 1002 although the watch got no acknowledgement" "1002" "$(serial)"
install_pair 1; sleep 3; rm -f "$T/lostack"; sleep 10
expect "pair 1 restored: dnsdist is told again and serves 1001" "1001" "$(serial)"
expect "the staged pair is pair 1 as well" "$(openssl x509 -in "$T/certs/cert1" -noout -fingerprint)" "$(openssl x509 -in "$T/stage/current/cert.pem" -noout -fingerprint)"
c=$(calls); sleep 8
expect "settled: idle" "$c" "$(calls)"
stop

echo test_restoring_the_old_pair_after_a_refused_reload
start
touch "$T/fail"; install_pair 2; sleep 6; install_pair 1; sleep 3; rm -f "$T/fail"; sleep 8
expect "still serving 1001, staged current is 1001 too" "1001 $(openssl x509 -in "$T/certs/cert1" -noout -fingerprint)" \
  "$(serial) $(openssl x509 -in "$T/stage/current/cert.pem" -noout -fingerprint)"
c=$(calls); sleep 8
expect "settled: idle" "$c" "$(calls)"
stop

echo test_transient_staging_failure_is_retried_with_unchanged_input
start
touch "$T/nomktemp"; install_pair 2; sleep 12
expect "not adopted while staging fails" "1001" "$(serial)"
expect "one warning, not about the files" "1 0" "$(count 'could not be staged for dnsdist') $(count 'does not belong')"
rm -f "$T/nomktemp"; sleep 8
expect "same valid files, no new edit: adopted on retry" "1002" "$(serial)"
expect "recovery logged once, adoption once" "1 1" "$(count 'could be staged again') $(count 'adopted the renewed')"
c=$(calls); sleep 8
expect "idle afterwards" "$c" "$(calls)"
stop

echo test_staging_area_permissions
start
install_pair 2; sleep 6
expect "default staging parent is outside /run/sniexit, which dnsdist can write" "/run/sniexit-tls" "$(sed -n 's/^TLS_STAGE=\${TLS_STAGE:-\(.*\)}$/\1/p' smartdns/tls-lib.sh)"
expect "staged files: private to root and the dnsdist group (640), directories 750" "640 640 750 750" \
  "$(stat -L -c %a "$T/stage/current/cert.pem" "$T/stage/current/key.pem" "$T/stage/current" "$T/stage" | tr '\n' ' ' | sed 's/ $//')"
expect "no file is group- or world-writable" "0" "$(find "$T/stage" ! -type l -perm /022 | wc -l)"
stop

echo test_library_failures_are_explicit
out=$(TLS_LIB=$T/missing.sh DOT_SRC_CERT=x DOT_SRC_KEY=y "$T/watch.sh" 2>&1); rc=$?
expect "watch: missing library stops with an ERROR line" "1 1" "$rc $(grep -c 'ERROR \[DoT\] cannot load .*missing.sh' <<<"$out")"
sed "s#/usr/local/lib/sniexit/tls-lib.sh#$T/missing.sh#" supervisor.sh > "$T/sup.sh"
out=$(EXTERNAL_IP=192.0.2.1 ALLOWED_CLIENTS=192.0.2.2 timeout 20 bash "$T/sup.sh" smartdns 2>&1); rc=$?
expect "supervisor: missing library is fatal" "1 1" "$rc $(grep -c 'FATAL: cannot load /usr/local/lib/sniexit/tls-lib.sh' <<<"$out")"

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
