#!/bin/bash
# Probe timing and decision tests without Podman or a real WireGuard: wg, ip, ping and dig are stand-ins on PATH.
# Six Tunnels (wg0 + five Exits), ICMP dropped (each ping waits 3 s, then fails), handshakes as set per test.
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
cat > "$T/bin/wg" <<'X'   # wg show <dev> latest-handshakes : "<key> <epoch>" from $T/hs.<dev> (missing file: 0)
echo "key $(cat "$STUB_D/hs.$2" 2>/dev/null || echo 0)"
X
cat > "$T/bin/ip" <<'X'   # ip -4 -o address show dev <dev> : one address per device
echo "1: $6 inet 10.0.0.1/32 scope global $6"
X
cat > "$T/bin/ping" <<'X' # ping -c1 -W3 -I <src> <target>: ICMP is dropped unless $STUB_D/pingok exists
if [ -f "$STUB_D/pingok" ]; then sleep "${PING_OK_WAIT:-0}"; exit 0; fi
sleep "${PING_WAIT:-3}"; exit 1
X
cat > "$T/bin/dig" <<'X'
sleep "${DIG_DELAY:-0}"
case "$*" in *probe.sniexit.local*) echo "$EXTERNAL_IP" ;; *) echo 93.184.216.34 ;; esac
X
cat > "$T/bin/curl" <<'X'   # the trace status asks for: never the network
printf 'ip=203.0.113.9\nloc=XX\n'
X
chmod +x "$T"/bin/*
export STUB_D=$T PATH="$T/bin:$PATH" EXTERNAL_IP=203.0.113.7 PROBE_EXITS=$T/exits
# The records tunnel.sh up writes (see there): the Default exit first, then the others in name order.
records() { printf 'default wg0 10.9.0.1 alias=zz\nexit a wg1 101 10.9.1.1\nexit b wg2 102 10.9.1.2\nexit c wg3 103 10.9.1.3\nexit d wg4 104 10.9.1.4\nexit e wg5 105 10.9.1.5\n' > "$T/exits"; }
records
pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
fresh() { date +%s > "$T/hs.$1"; }
stale() { echo $(( $(date +%s) - 1000 )) > "$T/hs.$1"; }
run() { local t0=$SECONDS out rc; out=$(bash probe.sh "$@"); rc=$?; echo "$rc|$((SECONDS - t0))|$out"; }

for d in wg0 wg1 wg2 wg3 wg4 wg5; do fresh $d; done
r=$(run all)
expect "six fresh handshakes, ICMP dropped: all succeeds" "0" "${r%%|*}"
secs=${r#*|}; secs=${secs%%|*}
[ "$secs" -lt 15 ] && ok "and finishes in ${secs}s (< 15 s)" || bad "all duration" "${secs}s"

for d in wg0 wg1 wg2 wg3 wg4 wg5; do stale $d; done
r=$(run all); secs=${r#*|}; secs=${secs%%|*}
expect "six stale handshakes, ICMP dropped: all fails" "1" "${r%%|*}"
[ "$secs" -lt 15 ] && ok "failure also within 15 s (${secs}s): pings run in parallel" || bad "stale duration" "${secs}s"

for d in wg0 wg1 wg2 wg3 wg4 wg5; do fresh $d; done; stale wg3
r=$(run tunnel)
expect "one stale handshake and no ping: tunnel fails" "1" "${r%%|*}"
expect "names the right Exit" "tunnel: Exit c: no ping answer and no recent handshake on wg3" "${r#*|*|}"
expect "all fails as well" "1" "$(bash probe.sh all >/dev/null; echo $?)"
rm -f "$T/hs.wg3"
expect "missing handshake counts as stale" "tunnel: Exit c: no ping answer and no recent handshake on wg3" "$(bash probe.sh tunnel)"
stale wg0
expect "wg0 named when it is the stale one" "tunnel: no ping answer and no recent handshake on wg0" "$(bash probe.sh tunnel | head -1)"

touch "$T/pingok"
for d in wg0 wg1 wg2 wg3 wg4 wg5; do stale $d; done
r=$(PING_OK_WAIT=3 DIG_DELAY=3 run all); secs=${r#*|}; secs=${secs%%|*}
expect "slow pings (3 s) and slow DNS (3 s each) on six stale Tunnels: all succeeds" "0" "${r%%|*}"
[ "$secs" -lt 15 ] && ok "inside one 15 s deadline (${secs}s)" || bad "slow case duration" "${secs}s"
expect "a successful ping passes with stale handshakes" "0" "$(bash probe.sh tunnel >/dev/null; echo $?)"
expect "startup's ping check really pings" "0" "$(bash probe.sh ping >/dev/null; echo $?)"
rm -f "$T/pingok"
fresh wg0
expect "startup's ping fails when ICMP is dropped, even with a fresh handshake" "1" \
  "$(PING_WAIT=0 bash probe.sh ping >/dev/null; echo $?)"

for d in wg0 wg1 wg2 wg3 wg4 wg5; do fresh $d; done
expect "broken Upstream fails all" "1" "$(printf '#!/bin/sh\ncase "$*" in *probe.sniexit.local*) echo "$EXTERNAL_IP";; esac\n' > "$T/bin/dig"; bash probe.sh all >/dev/null; echo $?)"
expect "and names dns" "dns: upstream resolution failed" "$(bash probe.sh all | head -1)"
printf '#!/bin/sh\ncase "$*" in *probe.sniexit.local*) echo 192.0.2.99;; *) echo 93.184.216.34;; esac\n' > "$T/bin/dig"
expect "broken Spoof fails all" "spoof: probe name not answered with EXTERNAL_IP" "$(bash probe.sh all | head -1)"
expect "no probe subprocess is left behind" "0" "$(pgrep -f "$T/bin/ping" | wc -l)"
# --- the list of running Exits is the one authority (exit-health/04) -------------------------------------------------
printf '#!/bin/sh\ncase "$*" in *probe.sniexit.local*) echo "$EXTERNAL_IP";; *) echo 93.184.216.34;; esac\n' > "$T/bin/dig"   # healthy DNS again
for d in wg0 wg1 wg2 wg3 wg4 wg5; do fresh $d; done
expect "healthy DNS and Tunnels: all passes" "0" "$(bash probe.sh all >/dev/null; echo $?)"
stale wg1; stale wg3
expect "two Exits down: the first in the list is named" "tunnel: Exit a: no ping answer and no recent handshake on wg1" "$(bash probe.sh tunnel)"
for d in wg1 wg3; do fresh $d; done
printf 'default wg0 10.9.0.1\n' > "$T/exits"
expect "Default exit only: healthy" "0" "$(bash probe.sh tunnel >/dev/null; echo $?)"
stale wg0
expect "Default exit only: wg0 checked" "tunnel: no ping answer and no recent handshake on wg0" "$(bash probe.sh tunnel)"
fresh wg0
printf 'default wg7 10.9.0.1\nexit a wg1 101 10.9.1.1\n' > "$T/exits"; stale wg7; fresh wg1
expect "the Default exit's interface comes from its record, not from a convention" \
  "tunnel: no ping answer and no recent handshake on wg7" "$(bash probe.sh tunnel)"
fresh wg7
rm -f "$T/exits"
expect "no list at all: the Default exit alone is checked" "0" "$(bash probe.sh tunnel >/dev/null; echo $?)"
stale wg0
expect "no list at all: and fails when it is down" "tunnel: no ping answer and no recent handshake on wg0" "$(bash probe.sh tunnel)"
fresh wg0
bad_list() {   # bad_list <label> <content, printf format>: the Probe fails, naming the list, whatever the handshakes say
  printf "$2" > "$T/exits"
  expect "$1: tunnel fails" "1" "$(bash probe.sh tunnel >/dev/null; echo $?)"
  case "$(bash probe.sh tunnel)" in "tunnel: "*"$T/exits"*) ok "$1: names the list" ;; *) bad "$1: names the list" "$(bash probe.sh tunnel)" ;; esac
  expect "$1: all fails" "1" "$(bash probe.sh all >/dev/null; echo $?)"
  case "$(bash probe.sh status)" in *"exits=unreadable("*) ok "$1: status says the list is unreadable" ;; *) bad "$1: status" "$(bash probe.sh status)" ;; esac
}
bad_list "empty list" ''
bad_list "old format" 'a wg1\nb wg2\n'
bad_list "no Default record" 'exit a wg1 101 10.9.1.1\n'
bad_list "garbage" 'default wg0 10.9.0.1\nnonsense\n'
bad_list "bad address" 'default wg0 10.9.0.1\nexit a wg1 101 10.9.1.256\n'
bad_list "wildcard address" 'default wg0 10.9.0.1\nexit a wg1 101 0.0.0.0\n'
bad_list "loopback address" 'default wg0 10.9.0.1\nexit a wg1 101 127.0.0.1\n'
bad_list "Exit named like the alias" 'default wg0 10.9.0.1 alias=a\nexit a wg1 101 10.9.1.1\n'
bad_list "Exit sharing the Default exit's address" 'default wg0 10.9.0.1\nexit a wg1 101 10.9.0.1\n'
bad_list "Exits sharing an address" 'default wg0 10.9.0.1\nexit a wg1 101 10.9.1.1\nexit b wg2 102 10.9.1.1\n'
bad_list "leading-zero address" 'default wg0 10.9.0.1\nexit a wg1 101 10.9.01.1\n'
bad_list "duplicate name" 'default wg0 10.9.0.1\nexit a wg1 101 10.9.1.1\nexit a wg2 102 10.9.1.2\n'
bad_list "shared interface" 'default wg0 10.9.0.1\nexit a wg1 101 10.9.1.1\nexit b wg1 102 10.9.1.2\n'
bad_list "out of order" 'default wg0 10.9.0.1\nexit b wg1 101 10.9.1.2\nexit a wg2 102 10.9.1.1\n'
bad_list "CRLF" 'default wg0 10.9.0.1\r\n'
records
expect "status lists every Exit by name" "1" "$(bash probe.sh status | grep -c 'exit:a=up() exit:b=up() exit:c=up() exit:d=up() exit:e=up() ')"
expect "and does not list the Default exit as one" "0" "$(bash probe.sh status | grep -c 'exit:default')"
stale wg2
expect "a down Exit is shown down in status" "1" "$(bash probe.sh status | grep -c 'exit:b=down() ')"
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
