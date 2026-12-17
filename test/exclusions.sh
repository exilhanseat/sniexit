#!/bin/bash
# Domain list exclusions without Podman or a network (domain-list/03): "!name" excludes a subtree, the most specific
# listed suffix decides, an exact listed/excluded tie is excluded with a warning, and positive ties keep ADR-0006.
# smartdns/dnsdist.conf runs unchanged under Lua against stand-ins for dnsdist's API (test/fixtures/dnsdist-harness.lua):
# the DNS decision is its classification of each query, the proxies' decision is the published nginx map, evaluated
# here the way nginx evaluates a `hostnames` map (longest matching ".suffix"; value 0 = refused). The real nginx,
# Spoof answers and Exit source addresses are covered by test/dns.sh (test_exclusion_*).
# Needs Lua 5.4: LUA=<command> overrides lua5.4/lua; without one the suite is skipped, unless REQUIRE_LUA=1 (CI).
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
has()  { if grep -qE -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "no match for '$2' in: $3"; fi; }
hasnt() { if grep -qE -- "$2" <<<"$3"; then bad "$1" "unexpected '$2' in: $3"; else ok "$1"; fi; }

LUA_CMD=${LUA:-$(command -v lua5.4 || command -v lua || true)}
if [ -z "$LUA_CMD" ]; then
  if [ "${REQUIRE_LUA:-}" = 1 ]; then bad "Lua 5.4 available" "none found (LUA=...)"; else echo "  SKIP  no Lua interpreter"; fi
  echo "passed=$pass failed=$fail"
  [ "$fail" -eq 0 ]
  exit
fi

mkdir -p "$T/domains" "$T/tun"
printf 'default wg0 10.9.0.2 alias=home\nexit ch wg1 101 10.9.1.1\nexit de wg2 102 10.9.1.2\n' > "$T/tun/exits"
sed -e "s#/etc/sniexit/domains.d/#$T/domains/#" -e "s#/run/tunnel/exits#$T/tun/exits#" \
    -e "s#/run/sniexit/domainlist.read#$T/record#" -e "s#/run/sniexit/domains.nginx#$T/map#" \
    smartdns/dnsdist.conf > "$T/dnsdist.lua"

reset() { rm -rf "${T:?}/domains"; mkdir -p "$T/domains/ch" "$T/domains/de" "$T/domains/home"; }
# lists <path> <content, printf format> : write a list file below domains.d
lists() { printf "$2" > "$T/domains/$1"; }
# dns [command ...] : load the Domain list as dnsdist does, then run each command (reload | query <name> | sh <cmd>)
dns() {
  rm -f "$T/map" "$T/record"
  dout=$(printf '%s\n' "$@" | env EXTERNAL_IP=203.0.113.7 $LUA_CMD test/fixtures/dnsdist-harness.lua "$T/dnsdist.lua" "$T/map" 2>&1)
}
# final : the last block of the transcript (the published map as printed by the harness, then later queries)
final() { awk '/^== /{b=""; next} {b = b $0 "\n"} END{printf "%s", b}' <<<"$dout"; }
# dnsof <name> : "listed" or "unlisted" as the query classification said it (the last answer for that name)
dnsof() { sed -n "s/^query $1 //p" <<<"$dout" | tail -n1; }
# proxyof <name> : what the proxies do with the host name per the published map: the value of the longest matching
# ".suffix" entry (1 or an Exit address: forwarded; 0 or no entry: refused) -> "via <value>" or "refused"
proxyof() {
  local name=${1,,} value
  name=${name%.}
  while [ -n "$name" ]; do
    value=$(awk -v k=".$name" '$1 == k { sub(/;$/, "", $2); print $2; exit }' "$T/map")
    if [ -n "$value" ]; then if [ "$value" = 0 ]; then echo refused; else echo "via $value"; fi; return; fi
    case $name in *.*) name=${name#*.} ;; *) name= ;; esac
  done
  echo refused
}
# both <label> <name> <listed|unlisted> [via] : DNS and proxies agree on the outcome (and the Exit for listed names)
both() {
  local proxy
  expect "$1: DNS, $2" "$3" "$(dnsof "$2")"
  if [ "$3" = listed ]; then proxy="via ${4:-1}"; else proxy=refused; fi
  expect "$1: proxies, $2" "$proxy" "$(proxyof "$2")"
}
# queries <name>... : one "query <name>" command per name, newline separated
queries() { printf 'query %s\n' "$@"; }

echo "example from the ticket: parent, excluded subtree, re-included name"
reset
lists a.lst 'example.test\n!api.example.test\npay.api.example.test\n'
dns "$(queries example.test www.example.test api.example.test v1.api.example.test deep.v1.api.example.test \
  pay.api.example.test x.pay.api.example.test other.example.test notexample.test)"
both "parent" example.test listed
both "parent descendant" www.example.test listed
both "excluded name" api.example.test unlisted
both "excluded descendant" v1.api.example.test unlisted
both "excluded deep descendant" deep.v1.api.example.test unlisted
both "re-included" pay.api.example.test listed
both "re-included descendant" x.pay.api.example.test listed
both "sibling of the excluded name" other.example.test listed
both "suffix that is no label boundary" notexample.test unlisted
has "the map carries the exclusion as 0" '^map: \.api\.example\.test 0;$' "$(final)"
hasnt "no tie warning for plain precedence" 'excluded' "$(grep '^log:' <<<"$dout")"

echo "re-included name keeps its own Exit"
reset
lists a.lst 'example.test\n!api.example.test\n'
lists ch/b.lst 'pay.api.example.test\n'
dns "$(queries www.example.test api.example.test pay.api.example.test x.pay.api.example.test)"
both "Default exit parent" www.example.test listed 1
both "excluded" api.example.test unlisted
both "re-included in Exit ch" pay.api.example.test listed 10.9.1.1
both "descendant of the re-included name" x.pay.api.example.test listed 10.9.1.1

echo "an exclusion in another folder reaches names of other Exits"
reset
lists a.lst 'example.test\n'
lists de/b.lst 'video.example.test\n'
lists ch/c.lst '!example.test/\n!video.example.test\n'   # the first is no host name: skipped
dns "$(queries example.test video.example.test s.video.example.test)"
has "an invalid exclusion is skipped with the existing warning" "skipping invalid name '!example.test/'" "$dout"
both "unaffected parent" example.test listed
both "exclusion from another folder wins over the more specific listing" video.example.test unlisted
both "its descendant" s.video.example.test unlisted

echo "case, trailing dots, spacing"
reset
lists a.lst 'Example.TEST.\n!  API.Example.Test.  # comment\n! \n!\n'
dns "$(queries EXAMPLE.test. api.example.test API.EXAMPLE.TEST. v.Api.Example.Test. www.example.test.)"
both "parent" EXAMPLE.test. listed
both "excluded" api.example.test unlisted
both "excluded, as queried" API.EXAMPLE.TEST. unlisted
both "excluded descendant" v.Api.Example.Test. unlisted
both "listed descendant" www.example.test. listed
has "a bare ! is skipped with the existing warning" "skipping invalid name '!'" "$dout"
expect "map entries are lower case, without dots" ".api.example.test 0;" "$(sed -n 's/^map: //p' <<<"$(final)" | grep api)"

echo "exact ties: the exclusion wins and warns"
reset
lists a.lst 'tie.test\ntie2.test\ntie3.test\ntie4.test\n'
lists ch/b.lst '!TIE.test.\n!tie4.test\n'
lists de/c.lst '!tie2.test\n'
lists home/d.lst '!tie3.test\n'
dns "$(queries tie.test www.tie.test tie2.test tie3.test tie4.test)"
both "listed (Default exit) and excluded (Exit ch), case and dot" tie.test unlisted
both "its descendant" www.tie.test unlisted
both "listed (Default exit) and excluded (Exit de)" tie2.test unlisted
both "listed (Default exit) and excluded (the alias folder)" tie3.test unlisted
both "listed and excluded again" tie4.test unlisted
has "warns, naming both" 'tie.test is listed for the Default exit and excluded in Exit ch: excluded' "$dout"
has "warns for the other Exit" 'tie2.test is listed for the Default exit and excluded in Exit de: excluded' "$dout"
has "warns for the alias folder" 'tie3.test is listed for the Default exit and excluded in the Default exit: excluded' "$dout"
reset
lists ch/a.lst 'tie.test\n'      # an Exit lists it, the Default exit's top-level list excludes it
lists z.lst '!tie.test\n'
lists de/b.lst 'tie.test\n'      # a later listing does not undo the exclusion either
dns "$(queries tie.test)"
both "exclusion read before a later listing" tie.test unlisted
has "warns in that order too" 'tie.test is listed for Exit de and excluded in the Default exit: excluded' "$dout"

echo "positive ties keep ADR-0006"
reset
lists a.lst 'both.test\n'
lists ch/b.lst 'both.test\nonly.test\n'
lists de/c.lst 'only.test\n'
dns "$(queries both.test only.test)"
both "the Default exit wins a positive tie" both.test listed 1
both "the alphabetically first Exit wins between Exits" only.test listed 10.9.1.1
has "with the existing warning" 'both.test is listed for the Default exit and Exit ch: the Default exit used' "$dout"
has "and between Exits" 'only.test is listed for Exit ch and Exit de: Exit ch used' "$dout"
hasnt "and no exclusion warning" 'excluded' "$dout"

echo "additions and removals through reload"
reset
lists a.lst 'example.test\n'
dns "$(queries api.example.test)" "sh printf '!api.example.test\\n' > $T/domains/ch/x.lst" reload "$(queries api.example.test www.example.test)"
expect "before the exclusion: listed" "listed" "$(sed -n 's/^query api.example.test //p' <<<"$dout" | head -n1)"
both "after adding the exclusion" api.example.test unlisted
both "after adding the exclusion, the parent stays" www.example.test listed
dns "sh printf '!api.example.test\\n' > $T/domains/ch/x.lst" reload "sh rm -f $T/domains/ch/x.lst" reload "$(queries api.example.test)"
both "after removing it" api.example.test listed
reset
lists a.lst 'example.test\n!api.example.test\n'
dns "sh printf 'pay.api.example.test\\n' > $T/domains/ch/y.lst" reload "$(queries pay.api.example.test api.example.test)"
both "re-included name added by reload (Exit ch)" pay.api.example.test listed 10.9.1.1
both "and the exclusion stays" api.example.test unlisted
dns "sh printf 'pay.api.example.test\\n' > $T/domains/ch/y.lst" reload "sh rm -f $T/domains/ch/y.lst" reload "$(queries pay.api.example.test)"
both "re-included name removed by reload" pay.api.example.test unlisted
reset
lists a.lst 'example.test\n!api.example.test\n'
dns "sh printf 'example.test\\n' > $T/domains/a.lst" reload "$(queries api.example.test)"
both "exclusion edited out of its list" api.example.test listed

echo "folders that are no running Exit are skipped, exclusions included"
reset; mkdir -p "$T/domains/nowhere"
lists a.lst 'example.test\n'
lists nowhere/e.lst '!api.example.test\n'
dns "$(queries api.example.test)"
both "an exclusion in a skipped folder has no effect" api.example.test listed
has "warns as before" "no Exit 'nowhere' is running" "$dout"

echo "a list that only excludes"
reset
lists a.lst '!lonely.test\n'
dns "$(queries lonely.test www.lonely.test other.test)"
both "nothing listed above it" lonely.test unlisted
both "descendant" www.lonely.test unlisted
both "unrelated" other.test unlisted

echo "DNS and proxies agree over a larger set"
reset
lists a.lst 'a.test\n!b.a.test\nc.b.a.test\n!d.c.b.a.test\n'
lists ch/b.lst 'e.d.c.b.a.test\nz.test\n!y.z.test\n'
names="a.test b.a.test c.b.a.test d.c.b.a.test e.d.c.b.a.test f.e.d.c.b.a.test x.a.test z.test y.z.test w.y.z.test q.z.test"
# shellcheck disable=SC2086   # one query per word
dns "$(queries $names)"
for n in $names; do
  if [ "$(proxyof "$n")" = refused ]; then p=unlisted; else p=listed; fi
  expect "$n: DNS and proxies agree" "$(dnsof "$n")" "$p"
done

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
