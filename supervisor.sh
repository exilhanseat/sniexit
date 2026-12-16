#!/bin/bash
# One-container supervisor: Egress policy + Tunnel + Smart DNS (see GLOSSARY.md, ADR-0002).
#   egress setup -> tunnel up -> egress closed -> Smart DNS (dnsdist, nginx, allowed-clients loop) -> Tunnel watch
# Any component exiting, or the Tunnel failing MONITOR_RETRIES probes in a row, stops the container with exit 1, so
# Docker restarts it and everything is built fresh (no reconnect in place).
# Usage: supervisor.sh [smartdns]   - `smartdns` starts Smart DNS only, without Tunnel and Egress policy (tests).
log() { echo "[supervisor] $*"; }
fail() { log "FATAL: $*"; shutdown 1; }

MODE=${1:-all}
pids=()     # every long-running child; the first to exit stops the container
shutdown() {
  trap - TERM INT EXIT
  local p
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
  exit "${1:-0}"
}
trap 'log "signal received"; shutdown 0' TERM INT

[ -n "${EXTERNAL_IP:-}" ] || fail "EXTERNAL_IP must be set"
[ -n "${ALLOWED_CLIENTS:-}" ] || fail "ALLOWED_CLIENTS must be set"

if [ "$MODE" != smartdns ]; then
  # 1-3. Nothing else runs yet, so nothing but the Tunnel's own setup can use the Setup window.
  egress.sh setup || fail "egress policy (setup) failed"
  tunnel.sh up; rc=$?
  [ "$rc" = 0 ] || fail "tunnel not up (tunnel.sh exit $rc)"
  egress.sh closed || fail "egress policy (closed) failed"
fi

# 4. Smart DNS: every process in the foreground, so `wait -n` sees any of them exit.
#    /run/sniexit holds runtime files; dnsdist (own user) writes the refresh flag there.
mkdir -p /run/sniexit && chown dnsdist:dnsdist /run/sniexit && chmod 755 /run/sniexit || fail "cannot create /run/sniexit"
echo "resolver ${SNI_RESOLVER:-127.0.0.1:5301} ipv6=off valid=60s;" > /run/sniexit/nginx-resolver.conf
# Opt-in SNI proxy access log (only ACCESS_LOG=1 turns it on).
if [ "${ACCESS_LOG:-}" = 1 ]; then echo "access_log /dev/stdout sniexit_access;" > /run/sniexit/nginx-access.conf
else echo "access_log off;" > /run/sniexit/nginx-access.conf; fi || fail "cannot write the access log setting"
allowed-clients.sh init || fail "allowed clients init failed"
# docker restart keeps the container's files: without this, nginx could start with the previous run's map and send a
# name that has moved to another Exit through the old one (ADR-0006).
rm -f /run/sniexit/domains.nginx /run/sniexit/domains.nginx.applied || fail "cannot remove the previous Domain list map"
dnsdist -C /etc/dnsdist/dnsdist.conf --supervised --disable-syslog --uid dnsdist --gid dnsdist &
pids+=($!)
# nginx includes the Domain list map dnsdist writes while loading its configuration.
for _ in $(seq 1 50); do [ -e /run/sniexit/domains.nginx ] && break; sleep 0.2; done
cp /run/sniexit/domains.nginx /run/sniexit/domains.nginx.applied 2>/dev/null || fail "dnsdist wrote no Domain list map"
nginx -c /etc/nginx/sniexit.conf &
pids+=($!)
allowed-clients.sh loop &
pids+=($!)
log "Smart DNS started (mode=$MODE)"

# 5. Tunnel watch: MONITOR_RETRIES failed probes in a row (every MONITOR_INTERVAL s) end the container.
if [ "$MODE" != smartdns ]; then
  (
    failures=0
    while sleep "${MONITOR_INTERVAL:-20}"; do
      if probe.sh tunnel >/dev/null; then failures=0; continue; fi
      failures=$((failures + 1))
      log "tunnel probe failed ($failures/${MONITOR_RETRIES:-3})"
      [ "$failures" -ge "${MONITOR_RETRIES:-3}" ] && exit 1
    done
  ) &
  pids+=($!)
fi

wait -n "${pids[@]}"
rc=$?
log "a component exited (rc=$rc) - stopping container"
shutdown 1
