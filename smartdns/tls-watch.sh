#!/bin/bash
# TLS certificate watch (encrypted-dns/02): adopt a renewed certificate and key for new DNS over TLS connections
# without restarting the container. Started by supervisor.sh only when DNS over TLS is on. DOT_SRC_CERT and
# DOT_SRC_KEY are the operator's files (TLS_CERT, TLS_KEY); dnsdist serves a staged copy (tls-lib.sh), which this
# watch replaces and then tells dnsdist to reload (reload.tls.sniexit.local -> reloadAllCertificates()). Existing
# connections and all plain DNS carry on untouched; only connections made after the reload see the new certificate.
#   - Every poll takes a cheap snapshot: the SHA-256 of the two files' content (read through symlinks, so certbot-style
#     live/ links work; "-" for an unreadable file). Idle polls only read; nothing is logged, written or requested
#     while the snapshot equals the one that is active.
#   - What is "active" is what was staged and acknowledged, never a fresh read of the operator's files: the baseline is
#     the staged copy dnsdist loaded at start (so a renewal that lands between startup's copy and this watch's first
#     poll is seen as a change), and after a reload the staged copy's own fingerprint is acknowledged (so a file that
#     changed while it was being copied is not mistaken for the copy).
#   - A change counts once it is stable (the same for two polls), so a renewal that replaces the certificate and the key
#     one after the other is judged as a pair, not half way.
#   - A stable change is checked first (tls_pair_problem: readable, a certificate, a key, belonging together) and
#     staged. A bad pair is never given to dnsdist: the working pair stays active, one WARN names the problem (never any
#     key data, only file names and the kind of problem), and nothing more is logged or retried until the files change
#     again; correcting them is such a change and is adopted without any further step.
#   - If dnsdist refuses the reload (SERVFAIL, or no answer) the staged pair is kept and the request is repeated every
#     RETRY seconds; one WARN for the outage, one INFO on recovery. An unanswered request leaves dnsdist's state
#     unknown (it may have loaded the pair and the answer been lost), so it is repeated even if the files meanwhile
#     went back to the pair that was active before: staged, acknowledged and served always end up the same.
#   - A failure to stage that is not the files' fault (no space, no permission to write the staging directory, a read
#     that failed although the files are readable) is retried every RETRY seconds even if the input is unchanged and
#     valid; one WARN, one INFO on recovery. Only a problem in the files themselves is final until they change.
set -u
export LC_ALL=C
CERT=${DOT_SRC_CERT:?} KEY=${DOT_SRC_KEY:?}
POLL=2           # seconds between snapshots
RETRY=5          # seconds between attempts after a failure that is not the files' fault
log() { echo "$1 [DoT] ${*:2}" >&2; }
# shellcheck source=smartdns/tls-lib.sh
. "${TLS_LIB:-/usr/local/lib/sniexit/tls-lib.sh}" || { log ERROR "cannot load ${TLS_LIB:-/usr/local/lib/sniexit/tls-lib.sh}; certificate renewals will not be adopted. Next: update the image."; exit 1; }

reload_request() {
  local out
  out=$(dig +time=2 +tries=1 @127.0.0.1 -p 5300 reload.tls.sniexit.local A 2>&1) || return 1
  grep -q 'status: NOERROR' <<<"$out" && grep -q '127\.0\.0\.7$' <<<"$out"
}
describe_problem() {
  case $1 in
    unreadable) echo "$CERT or $KEY is missing or not readable" ;;
    not-certificate) echo "$CERT is not a PEM certificate" ;;
    not-key) echo "$KEY is not a usable PEM private key (encrypted keys are not supported)" ;;
    mismatch) echo "the key $KEY does not belong to the certificate $CERT" ;;
  esac
}

loaded=$(tls_fingerprint "$TLS_STAGE/current/cert.pem" "$TLS_STAGE/current/key.pem")   # what dnsdist loaded at start
cur=$loaded               # what the staged "current" holds
dirty=''                  # a reload was requested and not acknowledged: what dnsdist serves is unknown
candidate=$(tls_fingerprint "$CERT" "$KEY")
rejected=''               # the source fingerprint already warned about
stage_failing='' failing='' stage_next=0 next_try=0
log INFO "watching $CERT and $KEY for a renewed certificate (polling every ${POLL} s)"
while sleep "$POLL"; do
  now=$(tls_fingerprint "$CERT" "$KEY")
  if [ "$now" != "$candidate" ]; then candidate=$now; continue; fi   # still moving: wait until it rests
  if [ "$now" = "$loaded" ] && [ "$now" = "$cur" ] && [ -z "$dirty" ]; then rejected=''; continue; fi   # idle
  if [ "$now" != "$cur" ] && [ "$now" != "$rejected" ] && [ "$SECONDS" -ge "$stage_next" ]; then
    if tls_stage "$CERT" "$KEY"; then
      cur=$TLS_STAGED
      [ -z "$stage_failing" ] || log INFO "the certificate and key could be staged again"
      stage_failing=''
    elif [ "$TLS_PROBLEM" = stage ] || { [ "$TLS_PROBLEM" = unreadable ] && [[ $now != *-* ]]; }; then
      stage_next=$((SECONDS + RETRY))   # not the files' fault (they read fine, or the staging area failed): try again
      if [ -z "$stage_failing" ]; then
        stage_failing=1
        log WARN "the replaced DNS over TLS certificate and key could not be staged for dnsdist (no space or permission in $TLS_STAGE?). Impact: none yet; dnsdist keeps serving the previous pair. Next: free space or fix $TLS_STAGE; retrying every ${RETRY} s."
      fi
    else
      rejected=$now
      log WARN "the replaced DNS over TLS certificate and key were not adopted: $(describe_problem "$TLS_PROBLEM"). Impact: none yet; dnsdist keeps serving the previous pair, which expires on its date. Next: fix or restore the files; they are checked again as soon as they change."
    fi
  fi
  if { [ "$cur" != "$loaded" ] || [ -n "$dirty" ]; } && [ "$SECONDS" -ge "$next_try" ]; then
    dirty=1
    if reload_request; then
      [ -z "$failing" ] || log INFO "dnsdist reloaded the certificate again"
      if [ "$cur" != "$loaded" ]; then
        log INFO "adopted the renewed DNS over TLS certificate for new connections (serial $(openssl x509 -in "$TLS_STAGE/current/cert.pem" -noout -serial </dev/null 2>/dev/null | cut -d= -f2), expires $(openssl x509 -in "$TLS_STAGE/current/cert.pem" -noout -enddate </dev/null 2>/dev/null | cut -d= -f2))"
      fi
      loaded=$cur dirty='' failing=''
    else
      next_try=$((SECONDS + RETRY))
      if [ -z "$failing" ]; then
        failing=1
        log WARN "dnsdist did not accept the certificate reload; the previous pair stays active and the request is repeated every ${RETRY} s. Next: read the [smartdns] lines above."
      fi
    fi
  fi
done
