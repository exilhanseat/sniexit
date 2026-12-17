#!/bin/bash
# One-container supervisor: Egress policy + Tunnel + Smart DNS (see GLOSSARY.md, ADR-0002).
#   egress setup -> tunnel up -> egress closed -> Smart DNS (dnsdist, nginx, allowed-clients loop, Domain list watch)
#   -> Tunnel watch
# Any component exiting, or the Tunnel failing MONITOR_RETRIES probes in a row, stops the container with exit 1, so
# Docker restarts it and everything is built fresh (no reconnect in place).
# Usage: supervisor.sh [smartdns]   - `smartdns` starts Smart DNS only, without Tunnel and Egress policy (tests).
log() { echo "[supervisor] $*"; }
fail() { log "FATAL: $*"; shutdown 1; }
# diag <LEVEL> <what happened, impact, next step>: an operator diagnostic on stderr (stdout stays for machine-readable
# output). Never put a secret, key, token or provider response in the text; name the setting, not its value.
diag() { echo "$1 [Tunnel] ${*:2}" >&2; }
# tunnel_fail <tunnel.sh exit code>: what a startup failure means. tunnel.sh logged the specific cause just before.
tunnel_fail() {
  local why next
  case "$1" in
    2) why="missing or invalid configuration or secret (credentials, LOC or region, wg_conf, TUNNEL)"
       next="fix the setting named in the line above and restart" ;;
    3) why="the provider rejected the credentials or token (not retried)"
       next="check the PIA username, password or dedicated IP token secrets, then restart" ;;
    4) why="the PIA server list could not be trusted"
       next="update the image; if it persists suspect an intercepted download" ;;
    5) why="no server accepted our key within TUNNEL_TIMEOUT"
       next="try another LOC and check PIA's status" ;;
    6) why="the Tunnel could not be set up on this host: no default route, or WireGuard unavailable (the line above tells which)"
       next="check the container network, cap_add NET_ADMIN and the host's wireguard module" ;;
    7) why="the Tunnel connected but carries no traffic within TUNNEL_TIMEOUT (possibilities: wrong keys, UDP to the endpoint blocked, a server without forwarding)"
       next="check wg_conf and the endpoint" ;;
    9) why="the provider API or the endpoint name was unreachable within TUNNEL_TIMEOUT (possibly no internet or DNS from the container)"
       next="check the host's network" ;;
    *) why="unexpected tunnel.sh exit $1"; next="read the lines above" ;;
  esac
  diag ERROR "startup failed (exit $1): $why. Impact: no DNS or proxy service; the container stops and Docker restarts it. Next: $next."
}

# dot_config: optional DNS over TLS (encrypted-dns/01). TLS_CERT and TLS_KEY name the certificate and key files; the
# defaults are the secrets tls_cert and tls_key. A path counts as configured when its variable is set or its file
# exists; neither configured leaves the listener off. A half pair, or one that is unreadable, not a certificate and
# key, or not each other's, stops startup. On success DOT_SRC_CERT and DOT_SRC_KEY name the operator's files; dnsdist reads staged copies (tls_stage).
# Never print what openssl says about the key: it is silenced, and only names, paths and the expiry date are logged.
dot_diag() { echo "$1 [DoT] ${*:2}" >&2; }
dot_config() {
  local cert=${TLS_CERT:-/run/secrets/tls_cert} key=${TLS_KEY:-/run/secrets/tls_key} have_cert=0 have_key=0 f why
  { [ -n "${TLS_CERT:-}" ] || [ -e "$cert" ] || [ -L "$cert" ]; } && have_cert=1
  { [ -n "${TLS_KEY:-}" ] || [ -e "$key" ] || [ -L "$key" ]; } && have_key=1
  [ "$have_cert$have_key" = 00 ] && return 0
  if [ "$have_cert$have_key" != 11 ]; then
    [ "$have_cert" = 1 ] && why="a certificate ($cert) but no key ($key)" || why="a key ($key) but no certificate ($cert)"
    dot_diag ERROR "DNS over TLS is half configured: there is $why. Impact: no DNS or proxy service; the container stops and Docker restarts it. Next: provide both secrets tls_cert and tls_key (or TLS_CERT and TLS_KEY), or remove the one that is there to leave DNS over TLS off."
    return 1
  fi
  tls_pair_problem "$cert" "$key"
  case $TLS_PROBLEM in
    '') ;;
    unreadable)
      for f in "$cert" "$key"; do
        [ -f "$f" ] && [ -r "$f" ] && continue
        dot_diag ERROR "DNS over TLS: $f is missing, not a file, or not readable by the container. Impact: no DNS or proxy service; the container stops and Docker restarts it. Next: fix the path or the file's permissions (mode 600 secrets must be readable by the container's root), or remove the pair."
        break
      done
      return 1 ;;
    not-certificate)
      dot_diag ERROR "DNS over TLS: $cert is not a PEM certificate. Impact: no DNS or proxy service; the container stops and Docker restarts it. Next: supply the certificate chain in PEM format, or remove the pair."
      return 1 ;;
    not-key)
      dot_diag ERROR "DNS over TLS: $key is not a usable PEM private key (encrypted keys are not supported). Impact: no DNS or proxy service; the container stops and Docker restarts it. Next: supply an unencrypted PEM key, or remove the pair."
      return 1 ;;
    mismatch)
      dot_diag ERROR "DNS over TLS: the key $key does not belong to the certificate $cert. Impact: no DNS or proxy service; the container stops and Docker restarts it. Next: supply the key that was issued with this certificate, or remove the pair."
      return 1 ;;
  esac
  if ! openssl x509 -in "$cert" -noout -checkend 0 </dev/null >/dev/null 2>&1; then
    dot_diag WARN "the certificate $cert has expired. Impact: clients that verify certificates cannot use DNS over TLS. Next: renew it on the host; a renewed pair is adopted automatically (see tls-watch.sh), no restart needed."
  fi
  export DOT_SRC_CERT=$cert DOT_SRC_KEY=$key
  dot_diag INFO "DNS over TLS enabled on container port 8530 (certificate expires $(openssl x509 -in "$cert" -noout -enddate </dev/null 2>/dev/null | cut -d= -f2))."
}

# doh_config: optional DNS over HTTPS (encrypted-dns/03), on top of DoT. Only DOH=1 turns it on, and it reuses the DoT
# certificate pair (dot_config has checked it): DOH=1 without a pair stops startup rather than silently serving
# nothing. Any other non-empty value (other than 0) is ignored with a warning, as for ACCESS_LOG. On success
# DOH_ENABLED=1 tells dnsdist to listen on container port 8531 at /dns-query.
doh_config() {
  case ${DOH:-} in
    1) ;;
    ''|0) return 0 ;;
    *) echo "WARN [DoH] DOH is set to something other than 1, so DNS over HTTPS stays off. Impact: none; clients cannot use DNS over HTTPS. Next: set DOH=1 to turn it on, or remove the setting." >&2; return 0 ;;
  esac
  if [ -z "${DOT_SRC_CERT:-}" ]; then
    echo "ERROR [DoH] DOH=1 asks for DNS over HTTPS, but there is no certificate and key to serve it with. Impact: no DNS or proxy service; the container stops and Docker restarts it. Next: provide both secrets tls_cert and tls_key (or TLS_CERT and TLS_KEY), the same pair as for DNS over TLS, or remove DOH=1." >&2
    return 1
  fi
  export DOH_ENABLED=1
  echo "INFO [DoH] DNS over HTTPS enabled on container port 8531 at /dns-query (same certificate as DNS over TLS)." >&2
}

# metrics_config: optional Prometheus metrics (observability/02). METRICS_PORT names the container TCP port that serves
# /metrics to Allowed clients and loopback; unset or empty leaves everything off (no listener, no files). It must be an
# unprivileged port that no other part of the container uses or reserves (8531: DNS over HTTPS, encrypted-dns/03; 8532:
# dnsdist's loopback-only web server behind it). Only the variable's name and value are ever printed.
metrics_diag() { echo "$1 [Metrics] ${*:2}" >&2; }
metrics_config() {
  local port=${METRICS_PORT:-} used
  [ -n "$port" ] || return 0
  if ! [[ $port =~ ^[1-9][0-9]{3,4}$ ]] || [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; then
    metrics_diag ERROR "METRICS_PORT must be a TCP port number from 1024 to 65535 without spaces or leading zeros. Impact: no DNS or proxy service; the container stops and Docker restarts it. Next: set METRICS_PORT to a free port such as 9153, or unset it to leave metrics off."
    return 1
  fi
  for used in 5300:"plain DNS" 5301:"the proxies' resolver" 8080:"the HTTP proxy" 8081:"the nginx generation checks" 8443:"the SNI proxy" 8444:"the SNI proxy's refusal server" 8530:"DNS over TLS" 8531:"DNS over HTTPS (reserved)" 8532:"the metrics web server (internal)"; do
    if [ "$port" = "${used%%:*}" ]; then
      metrics_diag ERROR "METRICS_PORT=$port is already used by ${used#*:}. Impact: no DNS or proxy service; the container stops and Docker restarts it. Next: choose another port such as 9153, or unset METRICS_PORT."
      return 1
    fi
  done
}

MODE=${1:-all}
pids=()     # every long-running child; the first to exit stops the container
shutdown() {
  trap - TERM INT EXIT
  local p
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
  [ -z "${country_pid:-}" ] || kill "$country_pid" 2>/dev/null
  exit "${1:-0}"
}
trap 'log "signal received"; shutdown 0' TERM INT

[ -n "${EXTERNAL_IP:-}" ] || fail "EXTERNAL_IP must be set"
[ -n "${ALLOWED_CLIENTS:-}" ] || fail "ALLOWED_CLIENTS must be set"
# shellcheck source=smartdns/tls-lib.sh
. /usr/local/lib/sniexit/tls-lib.sh || fail "cannot load /usr/local/lib/sniexit/tls-lib.sh (the image is incomplete)"
# Optional DNS over TLS: checked before the Tunnel or anything else starts, so a bad pair fails fast.
unset DOT_CERT DOT_KEY DOT_SRC_CERT DOT_SRC_KEY
dot_config || fail "DNS over TLS certificate and key (see the DoT line above)"
# Optional DNS over HTTPS (encrypted-dns/03): needs the same pair.
unset DOH_ENABLED
doh_config || fail "DNS over HTTPS needs the DNS over TLS certificate and key (see the DoH line above)"
# Optional metrics: the port is checked before anything starts too.
metrics_config || fail "METRICS_PORT (see the Metrics line above)"

if [ "$MODE" != smartdns ]; then
  # 1-3. Nothing else runs yet, so nothing but the Tunnel's own setup can use the Setup window.
  egress.sh setup || fail "egress policy (setup) failed"
  tunnel.sh up; rc=$?
  [ "$rc" = 0 ] || { tunnel_fail "$rc"; fail "tunnel not up (tunnel.sh exit $rc)"; }
  egress.sh closed || fail "egress policy (closed) failed"
fi

# 4. Smart DNS: every process in the foreground, so `wait -n` sees any of them exit.
#    /run/sniexit holds runtime files; dnsdist (own user) writes the refresh flag there.
mkdir -p /run/sniexit && chown dnsdist:dnsdist /run/sniexit && chmod 755 /run/sniexit || fail "cannot create /run/sniexit"
# dnsdist reads a staged copy of the pair (tls-lib.sh): it runs as its own user and rereads the files at each reload.
if [ -n "${DOT_SRC_CERT:-}" ]; then
  rm -rf "$TLS_STAGE"
  tls_stage "$DOT_SRC_CERT" "$DOT_SRC_KEY" || fail "cannot stage the DNS over TLS certificate and key for dnsdist ($TLS_PROBLEM)"
  export DOT_CERT=$TLS_STAGE/current/cert.pem DOT_KEY=$TLS_STAGE/current/key.pem
fi
echo "resolver ${SNI_RESOLVER:-127.0.0.1:5301} ipv6=off valid=60s;" > /run/sniexit/nginx-resolver.conf
# Opt-in SNI proxy access log (only ACCESS_LOG=1 turns it on).
if [ "${ACCESS_LOG:-}" = 1 ]; then echo "access_log /dev/stdout sniexit_access;" > /run/sniexit/nginx-access.conf
else echo "access_log off;" > /run/sniexit/nginx-access.conf; fi || fail "cannot write the access log setting"
# Opt-in metrics. nginx serves exactly /metrics on METRICS_PORT to the Allowed clients (allowed-clients.nginx, so DynDNS
# changes follow the same reload) and forwards it to dnsdist's web server, which listens on loopback only and needs a
# key that exists only in this start's dnsdist environment and nginx's configuration. No key, no other path: nothing
# of dnsdist's API or dashboard is reachable from outside. Unset: an empty include, no key, no listener.
METRICS_KEY=
if [ -n "${METRICS_PORT:-}" ]; then
  METRICS_KEY=$(openssl rand -hex 24) && [ "${#METRICS_KEY}" = 48 ] || fail "cannot generate the metrics key"
  ( umask 077
    cat > /run/sniexit/nginx-metrics.conf <<EOF
server {
    listen $METRICS_PORT;
    include /run/sniexit/allowed-clients.nginx;
    server_tokens off;
    location = /metrics {
        limit_except GET { deny all; }
        proxy_pass http://127.0.0.1:8532/metrics;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header X-API-Key "$METRICS_KEY";
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_read_timeout 5s;
    }
    location / { return 404; }
}
EOF
  ) || fail "cannot write the metrics setting"
else : > /run/sniexit/nginx-metrics.conf || fail "cannot write the metrics setting"; fi
allowed-clients.sh init || fail "allowed clients init failed"
# docker restart keeps the container's files: without this, nginx could start with the previous run's map and send a
# name that has moved to another Exit through the old one (ADR-0006).
rm -f /run/sniexit/domains.nginx /run/sniexit/domains.nginx.applied /run/sniexit/domainlist.read || fail "cannot remove the previous Domain list map"
# The Domain list watch takes its baseline before dnsdist loads the lists (dnsdist starts only once it is ready), so an
# edit made during startup differs from the baseline and is reloaded.
rm -f /run/sniexit/domainlist-watch.ready
domainlist-watch.sh &
pids+=($!)
for _ in $(seq 1 50); do [ -e /run/sniexit/domainlist-watch.ready ] && break; sleep 0.1; done
[ -e /run/sniexit/domainlist-watch.ready ] || fail "the Domain list watch did not start"
METRICS_KEY=$METRICS_KEY dnsdist -C /etc/dnsdist/dnsdist.conf --supervised --disable-syslog --uid dnsdist --gid dnsdist &
pids+=($!)
# nginx includes the Domain list map dnsdist writes while loading its configuration.
for _ in $(seq 1 50); do [ -e /run/sniexit/domains.nginx ] && break; sleep 0.2; done
cp /run/sniexit/domains.nginx /run/sniexit/domains.nginx.applied 2>/dev/null || fail "dnsdist wrote no Domain list map"
nginx -c /etc/nginx/sniexit.conf &
pids+=($!)
if [ -n "${DOT_CERT:-}" ]; then   # renewed certificates (encrypted-dns/02)
  tls-watch.sh &
  pids+=($!)
fi
allowed-clients.sh loop &
pids+=($!)
log "Smart DNS started (mode=$MODE)"

# 5. Tunnel watch: MONITOR_RETRIES failed probes in a row (every MONITOR_INTERVAL s) end the container. A warning
#    for the first failure and whenever the Probe's reason changes (repeats stay quiet), one line on recovery, and
#    the final failure says why the container stops. The supervisor knows it by its pid (wait -n -p).
if [ "$MODE" != smartdns ]; then
  (
    interval=${MONITOR_INTERVAL:-20} max=${MONITOR_RETRIES:-3} failures=0 last=""
    while sleep "$interval"; do
      if reason=$(probe.sh tunnel 2>/dev/null); then
        [ "$failures" -eq 0 ] || diag INFO "Probe passed again after $failures failure(s) (last failure: $last); no restart needed."
        failures=0 last=""; continue
      fi
      failures=$((failures + 1))
      reason=$(printf '%s' "${reason%%$'\n'*}" | tr -cd '[:print:]' | cut -c1-200); : "${reason:=probe gave no reason}"
      if [ "$failures" -ge "$max" ]; then
        diag ERROR "$reason ($failures/$max). Impact: clients' listed names cannot be reached; stopping the container so Docker restarts it with a fresh Tunnel (ADR-0002). Next: if this repeats, check the provider and run docker exec sniexit status."
        exit 1
      elif [ "$reason" != "$last" ]; then
        diag WARN "$reason ($failures/$max). Retrying in ${interval}s; the container stops after $max failures in a row. Next: docker exec sniexit status shows the last handshake; check peer reachability."
      fi
      last=$reason
    done
  ) &
  watch_pid=$!
  pids+=("$watch_pid")
fi

# 6. Default exit country (opt-in: only EXPECTED_COUNTRY turns it on; exit-health/02). Observational: its pid is not in
#    pids, so its end never stops the container, and it runs apart from the Probe, so it cannot delay the health check.
if [ "$MODE" != smartdns ] && [ -n "${EXPECTED_COUNTRY:-}" ]; then
  country.sh watch &
  country_pid=$!
fi

wait -n -p done_pid "${pids[@]}"
rc=$?
if [ -n "${watch_pid:-}" ] && [ "${done_pid:-}" = "$watch_pid" ]; then log "Tunnel watch ended the container (it explained why above)"
else
  log "a component exited (rc=$rc) - stopping container"
  echo "ERROR [supervisor] a component (dnsdist, nginx, the Allowed clients loop, the Domain list watch or the Tunnel watch) exited unexpectedly (rc=$rc). Impact: the container stops and Docker restarts it. Next: read the lines above this one for the component's own error." >&2
fi
shutdown 1
