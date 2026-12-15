#!/bin/bash
# Tunnel (see GLOSSARY.md; ADR-0002, 0003, 0004): the PIA WireGuard connection, set up once per container start.
#   pia-tunnel.sh up        register + connect; transient failures (5, 7, 9) are retried every RETRY_DELAY (10 s)
#                           until TUNNEL_TIMEOUT (240 s); others end it at once. Exit 0 once wg0 carries traffic.
#   pia-tunnel.sh register  log in, fetch and verify the server list, register a fresh key with a WireGuard server
#                           in region LOC (each listed server, random order) -> /run/tunnel/peer.env, private.key
#   pia-tunnel.sh connect   bring up wg0 from those files: route everything through it, only the server itself via
#                           the original gateway; succeed once `probe.sh ping` passes (CONNECT_TIMEOUT, 30 s): a
#                           handshake alone does not prove the server routes our traffic.
#                           On failure wg0 is removed and the original default route restored.
# Exit codes: 0 ok · 2 configuration (credentials, region, missing files) · 3 authentication refused
#             4 server list not trusted · 5 no server accepted the key · 6 WireGuard unavailable (kernel module?)
#             7 no traffic through the tunnel · 9 PIA API unreachable (worth retrying)
set -u
DIR=/run/tunnel
CA=/etc/pia/ca.crt
LIST_KEY=/etc/pia/serverlist.pem
TOKEN_URL=https://www.privateinternetaccess.com/api/client/v2/token
LIST_URL=https://serverlist.piaservers.net/vpninfo/servers/v6

log() { echo "[tunnel] $*" >&2; }
die() { log "ERROR: $2"; exit "$1"; }
# pia_req <body-file> <curl args...> : body to the file, HTTP status on stdout ("000" without an answer), curl's exit
# code as return. HTTP errors are not curl errors here: the caller tells refusals (401/403) from outages (429/5xx).
pia_req() { local out=$1; shift; curl -sS --connect-timeout 10 --max-time 30 -o "$out" -w '%{http_code}' "$@"; }
is_ipv4() { [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] \
  && (( BASH_REMATCH[1] < 256 && BASH_REMATCH[2] < 256 && BASH_REMATCH[3] < 256 && BASH_REMATCH[4] < 256 )); }
is_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
is_wgkey() { [[ $1 =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]]; }

register() {
  [ -r "${USER_FILE:-}" ] && [ -r "${PASS_FILE:-}" ] || die 2 "PIA credentials not readable (USER_FILE / PASS_FILE)"
  [ -n "${LOC:-}" ] || die 2 "LOC (PIA region id) not set"
  umask 077
  mkdir -p "$DIR" && chmod 755 "$DIR"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT

  # Login. Credentials and token only ever travel in files, never in arguments (visible in ps) or logs.
  tr -d '\r\n' < "$USER_FILE" > "$tmp/user"
  tr -d '\r\n' < "$PASS_FILE" > "$tmp/pass"
  local code rc
  code=$(pia_req "$tmp/login" -X POST --data-urlencode "username@$tmp/user" --data-urlencode "password@$tmp/pass" \
           "$TOKEN_URL")
  rc=$?
  [ "$rc" = 0 ] || die 9 "PIA login unreachable (curl exit $rc)"
  case "$code" in
    2??) ;;
    429|5??) die 9 "PIA login temporarily unavailable (HTTP $code)" ;;
    *) die 3 "PIA refused the login (HTTP $code): $(jq -r '.message? // empty' "$tmp/login" 2>/dev/null)" ;;
  esac
  jq -j '.token // empty' "$tmp/login" > "$tmp/token" 2>/dev/null
  [ -s "$tmp/token" ] || die 3 "no token in PIA's login response"

  # Server list: first line JSON, then a blank line, then the base64 signature over the JSON.
  code=$(pia_req "$tmp/list" "$LIST_URL") && [[ $code == 2?? ]] || die 9 "server list unreachable (HTTP $code)"
  head -n1 "$tmp/list" | tr -d '\n' > "$tmp/list.json"
  tail -n +3 "$tmp/list" | base64 -d > "$tmp/list.sig" 2>/dev/null
  openssl dgst -sha256 -verify "$LIST_KEY" -signature "$tmp/list.sig" "$tmp/list.json" >/dev/null 2>&1 \
    || die 4 "server list signature does not verify against $LIST_KEY"
  local servers port
  servers=$(jq -r --arg loc "$LOC" '.regions[] | select(.id == $loc) | .servers.wg // [] | .[] | "\(.cn) \(.ip)"' "$tmp/list.json")
  [ -n "$servers" ] || die 2 "region '$LOC' unknown or without WireGuard servers"
  port=$(jq -r '.groups.wg[0].ports[0]' "$tmp/list.json")

  # Register a fresh key: TLS pinned to PIA's CA, connecting to the listed IP under the server's name.
  wg genkey > "$tmp/private.key"
  local pub cn ip status msg sport skey peer_ip
  pub=$(wg pubkey < "$tmp/private.key")
  while read -r cn ip; do
    is_ipv4 "$ip" && [[ $cn =~ ^[A-Za-z0-9.-]+$ ]] || { log "WARN: skipping malformed server entry '$cn $ip'"; continue; }
    log "registering key with $cn ($ip)"
    code=$(pia_req "$tmp/addkey" -G --connect-to "$cn::$ip:" --cacert "$CA" \
             --data-urlencode "pt@$tmp/token" --data-urlencode "pubkey=$pub" "https://$cn:$port/addKey") \
      || { log "WARN: $cn did not answer"; continue; }
    # The answer is read whatever the HTTP status: a refused token must end registration, not try the next server.
    msg=$(jq -r '.message? // empty' "$tmp/addkey" 2>/dev/null)
    case "$code" in 401|403) die 3 "PIA refused the token at $cn (HTTP $code${msg:+: $msg})" ;; esac
    [ "$msg" = "Login failed!" ] && die 3 "PIA refused the token at $cn"
    status=$(jq -r '.status? // empty' "$tmp/addkey" 2>/dev/null)
    if [[ $code == 2?? ]] && [ "$status" = OK ]; then
      # peer.env is sourced as shell (connect, egress.sh): only well-formed values, written quoted.
      sport=$(jq -r '.server_port // empty' "$tmp/addkey")
      skey=$(jq -r '.server_key // empty' "$tmp/addkey")
      peer_ip=$(jq -r '.peer_ip // empty' "$tmp/addkey")
      if is_port "$sport" && is_wgkey "$skey" && is_ipv4 "$peer_ip"; then
        printf '%s=%q\n' PEER_CN "$cn" PEER_ENDPOINT "$ip:$sport" PEER_PUBKEY "$skey" PEER_ADDRESS "$peer_ip" \
          > "$DIR/peer.env"
        mv "$tmp/private.key" "$DIR/private.key"
        chmod 644 "$DIR/peer.env"
        log "registered with $cn ($ip)"
        return 0
      fi
      log "WARN: $cn accepted the key but answered malformed peer data (port '$sport', key '$skey', ip '$peer_ip')"
      continue
    fi
    log "WARN: $cn rejected the key (HTTP $code): $(jq -c . "$tmp/addkey" 2>/dev/null || head -c 200 "$tmp/addkey")"
  done < <(shuf <<<"$servers")
  die 5 "no WireGuard server in '$LOC' accepted the key"
}

# The route the container had before the Tunnel ("via <gateway> dev <iface>"), kept for retries and the endpoint.
original_route() {
  if [ ! -s "$DIR/original-route" ]; then
    ip -4 route show default | awk '$1 == "default" && $2 == "via" { print "via " $3 " dev " $5; exit }' \
      > "$DIR/original-route"
  fi
  cat "$DIR/original-route"
}

teardown() {
  ip link del wg0 2>/dev/null
  # shellcheck disable=SC2046
  ip -4 route replace default $(original_route) 2>/dev/null
}

connect() {
  [ -r "$DIR/peer.env" ] && [ -r "$DIR/private.key" ] || die 2 "no peer description in $DIR (register first)"
  local PEER_CN PEER_ENDPOINT PEER_PUBKEY PEER_ADDRESS route
  # shellcheck disable=SC1091
  . "$DIR/peer.env"
  route=$(original_route)
  [ -n "$route" ] || die 6 "no default route to reach ${PEER_ENDPOINT%:*}"
  teardown
  ip link add wg0 type wireguard 2>/dev/null || die 6 "cannot create a WireGuard interface (kernel module missing?)"
  # shellcheck disable=SC2086
  wg set wg0 private-key "$DIR/private.key" peer "$PEER_PUBKEY" endpoint "$PEER_ENDPOINT" allowed-ips 0.0.0.0/0 \
       persistent-keepalive "${KEEPALIVE:-25}" \
    && ip -4 address add "$PEER_ADDRESS/32" dev wg0 \
    && ip link set wg0 mtu 1420 up \
    && ip -4 route replace "${PEER_ENDPOINT%:*}/32" $route \
    && ip -4 route replace default dev wg0 \
    || { teardown; die 6 "could not configure wg0"; }

  local deadline=$((SECONDS + ${CONNECT_TIMEOUT:-30}))
  until probe.sh ping >/dev/null; do
    [ "$SECONDS" -lt "$deadline" ] || { teardown; die 7 "no traffic through wg0 to $PEER_CN ($PEER_ENDPOINT)"; }
    sleep 1
  done
  log "up: $PEER_CN ($PEER_ENDPOINT), tunnel address $PEER_ADDRESS"
}

up() {
  local deadline=$((SECONDS + ${TUNNEL_TIMEOUT:-240})) rc
  while true; do
    ( register ) && ( connect )
    rc=$?
    case "$rc" in
      0) return 0 ;;
      5|7|9) [ "$SECONDS" -lt "$deadline" ] || die "$rc" "tunnel not up after ${TUNNEL_TIMEOUT:-240}s"
             log "retrying in ${RETRY_DELAY:-10}s"; sleep "${RETRY_DELAY:-10}" ;;
      *) exit "$rc" ;;
    esac
  done
}

case "${1:-}" in
  up|register|connect) "$1" ;;
  *) echo "usage: pia-tunnel.sh up|register|connect" >&2; exit 2 ;;
esac
