#!/bin/bash
# shellcheck disable=SC2034  # TLS_PROBLEM is read by the scripts that source this file
# Shared by supervisor.sh (startup check) and tls-watch.sh (renewals): is this certificate and key a usable pair?
# tls_pair_problem <cert> <key>: status 0 for a usable pair; otherwise the problem is in $TLS_PROBLEM, one of
# unreadable, not-certificate, not-key, mismatch. Never prints anything: openssl's output may mention key material,
# so it is silenced and only the names above leave this function.
tls_pair_problem() {
  TLS_PROBLEM=''
  local f
  for f in "$1" "$2"; do
    if [ ! -f "$f" ] || [ ! -r "$f" ]; then TLS_PROBLEM=unreadable; return 1; fi
  done
  openssl x509 -in "$1" -noout </dev/null >/dev/null 2>&1 || { TLS_PROBLEM=not-certificate; return 1; }
  openssl pkey -in "$2" -noout -passin pass: </dev/null >/dev/null 2>&1 || { TLS_PROBLEM=not-key; return 1; }
  if [ "$(openssl x509 -in "$1" -noout -pubkey </dev/null 2>/dev/null)" != "$(openssl pkey -in "$2" -pubout -passin pass: </dev/null 2>/dev/null)" ]; then
    TLS_PROBLEM=mismatch; return 1
  fi
}

# tls_fingerprint <cert> <key>: one line per file, the SHA-256 of its content (read through symlinks), "-" for a file
# that cannot be read. Equal output means equal bytes, whatever the timestamps.
tls_fingerprint() {
  local f h
  for f in "$1" "$2"; do h=$(sha256sum -- "$f" 2>/dev/null) && echo "${h:0:64}" || echo -; done
}

# tls_stage <cert> <key>: publish a copy of the pair for dnsdist, which runs as its own user and rereads the files at
# every certificate reload, so it can neither read a mode 600 secret of root nor be handed the two files half
# replaced. The copy is made into a new generation directory, checked there (the bytes dnsdist will read, not the
# source that may change meanwhile) and only then made current by one atomic rename of the symlink
# $TLS_STAGE/current. dnsdist's paths are $TLS_STAGE/current/cert.pem and key.pem. $TLS_STAGE is root's and outside
# /run/sniexit, which dnsdist can write: dnsdist gets read access (group dnsdist, mode 750 / 640) and can change
# nothing. Status 0 on success, with the fingerprint of the bytes that were staged in $TLS_STAGED (the caller
# acknowledges that, not what it saw before the copy); otherwise the problem is in $TLS_PROBLEM (as above, or "stage"
# when the copy could not be made or published, which may be transient). Keeps the previous generation and removes
# older ones.
TLS_STAGE=${TLS_STAGE:-/run/sniexit-tls}
tls_stage() {
  local gen old old_dir
  TLS_PROBLEM='' TLS_STAGED=''
  mkdir -p "$TLS_STAGE" || { TLS_PROBLEM=stage; return 1; }
  gen=$(mktemp -d "$TLS_STAGE/gen.XXXXXX") || { TLS_PROBLEM=stage; return 1; }
  if ! { (umask 077; cat -- "$1" > "$gen/cert.pem" && cat -- "$2" > "$gen/key.pem") 2>/dev/null; }; then
    rm -rf "$gen"; TLS_PROBLEM=unreadable; return 1
  fi
  if ! tls_pair_problem "$gen/cert.pem" "$gen/key.pem"; then rm -rf "$gen"; return 1; fi
  if id dnsdist >/dev/null 2>&1; then
    chgrp dnsdist "$TLS_STAGE" "$gen" "$gen/cert.pem" "$gen/key.pem" || { rm -rf "$gen"; TLS_PROBLEM=stage; return 1; }
  fi
  chmod 750 "$TLS_STAGE" "$gen" && chmod 640 "$gen/cert.pem" "$gen/key.pem" || { rm -rf "$gen"; TLS_PROBLEM=stage; return 1; }
  TLS_STAGED=$(tls_fingerprint "$gen/cert.pem" "$gen/key.pem")
  old=$(readlink "$TLS_STAGE/current" 2>/dev/null)
  ln -s "${gen##*/}" "$TLS_STAGE/current.new" && mv -T "$TLS_STAGE/current.new" "$TLS_STAGE/current" \
    || { rm -rf "$gen" "$TLS_STAGE/current.new"; TLS_PROBLEM=stage; TLS_STAGED=''; return 1; }
  for old_dir in "$TLS_STAGE"/gen.*; do
    [ "${old_dir##*/}" = "${gen##*/}" ] || [ "${old_dir##*/}" = "$old" ] || rm -rf "$old_dir"
  done
}
