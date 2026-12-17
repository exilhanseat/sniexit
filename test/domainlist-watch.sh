#!/bin/bash
# Domain list watch tests that need no Podman: smartdns/domainlist-watch.sh against a fake `dig` that stands in for
# dnsdist. The fake records every reload request, reads the files at the moment it handles one (like dnsdist) and
# writes the record of the exact bytes it read (the loader's acknowledgement, see dnsdist.conf). It can be held at
# barriers before and after reading, which makes races between the watch's snapshots and the files dnsdist really
# reads deterministic.
# Usage: test/domainlist-watch.sh
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/run"
FILTER=${1:-}
pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }

# The watch with its fixed paths pointed at $T.
sed -e "s#^DIR=.*#DIR=$T/d#" -e "s#^READY=.*#READY=$T/run/ready#" -e "s#^RECORD=\([^ ]*\) .*#RECORD=$T/run/domainlist.read#" \
  -e "s#^MAP=\([^ ]*\) .*#MAP=$T/run/domains.nginx#" \
  smartdns/domainlist-watch.sh > "$T/watch.sh"
chmod +x "$T/watch.sh"
# Fake dig = fake dnsdist. Control files in $T:
#   fail     : answer SERVFAIL, change nothing
#   stale    : answer NOERROR but do not write the record (a record that cannot be written)
#   maponly  : publish the map but not the record and answer SERVFAIL (the record's rename failed after the map's)
#   barriers : a number; each request while it is > 0 decrements it and stops before reading the files (until
#              "release" exists) and again after reading them (until "return" exists), touching at_barrier / read_done
# Every request reads each list once, keeps those bytes and writes the record from them (F = bytes, U = unreadable).
cat > "$T/bin/dig" <<X
#!/bin/bash
T=$T
echo x >> "\$T/calls"
w() { for _ in \$(seq 1 150); do [ -e "\$T/\$1" ] && return; sleep 0.1; done; }
if [ -e "\$T/fail" ]; then echo ";; ->>HEADER<<- status: SERVFAIL"; exit 0; fi
b=\$(cat "\$T/barriers" 2>/dev/null || echo 0)
if [ "\$b" -gt 0 ]; then echo \$((b - 1)) > "\$T/barriers"; touch "\$T/at_barrier"; w release; fi
read_dir=\$(mktemp -d "\$T/read.XXXXXX")
shopt -s nullglob
rec="\$read_dir/body"; : > "\$rec"
: > "\$T/loaded"
for d in "\$T/d"/*/; do d=\${d%/}; echo "D \${d##*/} run" >> "\$rec"; done
for f in "\$T/d"/*.lst "\$T/d"/*/*.lst; do
  rel=\${f#"\$T/d/"}
  if cp "\$f" "\$read_dir/data" 2>/dev/null; then
    printf 'F %s %s\n' "\$(wc -c < "\$read_dir/data")" "\$rel" >> "\$rec"; cat "\$read_dir/data" >> "\$rec"; echo >> "\$rec"
    cat "\$read_dir/data" >> "\$T/loaded"
  else echo "U \$rel" >> "\$rec"; fi
done
if [ "\$b" -gt 0 ]; then touch "\$T/read_done"; w return; fi
# the generation marker of what was read, in the map and (first line) in the record
marker="map-\$(cksum < "\$T/loaded" | cut -d' ' -f1)-\$(wc -l < "\$rec").sniexit.local generation;"
echo "\$marker" > "\$read_dir/map"; mv "\$read_dir/map" "\$T/run/domains.nginx"
if [ -e "\$T/maponly" ]; then rm -rf "\$read_dir"; echo ";; ->>HEADER<<- status: SERVFAIL"; exit 0; fi
{ echo "\$marker"; cat "\$rec"; } > "\$read_dir/record"
[ -e "\$T/stale" ] || mv "\$read_dir/record" "\$T/run/domainlist.read"
rm -rf "\$read_dir"
echo ";; ->>HEADER<<- status: NOERROR"; echo "x. 60 IN A 127.0.0.7"
X
chmod +x "$T/bin/dig"

calls() { [ -e "$T/calls" ] && wc -l < "$T/calls" || echo 0; }
loaded() { tr '\n' ' ' < "$T/loaded" 2>/dev/null | sed 's/ $//'; }
files() { cat "$T/d"/*.lst 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
count() { grep -cE "$1" "$T/log"; }
# dnsdist_loads: a load as dnsdist does at its start (also what a manual reload does)
dnsdist_loads() { PATH=$T/bin:$PATH dig >/dev/null; }
start() {   # start [--loaded]: a directory with one list O; --loaded: dnsdist has already loaded it
  chmod -R u+rwx "${T:?}/d" 2>/dev/null
  rm -rf "${T:?}/d" "${T:?}/calls" "${T:?}/loaded" "${T:?}/log" "${T:?}"/run/* "${T:?}"/read.*
  local f; for f in fail stale maponly barriers at_barrier release read_done return; do rm -f "${T:?}/$f"; done
  mkdir -p "$T/d"; echo O > "$T/d/x.lst"
  [ "${1:-}" != --loaded ] || { dnsdist_loads; : > "$T/calls"; }
  PATH=$T/bin:$PATH "$T/watch.sh" > "$T/log" 2>&1 &
  WPID=$!
  sleep 2.5
}
stop() { kill "$WPID" 2>/dev/null; wait "$WPID" 2>/dev/null; }
waitfor() { for _ in $(seq 1 150); do [ -e "$T/$1" ] && return; sleep 0.1; done; }
# aba_round <intermediate>: dnsdist's request is held before it reads; it then reads <intermediate>; the files are A again
# before the request is answered
aba_round() {
  waitfor at_barrier
  echo "$1" > "$T/d/x.lst"; touch "$T/release"
  waitfor read_done
  echo A > "$T/d/x.lst"; touch "$T/return"
  sleep 0.3
  rm -f "$T/at_barrier" "$T/release" "$T/read_done" "$T/return"
}

if [ -z "$FILTER" ]; then
echo test_ready_marker_and_start_line
start
expect "ready marker written after the baseline" "yes" "$([ -e "$T/run/ready" ] && echo yes)"
expect "start line logged" "1" "$(count 'watching .* for Domain list changes')"
stop

echo test_idle_never_requests
start --loaded; sleep 20
expect "20 s idle (record matches the files): no request" "0" "$(calls)"
touch "$T/d/x.lst"; echo hidden > "$T/d/.h.lst"; echo n > "$T/d/notes.txt"; sleep 5
expect "touch, hidden file, other extension: no request" "0" "$(calls)"
stop

echo test_one_edit_is_one_reload
start --loaded; echo A > "$T/d/x.lst"; sleep 6
expect "one request" "1" "$(calls)"
expect "log: change and reload" "1 1" "$(count 'files changed \(changed: x.lst\)') $(count 'reload requested')"
expect "dnsdist holds the edit" "A" "$(loaded)"
sleep 15
expect "idle afterwards: no further request" "1" "$(calls)"
stop

echo test_burst_is_one_reload
start --loaded
for i in 1 2 3 4 5 6 7 8; do echo "a$i" > "$T/d/x.lst"; echo "b$i" > "$T/d/y.lst"; sleep 0.25; done
sleep 6
expect "burst of 8 edits over 2 files: one request" "1" "$(calls)"
expect "final content wins" "a8 b8" "$(loaded)"
sleep 12
expect "idle afterwards: no further request" "1" "$(calls)"
echo q > "$T/d/x.lst"; sleep 0.4; echo a8 > "$T/d/x.lst"; sleep 6
expect "edit undone within a poll: nothing" "1" "$(calls)"
stop

echo test_edit_undone_while_dnsdist_reads_is_corrected   # A, then B while dnsdist reads, then A again
start --loaded
echo 1 > "$T/barriers"; echo A > "$T/d/x.lst"
aba_round B
sleep 8
expect "files are A" "A" "$(files)"
expect "dnsdist ends up with A, not the intermediate B" "A" "$(loaded)"
expect "by one more request" "2" "$(calls)"
sleep 15
expect "idle afterwards: no further request" "2" "$(calls)"
stop

echo test_edit_undone_again_and_again_converges   # every request reads a different intermediate state
start --loaded
echo 3 > "$T/barriers"; echo A > "$T/d/x.lst"
aba_round B; aba_round C; aba_round D
sleep 10
expect "files are A" "A" "$(files)"
expect "dnsdist ends up with A after three disturbed requests" "A" "$(loaded)"
expect "one request per disturbance plus the one that read A" "4" "$(calls)"
sleep 15
expect "idle afterwards: no further request" "4" "$(calls)"
stop

echo test_manual_reload_edit_undone_is_corrected   # not the watch's own request
start --loaded
echo 1 > "$T/barriers"
( PATH=$T/bin:$PATH dig > /dev/null ) &   # an operator's reload query, held before it reads
op=$!
aba_round B
wait "$op" 2>/dev/null
sleep 8
expect "dnsdist ends up with the files' content" "$(files)" "$(loaded)"
expect "by the watch's own request" "2" "$(calls)"
sleep 12
expect "idle afterwards: no further request" "2" "$(calls)"
stop

echo test_outage_revert_recovery_and_next_outage
start --loaded
echo A > "$T/d/x.lst"; sleep 6
touch "$T/fail"; echo B > "$T/d/x.lst"; sleep 4
expect "outage warned once" "1" "$(count 'WARN: automatic Domain list reload failed')"
echo A > "$T/d/x.lst"; sleep 3; rm -f "$T/fail"; sleep 3   # files back to what dnsdist holds
expect "recovery logged although the files reverted" "1" "$(count 'works again')"
expect "dnsdist holds the files' content" "A" "$(loaded)"
c=$(calls); sleep 12
expect "idle after the recovery: no further request" "$c" "$(calls)"
touch "$T/fail"; echo C > "$T/d/x.lst"; sleep 6
expect "the next outage warns again" "2" "$(count 'WARN: automatic Domain list reload failed')"
rm -f "$T/fail"; sleep 8
expect "and recovers" "C" "$(loaded)"
stop

echo test_a_record_that_cannot_be_written_is_retried_and_reported_once
start --loaded
touch "$T/stale"; echo A > "$T/d/x.lst"; sleep 14
expect "warned once that the record does not match" "1" "$(count "WARN: dnsdist's record of the loaded Domain list does not match the files")"
c=$(calls)
expect "retried, paced (about every 5 s)" "yes" "$([ "$c" -ge 2 ] && [ "$c" -le 5 ] && echo yes)"
rm -f "$T/stale"; sleep 9
expect "recovered when the record can be written" "A" "$(loaded)"
expect "recovery logged" "1" "$(count 'works again')"
c=$(calls); sleep 12
expect "idle afterwards: no further request" "$c" "$(calls)"
stop

echo test_failures_before_dnsdist_answers_are_quiet
start; touch "$T/fail"; echo A > "$T/d/x.lst"; sleep 8
expect "no warning while dnsdist has never answered" "0" "$(count 'WARN')"
rm -f "$T/fail"; sleep 8
expect "applied once dnsdist answers" "A" "$(loaded)"
stop

echo test_startup_edits_are_applied
start
dnsdist_loads; : > "$T/calls"            # dnsdist loads O
echo A > "$T/d/x.lst"; sleep 6            # edited after the watch's baseline
expect "the edit is applied" "A" "$(loaded)"
expect "by one request" "1" "$(calls)"
stop
start
echo A > "$T/d/x.lst"; sleep 1.5          # edited before dnsdist loads (no record yet)
dnsdist_loads; : > "$T/calls"; sleep 8    # dnsdist read A at its start
expect "dnsdist holds the edit" "A" "$(loaded)"
expect "the edit differs from the baseline: at most one request, then the record matches" "yes" "$([ "$(calls)" -le 1 ] && echo yes)"
c=$(calls); sleep 12
expect "idle afterwards: no further request" "$c" "$(calls)"
stop

echo test_unreadable_files_do_not_churn
if [ "$(id -u)" = 0 ]; then echo "  skip  running as root: permissions do not apply"; else
  start --loaded
  echo secret > "$T/d/u.lst"; chmod 000 "$T/d/u.lst"; sleep 6
  expect "an unreadable list is requested once (permissions are in the snapshot)" "1" "$(calls)"
  sleep 20
  expect "20 s idle with an unreadable list: no churn" "1" "$(calls)"
  chmod 644 "$T/d/u.lst"; sleep 6
  expect "fixing the permissions reloads" "2" "$(calls)"
  expect "and dnsdist now holds the list" "yes" "$(grep -q secret "$T/loaded" && echo yes)"
  sleep 10
  expect "idle afterwards: no further request" "2" "$(calls)"
  stop
fi

fi   # (the core tests above run unless a name filter is given)

echo test_malformed_record
if [[ test_malformed_record == *"$FILTER"* ]]; then
  start --loaded
  touch "$T/stale"                       # dnsdist does not rewrite the record: the watch has to cope with what is there
  echo A > "$T/d/x.lst"; sleep 5         # requests; the record (written before) is dnsdist's, valid but older
  mk=$(head -n1 "$T/run/domains.nginx")
  n=0
  for line in "F 01 x.lst" "F 1e9 x.lst" "F 99999999999999999999 x.lst" "F 2" "D" "Z whatever"; do
    n=$((n + 1))
    { echo "$mk"; echo "$line"; printf 'AB\n'; } > "$T/run/rec.new" && mv "$T/run/rec.new" "$T/run/domainlist.read"
    sleep 2.5
  done
  expect "$n malformed records were examined and refused (the watch kept asking)" "yes" "$([ "$(count "WARN: dnsdist's record of the loaded Domain list does not match")" -ge 1 ] && echo yes)"
  expect "reported once for the same cause, not once per record or poll" "1" "$(count "WARN: dnsdist's record of the loaded Domain list does not match")"
  expect "the watch is still running" "yes" "$(kill -0 "$WPID" 2>/dev/null && echo yes)"
  c=$(calls); sleep 12
  expect "requests stay paced (at most one per 5 s)" "yes" "$([ $(( $(calls) - c )) -le 3 ] && echo yes)"
  rm -f "$T/stale"; sleep 9
  expect "recovers when dnsdist writes a good record" "A" "$(loaded)"
  expect "recovery logged" "yes" "$([ "$(count 'works again')" -ge 1 ] && echo yes)"
  c=$(calls); sleep 10
  expect "idle afterwards: no further request" "$c" "$(calls)"
  stop
fi

echo test_a_record_that_is_not_of_the_published_map_is_no_recovery   # record rename failed after the map's
if [[ test_a_record_that_is_not_of_the_published_map_is_no_recovery == *"$FILTER"* ]]; then
  start --loaded
  echo A > "$T/d/x.lst"; sleep 6         # applied: map and record of A
  touch "$T/maponly"; echo B > "$T/d/x.lst"; sleep 4   # map of B published, record still A's, answer SERVFAIL
  expect "outage warned" "1" "$(count 'WARN: automatic Domain list reload failed')"
  expect "the map is B's, the record A's" "no" "$([ "$(head -n1 "$T/run/domains.nginx")" = "$(head -n1 "$T/run/domainlist.read")" ] && echo yes || echo no)"
  rm -f "$T/maponly"; touch "$T/fail"    # now dnsdist cannot change anything
  echo A > "$T/d/x.lst"; sleep 8         # files are A again: the old record's bytes match them, but the active map is B's
  expect "no false recovery while the record is not of the published map" "0" "$(count 'works again')"
  c=$(calls); sleep 7
  expect "the watch keeps asking" "yes" "$([ "$(calls)" -gt "$c" ] && echo yes)"
  rm -f "$T/fail"; sleep 8
  expect "recovered once dnsdist publishes map and record again" "1" "$(count 'works again')"
  expect "map and record are of the same load" "$(head -n1 "$T/run/domainlist.read")" "$(head -n1 "$T/run/domains.nginx")"
  expect "dnsdist holds the files' content" "A" "$(loaded)"
  c=$(calls); sleep 10
  expect "idle afterwards: no further request" "$c" "$(calls)"
  stop
fi

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
