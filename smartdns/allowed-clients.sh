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
set -u
DIR=/run/sniexit
ACL=$DIR/allowed-clients.acl        # read by dnsdist (applied when its content changes)
NGINX_ACL=$DIR/allowed-clients.nginx  # included by nginx (reloaded here when it changes)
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
# A rejection is logged once per distinct error, with what to do; recovery is logged too.
NGINX_ERR=
nginx_reload() {
  [ -s "$DIR/nginx.pid" ] || return 1
  if ! nginx -t -c /etc/nginx/sniexit.conf >"$DIR/nginx-test.log" 2>&1; then
    local err; err=$(grep -m1 -E 'emerg|error' "$DIR/nginx-test.log")
    err=${err:-see nginx -t}
    if [ "$err" != "$NGINX_ERR" ]; then
      NGINX_ERR=$err
      log "WARN: nginx rejects its configuration, so changes are not applied ($err)." \
          "Next: check the affected file with docker exec sniexit nginx -t -c /etc/nginx/sniexit.conf."
    fi
    return 1
  fi
  [ -z "$NGINX_ERR" ] || { log "nginx accepts its configuration again"; NGINX_ERR=; }
  nginx -c /etc/nginx/sniexit.conf -s reload 2>&1 || { log "WARN: nginx reload failed"; return 1; }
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

# sync_map: reload nginx if dnsdist has written a Domain list map nginx has not loaded yet. A map counts as applied
# only once nginx proves it loaded exactly that map (a snapshot is verified, so a newer map published meanwhile is
# never marked); otherwise it is tried again on the next cycle (every 5 s), logging a failure once per map.
FAILED_MAP=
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
  if ! cmp -s "$ACL.tmp" "$ACL"; then
    mv "$ACL.tmp" "$ACL"
    if [ -e /run/egress/iface ]; then egress.sh clients "$ACL" || log "WARN: firewall list not updated"; fi
  else
    rm -f "$ACL.tmp"
  fi
  { printf 'allow %s;\n' "${list[@]}"; echo 'deny all;'; } > "$NGINX_ACL.tmp"
  if ! cmp -s "$NGINX_ACL.tmp" "$NGINX_ACL"; then
    mv "$NGINX_ACL.tmp" "$NGINX_ACL"
    if [ "$1" != init ]; then nginx_reload || true; fi
  else
    rm -f "$NGINX_ACL.tmp"
  fi
}

case "${1:-}" in
  init)
    check_open_access
    write init ;;
  loop)
    for _ in $(seq 1 30); do dig +time=1 +tries=1 @127.0.0.1 -p 5300 . NS >/dev/null 2>&1 && break; sleep 1; done
    first=1
    while true; do
      rm -f "$FLAG"
      write resolve
      [ -n "$first" ] && log "ready: $(paste -sd' ' "$ACL")" && first=""
      waited=0
      while [ "$waited" -lt "$REFRESH" ] && [ ! -e "$FLAG" ]; do sleep 5; waited=$((waited + 5)); sync_map; done
    done ;;
  *) echo "usage: $0 init|loop" >&2; exit 2 ;;
esac
