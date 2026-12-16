#!/bin/bash
# Allowed clients (see GLOSSARY.md): turn ALLOWED_CLIENTS (IPv4, CIDR or DynDNS name; comma/space separated) into
# the address files Smart DNS applies (dnsdist and the SNI proxy) and, when the Egress policy is active, its firewall
# list (`egress.sh clients`), so strangers are dropped before they reach a service. 127.0.0.0/8 is always allowed
# (probes, reload queries).
#   allowed-clients.sh init  - literal addresses only (before dnsdist runs; names are resolved by `loop`). Refuses
#                              ranges wider than /8 (e.g. 0.0.0.0/0: an open resolver and proxy for the whole
#                              internet) unless ALLOW_OPEN_ACCESS=1.
#   allowed-clients.sh loop  - resolve names through our own dnsdist every ALLOWED_CLIENTS_REFRESH seconds (900),
#                              or within 5 s of a reload.acl.sniexit.local query. A failed lookup keeps the last
#                              known address. Every 5 s it also reloads nginx when dnsdist has written a new Domain
#                              list map (after reload.domainlist.sniexit.local).
# Each consumer of the list (dnsdist, the Egress policy, nginx) is brought up to date on its own: the Egress policy and
# nginx are applied from the current files, and a consumer that failed is retried every 5 s until it accepts them,
# even when the addresses no longer change. A newer change replaces a pending one. Every consumer starts out of date
# (init forgets what a previous run applied), so a restart with unchanged files applies the list again. Each failure
# is logged once, with what to do, and so is the recovery.
set -u
DIR=/run/sniexit
ACL=$DIR/allowed-clients.acl        # read by dnsdist (applied when its content changes)
NGINX_ACL=$DIR/allowed-clients.nginx  # included by nginx (reloaded here when it changes)
NGINX_ACL_GEN=$DIR/allowed-clients.generation  # its marker, which nginx's loopback check answers once it has loaded it
LAST=$DIR/dyndns-last-known         # "name ip" lines
FLAG=$DIR/refresh-requested         # created by dnsdist on reload.acl.sniexit.local
MAP=$DIR/domains.nginx              # Domain list map, written by dnsdist; MAP.applied is what nginx has loaded
REFRESH=${ALLOWED_CLIENTS_REFRESH:-900}
log() { echo "[allowed-clients] $*"; }

entries() { tr ', ' '\n\n' <<<"${ALLOWED_CLIENTS:-}" | grep -v '^$'; }
is_address() { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; }
last_known() { awk -v n="$1" '$1 == n { print $2 }' "$LAST" 2>/dev/null | tail -1; }
remember() { { grep -v "^$1 " "$LAST" 2>/dev/null; echo "$1 $2"; } > "$LAST.tmp"; mv "$LAST.tmp" "$LAST"; }
resolve() { dig +short +time=3 +tries=2 @127.0.0.1 -p 5300 "$1" A 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1; }

# nginx_reload: `nginx -s reload` only signals the master, which keeps the old configuration if the new one is
# rejected, so the configuration is tested first. Fails (status 1) if nginx is not running or did not accept it.
# A rejection or a failed reload is logged once per distinct error, with what to do; recovery is logged too.
NGINX_ERR=''
NGINX_RELOAD_ERR=''
nginx_reload() {
  local out rc
  if [ ! -s "$DIR/nginx.pid" ]; then
    out="nginx is not running"
  elif ! nginx -t -c /etc/nginx/sniexit.conf >"$DIR/nginx-test.log" 2>&1; then
    local err; err=$(grep -m1 -E 'emerg|error' "$DIR/nginx-test.log")
    err=${err:-see nginx -t}
    if [ "$err" != "$NGINX_ERR" ]; then
      NGINX_ERR=$err
      log "WARN: nginx rejects its configuration, so changes are not applied ($err)." \
          "Next: check the affected file with docker exec sniexit nginx -t -c /etc/nginx/sniexit.conf."
    fi
    return 1
  else
    [ -z "$NGINX_ERR" ] || { log "nginx accepts its configuration again"; NGINX_ERR=''; }
    out=$(nginx -c /etc/nginx/sniexit.conf -s reload 2>&1); rc=$?
    if [ "$rc" = 0 ]; then
      [ -z "$NGINX_RELOAD_ERR" ] || { log "nginx reload works again"; NGINX_RELOAD_ERR=''; }
      return 0
    fi
    out=$(tr '\n' ' ' <<<"$out" | sed 's/ *$//')
    out=${out:-no output, exit status $rc}
  fi
  if [ "$out" != "$NGINX_RELOAD_ERR" ]; then
    NGINX_RELOAD_ERR=$out
    log "WARN: nginx reload failed ($out)." "Next: check nginx errors in docker logs sniexit."
  fi
  return 1
}

# map_loaded <map file>: has the running nginx loaded exactly this map? The map's first line is a marker; nginx's
# loopback-only generation check (nginx.conf, answered locally) says "generation" only if its map contains it. A
# reload is asynchronous, so ask for a few seconds.
map_loaded() {
  local host
  host=$(sed -n '1s/^\([^ ]*\) generation;$/\1/p' "$1")
  [ -n "$host" ] || return 1
  for _ in 1 2 3 4 5 6; do
    [ "$(curl -s --noproxy '*' --max-time 0.3 -H "Host: $host" http://127.0.0.1:8081/)" = generation ] && return 0
    sleep 0.5
  done
  return 1
}

# acl_loaded <marker file>: has the running nginx loaded exactly the Allowed clients list that marker belongs to? Same
# bounded wait as map_loaded.
acl_loaded() {
  local want; want=$(sed -n 's/^return 200 \(acl-[0-9]*\);$/\1/p' "$1")
  [ -n "$want" ] || return 1
  for _ in 1 2 3 4 5 6; do
    [ "$(curl -s --noproxy '*' --max-time 0.3 http://127.0.0.1:8081/acl)" = "$want" ] && return 0
    sleep 0.5
  done
  return 1
}

# sync_map: reload nginx if dnsdist has written a Domain list map nginx has not loaded yet. A map counts as applied
# only once nginx proves it loaded exactly that map (a snapshot is verified, so a newer map published meanwhile is
# never marked); otherwise it is tried again on the next cycle (every 5 s), logging a failure once per map.
FAILED_MAP=''
sync_map() {
  [ -e "$MAP" ] && ! cmp -s "$MAP" "$MAP.applied" || return 0
  cp "$MAP" "$MAP.snap" || return 0
  local sum; sum=$(cksum <"$MAP.snap")
  if nginx_reload && map_loaded "$MAP.snap"; then
    FAILED_MAP=
    mv "$MAP.snap" "$MAP.applied" && log "Domain list changed: proxies follow it ($(($(grep -c . "$MAP.applied") - 1)) names)"
  elif [ "$sum" != "$FAILED_MAP" ]; then
    FAILED_MAP=$sum
    if [ -n "$NGINX_ERR" ]; then
      log "WARN: proxies keep the previous Domain list; retrying every 5 s"
    else
      log "WARN: Domain list reload not confirmed; retrying every 5 s. Next: check nginx errors in docker logs sniexit."
    fi
  fi
}

# A consumer's applied state is a copy of the file it last accepted: it is out of date whenever that differs from the
# current file. The copy is only made after success, so a failure is retried on every cycle and a newer file replaces
# a pending one. Failures are logged once per distinct list, recovery once.
ACL_APPLIED=$DIR/allowed-clients.acl.applied         # what the Egress policy holds
NGINX_ACL_APPLIED=$DIR/allowed-clients.nginx.applied # what nginx has loaded
FAILED_EGRESS=''
FAILED_NGINX_ACL=''

# sync_egress: give the Egress policy the current list (only where the policy is active).
sync_egress() {
  [ -e /run/egress/iface ] && [ -e "$ACL" ] || return 0
  if cmp -s "$ACL" "$ACL_APPLIED"; then   # up to date, or back to what it holds: an earlier failure is over
    [ -z "$FAILED_EGRESS" ] || { log "Egress policy holds the current Allowed clients list again"; FAILED_EGRESS=''; }
    return 0
  fi
  cp "$ACL" "$ACL_APPLIED.snap" || return 0
  local sum out; sum=$(cksum <"$ACL_APPLIED.snap")
  if out=$(egress.sh clients "$ACL_APPLIED.snap" 2>&1); then
    echo "$out"
    mv "$ACL_APPLIED.snap" "$ACL_APPLIED"
    [ -z "$FAILED_EGRESS" ] || log "Egress policy accepts the Allowed clients list again"
    FAILED_EGRESS=
  elif [ "$sum" != "$FAILED_EGRESS" ]; then
    FAILED_EGRESS=$sum
    log "WARN: Egress policy did not accept the Allowed clients list ($(tr '\n' ' ' <<<"$out" | sed 's/ *$//')), so added clients may be dropped and removed ones" \
        "still allowed there; retrying every 5 s. Next: check docker exec sniexit nft list set inet egress clients."
  fi
}

# sync_nginx_acl: have nginx load the current list. (Not at init: nginx starts afterwards with the files as they are.)
sync_nginx_acl() {
  [ -e "$NGINX_ACL" ] || return 0
  if cmp -s "$NGINX_ACL" "$NGINX_ACL_APPLIED"; then
    [ -z "$FAILED_NGINX_ACL" ] || { log "proxies hold the current Allowed clients again"; FAILED_NGINX_ACL=''; }
    return 0
  fi
  cp "$NGINX_ACL" "$NGINX_ACL_APPLIED.snap" && cp "$NGINX_ACL_GEN" "$NGINX_ACL_APPLIED.gen" || return 0
  local sum; sum=$(cksum <"$NGINX_ACL_APPLIED.snap")
  # Applied only once nginx proves it loaded this list: a successful `nginx -s reload` only means the signal was sent.
  if nginx_reload && acl_loaded "$NGINX_ACL_APPLIED.gen"; then
    mv "$NGINX_ACL_APPLIED.snap" "$NGINX_ACL_APPLIED"
    [ -z "$FAILED_NGINX_ACL" ] || log "proxies follow Allowed clients again"
    FAILED_NGINX_ACL=
  elif [ "$sum" != "$FAILED_NGINX_ACL" ]; then
    FAILED_NGINX_ACL=$sum
    log "WARN: proxies keep the previous Allowed clients (DNS already follows), so a new client may be refused and a removed" \
        "one still served by them; retrying every 5 s. Next: check nginx errors in docker logs sniexit."
  fi
}
sync_clients() { sync_egress; sync_nginx_acl; }

# nginx_settle: with nothing left for nginx to load, forget its earlier errors so the next outage is logged again.
nginx_settle() {
  cmp -s "$NGINX_ACL" "$NGINX_ACL_APPLIED" && { [ ! -e "$MAP" ] || cmp -s "$MAP" "$MAP.applied"; } || return 0
  NGINX_ERR='' NGINX_RELOAD_ERR='' FAILED_MAP=''
}

# check_open_access: exit 1 if an entry is wider than /8 and ALLOW_OPEN_ACCESS is not 1.
check_open_access() {
  local e wide=()
  for e in $(entries); do
    if is_address "$e" && [[ $e == */* ]] && [ "${e#*/}" -lt 8 ]; then wide+=("$e"); fi
  done
  [ "${#wide[@]}" -eq 0 ] && return 0
  if [ "${ALLOW_OPEN_ACCESS:-}" = 1 ]; then
    log "WARN: ALLOWED_CLIENTS contains ${wide[*]}: DNS and proxies are open to everyone in it (ALLOW_OPEN_ACCESS=1)"
    return 0
  fi
  log "ERROR: ALLOWED_CLIENTS contains ${wide[*]}, which opens DNS and the proxies to most of the internet. List your" \
      "clients' addresses or DynDNS names instead, or set ALLOW_OPEN_ACCESS=1 if you really mean it."
  exit 1
}

declare -A lookup_failed=()
# write init|resolve
write() {
  local list=(127.0.0.0/8) e ip known
  for e in $(entries); do
    if is_address "$e"; then list+=("$e"); continue; fi
    [ "$1" = resolve ] || continue
    ip=$(resolve "$e")
    known=$(last_known "$e")
    if [ -n "$ip" ]; then
      if [[ ${lookup_failed[$e]:-} ]]; then
        log "INFO: DynDNS lookup recovered for $e"
        unset 'lookup_failed[$e]'
      fi
      [ "$ip" != "$known" ] && log "$e -> $ip" && remember "$e" "$ip"
    else
      if [[ ! ${lookup_failed[$e]:-} ]]; then
        lookup_failed[$e]=1
        if [ -n "$known" ]; then
          log "WARN: cannot resolve $e, keeping last known address. Next: check the DynDNS A record and refresh Allowed clients."
        else
          log "WARN: cannot resolve $e and no last known address: not allowed. Next: check ALLOWED_CLIENTS and the DynDNS A record."
        fi
      fi
      [ -n "$known" ] || continue
      ip=$known
    fi
    list+=("$ip")
  done
  printf '%s\n' "${list[@]}" > "$ACL.tmp"
  if cmp -s "$ACL.tmp" "$ACL"; then rm -f "$ACL.tmp"; else mv "$ACL.tmp" "$ACL"; fi
  { printf 'allow %s;\n' "${list[@]}"; echo 'deny all;'; } > "$NGINX_ACL.tmp"
  if cmp -s "$NGINX_ACL.tmp" "$NGINX_ACL"; then rm -f "$NGINX_ACL.tmp"; else mv "$NGINX_ACL.tmp" "$NGINX_ACL"; fi
  # The marker follows the list (never precedes it), so a loaded marker proves the list is at least that new.
  printf 'return 200 acl-%s;\n' "$(cksum <"$NGINX_ACL" | cut -d' ' -f1)" > "$NGINX_ACL_GEN.tmp"
  mv "$NGINX_ACL_GEN.tmp" "$NGINX_ACL_GEN"
}

case "${1:-}" in
  init)
    check_open_access
    # Nothing applied by an earlier run counts: the Egress policy is applied from this list, nginx starts with it.
    rm -f "$ACL_APPLIED" "$ACL_APPLIED.snap" "$NGINX_ACL_APPLIED" "$NGINX_ACL_APPLIED".snap "$NGINX_ACL_APPLIED".gen
    write init
    sync_egress
    cp "$NGINX_ACL" "$NGINX_ACL_APPLIED" ;;
  loop)
    for _ in $(seq 1 30); do dig +time=1 +tries=1 @127.0.0.1 -p 5300 . NS >/dev/null 2>&1 && break; sleep 1; done
    first=1
    while true; do
      rm -f "$FLAG"
      write resolve
      sync_clients; nginx_settle
      [ -n "$first" ] && log "ready: $(paste -sd' ' "$ACL")" && first=""
      waited=0
      while [ "$waited" -lt "$REFRESH" ] && [ ! -e "$FLAG" ]; do
        sleep 5; waited=$((waited + 5))
        [ -e "$FLAG" ] && break   # newer input first: do not retry a list it may replace
        sync_clients; sync_map; nginx_settle
      done
    done ;;
  *) echo "usage: $0 init|loop" >&2; exit 2 ;;
esac
