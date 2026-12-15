#!/bin/bash
# Tunnel provider for Private Internet Access (TUNNEL=pia, the default). See tunnel.sh for the exit codes and
# tunnel/lib.sh for the Peer description this leaves behind.
#   pia.sh register  log in, fetch and verify the server list, register a fresh key with a WireGuard server in
#                    region LOC (each listed server, random order) -> /run/tunnel/peer.env, private.key
# Needs USER_FILE / PASS_FILE (credentials) and LOC (region id); trust anchors in /etc/pia.
set -u
LIB=${SNIEXIT_LIB:-/usr/local/lib/sniexit}
# shellcheck source=tunnel/lib.sh
. "$LIB/lib.sh"
CA=/etc/pia/ca.crt
LIST_KEY=/etc/pia/serverlist.pem
TOKEN_URL=https://www.privateinternetaccess.com/api/client/v2/token
LIST_URL=https://serverlist.piaservers.net/vpninfo/servers/v6

# pia_req <body-file> <curl args...> : body to the file, HTTP status on stdout ("000" without an answer), curl's exit
# code as return. HTTP errors are not curl errors here: the caller tells refusals (401/403) from outages (429/5xx).
pia_req() { local out=$1; shift; curl -sS --connect-timeout 10 --max-time 30 -o "$out" -w '%{http_code}' "$@"; }

register() {
  [ -r "${USER_FILE:-}" ] && [ -r "${PASS_FILE:-}" ] || die 2 "PIA credentials not readable (USER_FILE / PASS_FILE)"
  [ -n "${LOC:-}" ] || die 2 "LOC (PIA region id) not set"
  umask 077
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
    is_ipv4 "$ip" && is_name "$cn" || { log "WARN: skipping malformed server entry '$cn $ip'"; continue; }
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
      sport=$(jq -r '.server_port // empty' "$tmp/addkey")
      skey=$(jq -r '.server_key // empty' "$tmp/addkey")
      peer_ip=$(jq -r '.peer_ip // empty' "$tmp/addkey")
      if write_peer "$cn" "$ip" "$sport" "$skey" "$peer_ip" "$tmp/private.key"; then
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

case "${1:-}" in
  register) register ;;
  *) echo "usage: pia.sh register" >&2; exit 2 ;;
esac
