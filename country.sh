#!/bin/bash
# Default exit country check (exit-health/02, opt-in with EXPECTED_COUNTRY): compares the country the Default exit's
# traffic appears from (Cloudflare's trace loc= through the Default exit's interface) with the expected two-letter
# code, once at startup and then every 6 h. Observational only: it never changes health, the Probe, the Tunnel or
# the container's life (ADR-0002). supervisor.sh starts it in its own process, outside the list it waits on, so its
# end or failure stops nothing.
#   country.sh watch   -> the loop; exits 0 at once when EXPECTED_COUNTRY is unset or not two letters
# Messages name the setting and the two codes, never a secret. Each says what it means, its impact and the next step.
EXITS=${COUNTRY_EXITS:-/run/tunnel/exits}   # (overridable only for tests)
INTERVAL=21600                              # 6 h
diag() { echo "$1 [Country] ${*:2}" >&2; }

# expected: the expected code in upper case. Returns 1 when EXPECTED_COUNTRY is unset or empty, 2 when it is not
# two ASCII letters (case does not matter).
expected() {
  local want=${EXPECTED_COUNTRY:-}
  [ -n "$want" ] || return 1
  [[ $want =~ ^[A-Za-z]{2}$ ]] || return 2
  echo "${want^^}"
}

# observe: the Default exit's country code on stdout. Otherwise the reason on stdout and return 1. Cloudflare answers
# XX when it does not know the country, which counts as no observation, as does a missing or malformed loc=.
observe() {
  local def trace loc
  def=$(awk 'NR == 1 && $1 == "default" { print $2; exit }' "$EXITS" 2>/dev/null)
  [[ $def =~ ^wg[0-9]+$ ]] || { echo "no Default exit interface in $EXITS"; return 1; }
  trace=$(curl -s --max-time 5 --interface "$def" https://1.1.1.1/cdn-cgi/trace 2>/dev/null) \
    || { echo "no answer through $def within 5 s"; return 1; }
  loc=$(sed -n 's/^loc=//p' <<<"$trace" | head -n1)
  [[ $loc =~ ^[A-Z]{2}$ && $loc != XX ]] || { echo "the trace answer has no country (loc=)"; return 1; }
  echo "$loc"
}

# watch: one observation, then one every INTERVAL. Logging: the first observation always; every mismatch (the
# expectation is still unmet, so each 6 h says so); the first unobserved answer in a row, with later ones silent; and
# INFO when a match returns after a mismatch or an unobserved answer. An unobserved answer is never a mismatch.
watch() {
  local want act why="" state last="" rc
  want=$(expected); rc=$?
  if [ "$rc" = 1 ]; then return 0; fi
  if [ "$rc" = 2 ]; then
    diag WARN "EXPECTED_COUNTRY is not a two-letter country code, so the Default exit country is not checked. Impact: none on health or routing. Next: set a code such as DE, or remove the setting, then restart."
    return 0
  fi
  while :; do
    if act=$(observe); then
      if [ "$act" = "$want" ]; then state=match; else state=mismatch; fi
    else
      state=unobserved; why=$act
    fi
    case $state in
      match)
        if [ -z "$last" ]; then diag INFO "Default exit country $act matches EXPECTED_COUNTRY $want. Impact: none. Next: none."
        elif [ "$last" != match ]; then diag INFO "Default exit country $act matches EXPECTED_COUNTRY $want again (was $last)."
        fi ;;
      mismatch)
        diag WARN "Default exit country is $act but EXPECTED_COUNTRY is $want. Impact: none on health or routing; names on the Default exit's lists are reached from $act. Next: check LOC (or TUNNEL and wg_conf) and the Exit IP in docker exec sniexit status; then correct either setting. Some PIA regions are virtual locations." ;;
      unobserved)
        [ "$last" = unobserved ] || diag WARN "Default exit country could not be observed ($why); EXPECTED_COUNTRY $want is not compared. Impact: none on health or routing. Next: docker exec sniexit status (exit_ip=); the check runs again in 6 h." ;;
    esac
    last=$state
    sleep "$INTERVAL" || return 0
  done
}

case "${1:-}" in
  watch) watch ;;
  *) echo "usage: country.sh watch" >&2; exit 2 ;;
esac
