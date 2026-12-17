#!/bin/bash
# Running Exit identity without Podman, a kernel WireGuard or a network (exit-health/04): one record list written by
# tunnel.sh up (/run/tunnel/exits) that Smart DNS and the Probe both follow. tunnel.sh and both providers run against
# stand-ins on PATH (paths under /run rewritten into a temp dir); smartdns/dnsdist.conf runs unchanged under a Lua
# interpreter against stand-ins for dnsdist's API (test/fixtures/dnsdist-harness.lua). Covers the approved alias
# matrix at startup and on reload, mixed Providers, ordering, malformed or missing records and no fallback.
# Needs Lua 5.4 for the Smart DNS half: LUA=<command> overrides lua5.4/lua; without one that half is skipped, unless
# REQUIRE_LUA=1 (CI), which makes it a failure.
set -u
cd "$(dirname "$0")/.." || exit 1
R=$PWD
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/lib/providers" "$T/tun" "$T/domains" "$T/secrets"
pass=0 fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1: $2"; fail=$((fail + 1)); }
expect() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }
has()  { if grep -qE -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "no match for '$2' in: $3"; fi; }
hasnt() { if grep -qE -- "$2" <<<"$3"; then bad "$1" "unexpected '$2' in: $3"; else ok "$1"; fi; }

# --- stand-ins ---------------------------------------------------------------------------------------------------
printf '#!/bin/sh\ncase "$1" in genkey) echo "cHJpdmF0ZUtleVByaXZhdGVLZXlQcml2YXRlS2V5MDA=";; pubkey) cat >/dev/null; echo "cHVibGljS2V5UHVibGljS2V5UHVibGljS2V5UHVibGk=";; esac\nexit 0\n' > "$T/bin/wg"
# ip: a default route to eth0, nothing else is configured; every change succeeds, except that no rule is left to delete
printf '#!/bin/sh\ncase "$*" in *"route show default"*) echo "default via 10.0.0.1 dev eth0";; *"rule del"*) exit 1;; esac\nexit 0\n' > "$T/bin/ip"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/probe.sh"
# The fake PIA gives every key the same tunnel address; real PIA gives each its own, which Exits depend on (ADR-0006),
# so this copy counts its addKey calls and hands out 10.185.5.21, .22, ...
sed -e "s#^F=/fake#F=$R/test/fixtures/pia#" -e "s#/fake-ca.crt#$R/tunnel/ca.crt#g" \
    -e 's#peer_ip:"10.185.5.159"#peer_ip:$pip#' \
    -e "s#--arg m \"\${FAKE_ADDKEY_MALFORMED:-}\"#--arg m \"\${FAKE_ADDKEY_MALFORMED:-}\" --arg pip \"10.185.5.\$((20 + \$(wc -l < $T/addkeys)))\"#" \
    -e "s#^    pub=\$(field pubkey)#    echo >> $T/addkeys; pub=\$(field pubkey)#" test/fixtures/pia/bin/curl > "$T/bin/curl"
: > "$T/addkeys"
chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH"
cp tunnel/lib.sh "$T/lib/"
sed -e "s#^CA=.*#CA=$R/tunnel/ca.crt#" -e "s#^LIST_KEY=.*#LIST_KEY=$R/tunnel/serverlist.pem#" tunnel/providers/pia.sh > "$T/lib/providers/pia.sh"
cp tunnel/providers/wireguard.sh "$T/lib/providers/"
sed -e "s#^ROOT=/run/tunnel#ROOT=$T/tun#" tunnel/tunnel.sh > "$T/lib/tunnel.sh"
chmod +x "$T"/lib/providers/*.sh "$T/lib/tunnel.sh"
unset TUNNEL WG_IFACE WG_TABLE WG_CONF TUNNEL_DIR DOMAINS_DIR SECRETS_DIR PIA_TOKEN_FILE DIP_FILE LOC USER_FILE PASS_FILE \
  PROBE_TARGET PROBE_EXITS TUNNEL_TIMEOUT RETRY_DELAY CONNECT_TIMEOUT EXIT_NAME
export SNIEXIT_LIB=$T/lib TUNNEL_DIR=$T/tun DOMAINS_DIR=$T/domains SECRETS_DIR=$T/secrets
printf 'testuser\n' > "$T/user"; cp test/fixtures/pia/pass "$T/pass"
printf 'DIPtest0123456789abcdefghijklmn\n' > "$T/dip"
KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=

# wgconf <file> <address> <endpoint ip> : a WireGuard configuration
wgconf() {
  printf '%s\n' "[Interface]" "PrivateKey = $KEY" "Address = $2/32" "[Peer]" "PublicKey = $KEY" "Endpoint = $3:51820" > "$1"
}
wgconf "$T/wg.conf" 10.9.0.2 198.51.100.10     # the Default exit when TUNNEL=wireguard

# reset: no folders, no secrets
reset() { rm -rf "${T:?}/domains" "${T:?}/secrets" "${T:?}/tun"; mkdir -p "$T/domains" "$T/secrets" "$T/tun"; }
# folder <name> [name...] : Domain list folders with one list each (names <name>.test)
folder() { local n; for n in "$@"; do mkdir -p "$T/domains/$n"; echo "$n.test" > "$T/domains/$n/$n.lst"; done; }
# secret <name> <address> <endpoint ip> : secrets/wg_conf.<name>
secret() { wgconf "$T/secrets/wg_conf.$1" "$2" "$3"; }
# up [ENV=VALUE ...] : tunnel.sh up; sets $out, $rc and $exits (the published records)
up() {
  rm -rf "${T:?}/tun"; mkdir -p "$T/tun"
  out=$(env USER_FILE="$T/user" PASS_FILE="$T/pass" TUNNEL_TIMEOUT=3 RETRY_DELAY=1 "$@" "$T/lib/tunnel.sh" up 2>&1); rc=$?
  exits=$(cat "$T/tun/exits" 2>/dev/null)
}
# addr <dir> : the tunnel address in $T/tun/<dir>/peer.env
addr() { sed -n 's/^PEER_ADDRESS=//p' "$T/tun/$1/peer.env" 2>/dev/null; }
cn() { sed -n 's/^PEER_CN=//p' "$T/tun/$1/peer.env" 2>/dev/null; }

# --- Lua (Smart DNS) ---------------------------------------------------------------------------------------------
LUA_CMD=${LUA:-$(command -v lua5.4 || command -v lua || true)}
if [ -z "$LUA_CMD" ]; then
  if [ "${REQUIRE_LUA:-}" = 1 ]; then bad "Lua 5.4 available" "none found (LUA=...)"; fi
  echo "  SKIP  Smart DNS checks: no Lua interpreter"
fi
sed -e "s#/etc/sniexit/domains.d/#$T/domains/#" -e "s#/run/tunnel/exits#$T/tun/exits#" \
    -e "s#/run/sniexit/domainlist.read#$T/record#" \
    -e "s#/run/sniexit/domains.nginx#$T/map#" smartdns/dnsdist.conf > "$T/dnsdist.lua"
# dns [command ...] : load the Domain list as dnsdist does, then run each command (reload | sh <command>); $dout is
# the whole transcript. LOC is exported on purpose: Smart DNS must not read it any more.
dns() {
  rm -f "$T/map"
  dout=$(printf '%s\n' "$@" | env EXTERNAL_IP=203.0.113.7 LOC="${DNS_LOC:-swiss}" $LUA_CMD test/fixtures/dnsdist-harness.lua "$T/dnsdist.lua" "$T/map" 2>&1)
}
final() { awk '/^== /{b=""; next} {b = b $0 "\n"} END{printf "%s", b}' <<<"$dout"; }
# via <name> : where the final map sends <name> ("1" Default exit, or an Exit's address; empty: not forwarded)
via() { final | sed -n "s/^map: \\.$1 \\(.*\\);\$/\\1/p"; }

# --- 1. the approved alias matrix at startup, by Provider -------------------------------------------------------
echo "startup matrix: folder domains.d/swiss/"
# row <label> <provider> <loc> <secret yes|no> <expect: alias|separate-pia|separate-wg|invalid> <warn shadow y|n> <warn alias-only y|n>
row() {
  local label=$1 prov=$2 loc=$3 sec=$4 want=$5 wshadow=$6 walias=$7 envs=() dcn
  reset; folder swiss; [ "$sec" = yes ] && secret swiss 10.9.1.2 198.51.100.11
  case $prov in pia) ;; dip) envs+=(DIP_FILE="$T/dip") ;; wg) envs+=(TUNNEL=wireguard WG_CONF="$T/wg.conf") ;; esac
  [ -z "$loc" ] || envs+=(LOC="$loc")
  up "${envs[@]}"
  case $want in
    invalid)
      expect "$label: invalid Default exit configuration, exit 2" 2 "$rc"
      has "$label: says LOC is missing" 'LOC \(PIA region id\) not set' "$out"
      expect "$label: nothing published" "" "$exits" ;;
    alias)
      expect "$label: starts" 0 "$rc"
      expect "$label: the Default exit owns the folder (alias recorded, no second Tunnel)" \
        "default wg0 $(sed -n 's/^PEER_ADDRESS=//p' "$T/tun/peer.env") alias=$loc" "$exits"
      expect "$label: no Tunnel directory for the folder" "no" "$([ -e "$T/tun/exit/swiss" ] && echo yes || echo no)" ;;
    separate-*)
      expect "$label: starts" 0 "$rc"
      expect "$label: Default exit has no alias; the folder is its own Exit wg1" \
        "default wg0 $(sed -n 's/^PEER_ADDRESS=//p' "$T/tun/peer.env")
exit swiss wg1 101 $(sed -n 's/^PEER_ADDRESS=//p' "$T/tun/exit/swiss/peer.env")" "$exits"
      if [ "$want" = separate-wg ]; then expect "$label: that Exit is the WireGuard server" 198.51.100.11 "$(cn exit/swiss)"
      else hasnt "$label: that Exit is a PIA region server, not WireGuard" '^198\.' "$(cn exit/swiss)"; fi ;;
  esac
  if [ "$want" != invalid ]; then
    case $prov in dip) dcn=Server-99001-0a ;; wg) dcn=198.51.100.10 ;; *) dcn="" ;; esac
    [ -z "$dcn" ] || expect "$label: the Default exit's server is not chosen by LOC" "$dcn" "$(cn .)"
  fi
  [ "$rc" = 0 ] || return 0
  if [ "$wshadow" = y ]; then has "$label: warns about the shadowed secret" "secrets/wg_conf.swiss is not used as an Exit" "$out"
  else hasnt "$label: no shadowed-secret warning" 'is not used as an Exit' "$out"; fi
  if [ "$walias" = y ]; then has "$label: warns that LOC only reserves the folder" "LOC=swiss does not choose the Default exit's server.*only reserves the folder domains.d/swiss/" "$out"
  else hasnt "$label: no alias-only warning" 'does not choose the Default exit' "$out"; fi
  if [ "$wshadow$walias" != nn ]; then has "$label: warning says how to get an independent Exit" 'Next:.*(remove LOC|unset LOC)' "$out"; fi
}
#   label                 provider LOC       secret  result         shadow alias-only
row "PIA regional, LOC, no secret"    pia swiss   no  alias          n n
row "PIA regional, LOC, secret"       pia swiss   yes alias          y n
row "PIA regional, no LOC, no secret" pia ""      no  invalid        n n
row "PIA regional, no LOC, secret"    pia ""      yes invalid        n n
row "PIA dedicated, LOC, no secret"   dip swiss   no  alias          n y
row "PIA dedicated, LOC, secret"      dip swiss   yes alias          y y
row "PIA dedicated, no LOC, no secret" dip ""     no  separate-pia   n n
row "PIA dedicated, no LOC, secret"   dip ""      yes separate-wg    n n
row "WireGuard, LOC, no secret"       wg  swiss   no  alias          n y
row "WireGuard, LOC, secret"          wg  swiss   yes alias          y y
row "WireGuard, no LOC, no secret"    wg  ""      no  separate-pia   n n
row "WireGuard, no LOC, secret"       wg  ""      yes separate-wg    n n

echo "startup matrix: another LOC leaves the folder independent"
reset; folder swiss; up LOC=philippines
expect "PIA regional, LOC=philippines: swiss is a separate PIA Exit" "exit swiss wg1 101 $(addr exit/swiss)" "$(sed -n 2p <<<"$exits")"
expect "and the Default exit holds LOC's alias" "default wg0 $(addr .) alias=philippines" "$(sed -n 1p <<<"$exits")"
reset; folder swiss; secret swiss 10.9.1.2 198.51.100.11; up TUNNEL=wireguard WG_CONF="$T/wg.conf" LOC=philippines
expect "WireGuard, LOC=philippines, secret: swiss is the WireGuard Exit" "exit swiss wg1 101 10.9.1.2" "$(sed -n 2p <<<"$exits")"
hasnt "no shadowed-secret warning for another LOC" 'is not used as an Exit' "$out"
reset; folder swiss; up DIP_FILE="$T/dip" LOC=philippines
expect "dedicated IP, LOC=philippines: swiss separate" "exit swiss wg1 101 $(addr exit/swiss)" "$(sed -n 2p <<<"$exits")"
reset; folder swiss; up TUNNEL=wireguard WG_CONF="$T/wg.conf" LOC=Swiss
expect "LOC that is no valid folder name reserves nothing: swiss separate" "exit swiss wg1 101 $(addr exit/swiss)" "$(sed -n 2p <<<"$exits")"
has "and the operator is told LOC has no effect" 'no valid folder name.*no effect' "$out"
expect "no alias recorded" "default wg0 10.9.0.2" "$(sed -n 1p <<<"$exits")"

echo "startup: credentials, retries, failure"
reset; folder swiss; up TUNNEL=wireguard WG_CONF="$T/wg.conf" USER_FILE=/nonexistent
expect "separate PIA Exit still needs PIA credentials: exit 2" 2 "$rc"
has "says so" 'PIA credentials not readable' "$out"
expect "nothing published after a failed start" "" "$exits"
reset; folder swiss; up TUNNEL=wireguard WG_CONF="$T/wg.conf" LOC=swiss USER_FILE=/nonexistent
expect "alias folder needs no PIA credentials of its own" 0 "$rc"
reset; folder swiss; up LOC=philippines FAKE_ADDKEY_DOWN="$(head -n1 test/fixtures/pia/serverlist.v6 | jq -r '.regions[]|select(.id=="philippines").servers.wg[].cn' | paste -sd' ')"
expect "Default exit unreachable: exit 5, nothing published" "5 " "$rc $exits"
reset; folder swiss nl_amsterdam; secret swiss 10.9.1.2 198.51.100.11
up TUNNEL=wireguard WG_CONF="$T/wg.conf" FAKE_ADDKEY_DOWN="$(head -n1 test/fixtures/pia/serverlist.v6 | jq -r '.regions[]|select(.id=="nl_amsterdam").servers.wg[].cn' | paste -sd' ')"
expect "an Exit failing part-way publishes no partial list" "5 " "$rc $exits"

echo "startup: mixed Providers and ordering"
reset; folder zeta alpha a-b a_b a1 nl_amsterdam
secret zeta 10.9.2.1 198.51.100.21; secret alpha 10.9.2.2 198.51.100.22; secret a-b 10.9.2.3 198.51.100.23
secret a_b 10.9.2.4 198.51.100.24; secret a1 10.9.2.5 198.51.100.25
up TUNNEL=wireguard WG_CONF="$T/wg.conf" LOC=alpha
expect "mixed start succeeds" 0 "$rc"
expect "records: Default exit first, then the others in byte order of name, numbered wg1.." "default wg0 10.9.0.2 alias=alpha
exit a-b wg1 101 10.9.2.3
exit a1 wg2 102 10.9.2.5
exit a_b wg3 103 10.9.2.4
exit nl_amsterdam wg4 104 $(addr exit/nl_amsterdam)
exit zeta wg5 105 10.9.2.1" "$exits"
expect "PIA Exit among WireGuard Exits is a PIA server" "yes" "$(case "$(cn exit/nl_amsterdam)" in Server-*) echo yes ;; esac)"
expect "WireGuard Exit among them keeps its own server" 198.51.100.21 "$(cn exit/zeta)"
expect "records file is readable by Smart DNS and the Probe" 644 "$(stat -c %a "$T/tun/exits")"
reset; up TUNNEL=wireguard WG_CONF="$T/wg.conf"
expect "Default-only setup works and is published" "default wg0 10.9.0.2" "$exits"
reset; up LOC=philippines
expect "Default-only PIA setup: alias recorded even with no folder (a folder added by reload can use it)" \
  "default wg0 $(addr .) alias=philippines" "$exits"
for badaddr in 127.0.0.1 0.0.0.0 224.0.0.1 010.9.0.2; do
  reset; wgconf "$T/wg.conf.bad" "$badaddr" 198.51.100.10; up TUNNEL=wireguard WG_CONF="$T/wg.conf.bad"
  expect "producer refuses tunnel address $badaddr: exit 2, nothing published" "2 " "$rc $exits"
  has "and says which" 'no valid unicast tunnel address' "$out"
done
reset; folder swiss; secret swiss 127.0.0.1 198.51.100.11; up TUNNEL=wireguard WG_CONF="$T/wg.conf"
expect "producer refuses an Exit's loopback address: exit 2, nothing published" "2 " "$rc $exits"
has "and names the Exit" 'Exit swiss: no valid unicast tunnel address' "$out"
reset; mkdir -p "$T/domains/Bad Name"; up TUNNEL=wireguard WG_CONF="$T/wg.conf"
expect "invalid folder name: exit 2, nothing published" "2 " "$rc $exits"

# --- 2. Smart DNS: startup and reload from those records --------------------------------------------------------
if [ -n "$LUA_CMD" ]; then
echo "Smart DNS from the published records"
# For every matrix row that started: the folder's names go where the identity says.
dns_row() {   # dns_row <label> <env...> -- <expected via of swiss.test>
  local label=$1 want envs=() withsecret=""; shift
  while [ "$1" != -- ]; do if [ "$1" = SECRET ]; then withsecret=1; else envs+=("$1"); fi; shift; done; shift; want=$1
  reset; folder swiss; echo top.test > "$T/domains/top.lst"
  [ -z "$withsecret" ] || secret swiss 10.9.1.2 198.51.100.11
  up "${envs[@]}"
  [ "$rc" = 0 ] || { bad "$label: tunnel up" "rc=$rc $out"; return; }
  dns
  expect "$label: top-level list on the Default exit" 1 "$(via top.test)"
  if [ "$want" = ADDR ]; then want=$(sed -n 's/^exit swiss .* //p' "$T/tun/exits"); fi
  expect "$label: swiss names" "$want" "$(via swiss.test)"
}
dns_row "PIA regional, LOC, secret"   LOC=swiss SECRET -- 1
dns_row "dedicated IP, LOC"           DIP_FILE="$T/dip" LOC=swiss -- 1
dns_row "dedicated IP, LOC, secret"   DIP_FILE="$T/dip" LOC=swiss SECRET -- 1
dns_row "WireGuard, LOC, secret"      TUNNEL=wireguard WG_CONF="$T/wg.conf" LOC=swiss SECRET -- 1
dns_row "WireGuard, no LOC"           TUNNEL=wireguard WG_CONF="$T/wg.conf" -- ADDR
dns_row "WireGuard, no LOC, secret"   TUNNEL=wireguard WG_CONF="$T/wg.conf" SECRET -- ADDR
dns_row "dedicated IP, no LOC"        DIP_FILE="$T/dip" -- ADDR
dns_row "LOC not swiss"               LOC=philippines -- ADDR

echo "reload"
reset; echo top.test > "$T/domains/top.lst"; up LOC=swiss
expect "startup without any folder: alias kept for later" "default wg0 $(addr .) alias=swiss" "$exits"
dns "sh mkdir -p $T/domains/swiss && echo swiss.test > $T/domains/swiss/a.lst" reload \
    "sh echo gone.test > $T/domains/swiss/b.lst" reload
expect "alias folder added while running: names use the running Default exit, no restart" 1 "$(via swiss.test)"
expect "and the second reload follows" 1 "$(via gone.test)"
hasnt "no warning asks for a restart" "no Exit 'swiss' is running" "$dout"
dns "sh mkdir -p $T/domains/other && echo other.test > $T/domains/other/a.lst" reload
expect "independent new folder while running is skipped (needs a restart, ADR-0006)" "" "$(via other.test)"
has "with the existing warning" "no Exit 'other' is running: its lists are skipped until a restart" "$dout"
dns "sh rm -rf $T/domains/swiss" reload
expect "alias folder removed: its names are unlisted" "" "$(via swiss.test)"
expect "top-level names unaffected" 1 "$(via top.test)"

reset; folder swiss; up TUNNEL=wireguard WG_CONF="$T/wg.conf"
sw=$(sed -n 's/^exit swiss .* //p' "$T/tun/exits")
dns "sh echo x.test > $T/domains/swiss/new.lst" reload
expect "independent Exit's new list on reload keeps its Exit" "$sw" "$(via x.test)"
dns "sh rm -rf $T/domains/swiss" reload "sh mkdir -p $T/domains/swiss && echo back.test > $T/domains/swiss/b.lst" reload
expect "removed and re-added independent folder: same Exit, still running" "$sw" "$(via back.test)"
echo "  (LOC=swiss is exported to Smart DNS in these runs and ignored: a restart without LOC makes swiss an Exit)"

echo "ties and specificity between Exits"
# (the fake PIA knows no regions a and b, so the records are written by hand, in the format tunnel.sh up writes)
reset
printf 'default wg0 10.9.0.2 alias=zeta\nexit a wg1 101 10.9.1.1\nexit b wg2 102 10.9.1.2\n' > "$T/tun/exits"
rm -rf "$T/domains"; mkdir -p "$T/domains/a" "$T/domains/b" "$T/domains/zeta"
printf 'tied.test\nonly-a.test\nexample.test\n' > "$T/domains/a/l.lst"
printf 'tied.test\nonly-b.test\nvideo.example.test\n' > "$T/domains/b/l.lst"
printf 'tied.test\nwins.test\n' > "$T/domains/zeta/l.lst"
printf 'wins.test\n' > "$T/domains/top.lst"
dns
expect "name on the alias folder and two Exits: the Default exit" 1 "$(via tied.test)"
has "warns about the Exit it did not use" 'tied.test is listed for the Default exit and Exit a: the Default exit used' "$dout"
has "and about the tie between two Exits" 'tied.test is listed for the Default exit and Exit b' "$dout"
expect "top-level and alias folder: Default exit" 1 "$(via wins.test)"
printf 'tied2.test\n' > "$T/domains/a/m.lst"; printf 'tied2.test\n' > "$T/domains/b/m.lst"
dns
expect "tie between two non-default Exits: the alphabetically first" 10.9.1.1 "$(via tied2.test)"
has "with a warning naming both" 'tied2.test is listed for Exit a and Exit b: Exit a used' "$dout"
expect "names on one Exit keep it" 10.9.1.2 "$(via only-b.test)"
expect "a more specific name on another Exit keeps its own Exit" 10.9.1.2 "$(via video.example.test)"
expect "and the shorter name its Exit" 10.9.1.1 "$(via example.test)"

echo "missing or malformed records: no silent redirect, no fallback"
printf 'default wg0 10.9.0.2 alias=swiss\nexit a wg1 101 10.9.1.1\n' > "$T/tun/exits"   # a good file, for contrast
rm -rf "$T/domains"; mkdir -p "$T/domains/swiss" "$T/domains/a"
echo top.test > "$T/domains/top.lst"; echo s.test > "$T/domains/swiss/l.lst"; echo a.test > "$T/domains/a/l.lst"
dns
expect "good records: alias folder" 1 "$(via s.test)"
expect "good records: Exit folder" 10.9.1.1 "$(via a.test)"
broken() {   # broken <label> <file content, printf format>
  printf "$2" > "$T/tun/exits"; dns reload
  expect "$1: top-level lists still use the Default exit" 1 "$(via top.test)"
  expect "$1: alias folder is not guessed (LOC=swiss is ignored)" "" "$(via s.test)"
  expect "$1: Exit folder not forwarded" "" "$(via a.test)"
  has "$1: warns it cannot trust the list" 'cannot trust the list of running Exits' "$dout"
}
rm -f "$T/tun/exits"; dns reload
expect "no list at all: top-level lists work" 1 "$(via top.test)"
expect "no list at all: alias folder not guessed from LOC" "" "$(via s.test)"
expect "no list at all: Exit folder skipped" "" "$(via a.test)"
has "no list at all: says no Exit is running" "no Exit 'swiss' is running" "$dout"
broken "empty list" ''
broken "old format (no Default record)" 'a wg1 101 10.9.1.1\n'
broken "Default record missing" 'exit a wg1 101 10.9.1.1\n'
broken "garbage line" 'default wg0 10.9.0.2 alias=swiss\nexit a wg1 101 10.9.1.1\nnonsense\n'
broken "bad address" 'default wg0 10.9.0.2 alias=swiss\nexit a wg1 101 10.9.1.300\n'
broken "wildcard address (binds to no Exit)" 'default wg0 10.9.0.2\nexit a wg1 101 0.0.0.0\n'
broken "loopback address" 'default wg0 10.9.0.2\nexit a wg1 101 127.0.0.1\n'
broken "multicast address" 'default wg0 10.9.0.2\nexit a wg1 101 224.0.0.1\n'
broken "leading-zero address" 'default wg0 10.9.0.2 alias=swiss\nexit a wg1 101 10.9.01.1\n'
broken "missing field" 'default wg0 10.9.0.2 alias=swiss\nexit a wg1 10.9.1.1\n'
broken "duplicate Exit name" 'default wg0 10.9.0.2\nexit a wg1 101 10.9.1.1\nexit a wg2 102 10.9.1.2\n'
broken "Exit named like the alias" 'default wg0 10.9.0.2 alias=swiss\nexit a wg1 101 10.9.1.1\nexit swiss wg2 102 10.9.1.2\n'
broken "out of order" 'default wg0 10.9.0.2\nexit b wg1 101 10.9.1.2\nexit a wg2 102 10.9.1.1\n'
broken "shared tunnel address" 'default wg0 10.9.0.2\nexit a wg1 101 10.9.0.2\n'
broken "Exits sharing an address" 'default wg0 10.9.0.2\nexit a wg1 101 10.9.1.1\nexit b wg2 102 10.9.1.1\n'
broken "shared interface" 'default wg0 10.9.0.2\nexit a wg1 101 10.9.1.1\nexit b wg1 102 10.9.1.2\n'
broken "CRLF line ends" 'default wg0 10.9.0.2 alias=swiss\r\nexit a wg1 101 10.9.1.1\r\n'
broken "second Default record" 'default wg0 10.9.0.2\ndefault wg0 10.9.0.3\n'
# a folder whose Exit is not in a good list must not reach nginx; the list repaired is picked up by the next reload
printf 'default wg0 10.9.0.2 alias=swiss\nexit a wg1 101 10.9.1.1\n' > "$T/tun/exits"; dns reload
expect "repaired list: alias folder again" 1 "$(via s.test)"
expect "repaired list: Exit folder again" 10.9.1.1 "$(via a.test)"
fi

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
