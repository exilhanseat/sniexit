#!/bin/bash
# Tunnel provider for Private Internet Access (TUNNEL=pia, the default). See tunnel.sh for the exit codes and
# tunnel/lib.sh for the Peer description this leaves behind.
#   pia.sh register  log in, fetch and verify the server list, register a fresh key with a WireGuard server in
#                    region LOC (each listed server, random order) -> /run/tunnel/peer.env, private.key
#                    With a dedicated IP token in DIP_FILE: ask PIA which server holds that dedicated IP and register
#                    the key there only (LOC does not choose the server, see tunnel.sh); an expired or unknown token is refused (exit 3).
# Needs USER_FILE / PASS_FILE (credentials) and LOC (region id) or DIP_FILE; trust anchors in /etc/pia.
set -u
LIB=${SNIEXIT_LIB:-/usr/local/lib/sniexit}
# shellcheck source=tunnel/lib.sh
. "$LIB/lib.sh"
CA=/etc/pia/ca.crt
LIST_KEY=/etc/pia/serverlist.pem
TOKEN_URL=https://www.privateinternetaccess.com/api/client/v2/token
LIST_URL=https://serverlist.piaservers.net/vpninfo/servers/v6
DIP_URL=https://www.privateinternetaccess.com/api/client/v2/dedicated_ip

# pia_req <body-file> <curl args...> : body to the file, HTTP status on stdout ("000" without an answer), curl's exit
# code as return. HTTP errors are not curl errors here: the caller tells refusals (401/403) from outages (429/5xx).
pia_req() { local out=$1; shift; curl -sS --connect-timeout 10 --max-time 30 -o "$out" -w '%{http_code}' "$@"; }

# add_key <cn> <ip> <auth curl args...> : register our public key with that server; 0 once the Peer description
# is written, 1 to try another server. A refused token ends registration (exit 3): every server would refuse it.
add_key() {
  local cn=$1 ip=$2 code msg status sport skey peer_ip; shift 2
  is_ipv4 "$ip" && is_name "$cn" || { log "WARN: skipping malformed server entry '$cn $ip'"; return 1; }
  log "registering key with $cn ($ip)"
  code=$(pia_req "$tmp/addkey" -G --connect-to "$cn::$ip:" --cacert "$CA" "$@" \
           --data-urlencode "pubkey=$pub" "https://$cn:$port/addKey") \
    || { log "WARN: $cn did not answer"; return 1; }
  # The answer is read whatever the HTTP status: a refused token must end registration, not try the next server.
  msg=$(jq -r '.message? // empty' "$tmp/addkey" 2>/dev/null)
  case "$code" in 401|403) die 3 "PIA refused the token at $cn (HTTP $code). Impact: no Tunnel, the container stops. Next: check the PIA login (and the dedicated IP token, if used) in your secrets" ;; esac
  [ "$msg" = "Login failed!" ] && die 3 "PIA refused the token at $cn. Impact: no Tunnel, the container stops. Next: check the PIA login in your secrets"
  status=$(jq -r '.status? // empty' "$tmp/addkey" 2>/dev/null)
  if [[ $code == 2?? ]] && [ "$status" = OK ]; then
    sport=$(jq -r '.server_port // empty' "$tmp/addkey")
    skey=$(jq -r '.server_key // empty' "$tmp/addkey")
    peer_ip=$(jq -r '.peer_ip // empty' "$tmp/addkey")
    if write_peer "$cn" "$ip" "$sport" "$skey" "$peer_ip" "$tmp/private.key"; then
      log "registered with $cn ($ip)"
      return 0
    fi
    log "WARN: $cn accepted the key but answered malformed peer data; trying the next server, if any"
    return 1
  fi
  # Only the HTTP code and a short word-like status are shown, never the provider's response body.
  [[ $status =~ ^[A-Za-z_]{1,24}$ ]] || status=""
  log "WARN: $cn rejected the key (HTTP $code${status:+, status $status}); trying the next server, if any"
  return 1
}

# dedicated_ip : which server holds the dedicated IP in DIP_FILE -> "cn ip" on stdout. The DIP token, like the
# login token, only travels in files: the request body and an Authorization header read with -H @file.
dedicated_ip() {
  local code rc st cn ip exp
  tr -d '\r\n' < "$DIP_FILE" > "$tmp/dip"
  [[ $(cat "$tmp/dip") =~ ^[A-Za-z0-9]{1,64}$ ]] || die 2 "the dedicated IP token in $DIP_FILE is malformed"
  printf 'Authorization: Token %s\n' "$(cat "$tmp/token")" > "$tmp/auth.hdr"
  jq -cn --rawfile t "$tmp/dip" '{tokens: [$t]}' > "$tmp/dip.json"
  code=$(pia_req "$tmp/dipinfo" -X POST -H "@$tmp/auth.hdr" -H 'Content-Type: application/json' \
           --data-binary "@$tmp/dip.json" "$DIP_URL")
  rc=$?
  [ "$rc" = 0 ] || die 9 "PIA dedicated IP lookup unreachable (curl exit $rc). Possibly no internet or DNS from the container"
  case "$code" in
    2??) ;;
    429|5??) die 9 "PIA dedicated IP lookup temporarily unavailable (HTTP $code)" ;;
    *) die 3 "PIA refused the dedicated IP lookup (HTTP $code). Next: check the dedicated IP token (secrets/pia_dip_token)" ;;
  esac
  st=$(jq -r '.[0].status? // empty' "$tmp/dipinfo" 2>/dev/null)
  [ "$st" = active ] || {
    case "$st" in expired|invalid) ;; "") st=none ;; *) st=unrecognised ;; esac   # never echo the provider's text
    die 3 "PIA does not accept the dedicated IP token (status '$st'; expired?). Next: renew it and replace secrets/pia_dip_token"
  }
  cn=$(jq -r '.[0].cn // empty' "$tmp/dipinfo")
  ip=$(jq -r '.[0].ip // empty' "$tmp/dipinfo")
  is_name "$cn" && is_ipv4 "$ip" || die 2 "PIA answered malformed dedicated IP details"
  exp=$(jq -r '.[0].dip_expire // empty' "$tmp/dipinfo")
  if [[ $exp =~ ^[0-9]+$ ]]; then exp=$(date -u -d "@$exp" '+%Y-%m-%d' 2>/dev/null); else exp=""; fi
  log "dedicated IP $ip ($cn)${exp:+, valid until $exp}"
  echo "$cn $ip"
}

# login: PIA credentials -> $tmp/token
login() {
  local code rc
  tr -d '\r\n' < "$USER_FILE" > "$tmp/user"
  tr -d '\r\n' < "$PASS_FILE" > "$tmp/pass"
  code=$(pia_req "$tmp/login" -X POST --data-urlencode "username@$tmp/user" --data-urlencode "password@$tmp/pass" \
           "$TOKEN_URL")
  rc=$?
  [ "$rc" = 0 ] || die 9 "PIA login unreachable (curl exit $rc). Possibly no internet, DNS or a blocked Setup window"
  case "$code" in
    2??) ;;
    429|5??) die 9 "PIA login temporarily unavailable (HTTP $code)" ;;
    *) die 3 "PIA refused the login (HTTP $code). Impact: no Tunnel, the container stops. Next: check the PIA username and password secrets (not retried, to avoid locking the account)" ;;
  esac
  jq -j '.token // empty' "$tmp/login" > "$tmp/token" 2>/dev/null
  [ -s "$tmp/token" ] || die 3 "no token in PIA's login response. Next: check the PIA username and password secrets"
}

register() {
  [ -r "${USER_FILE:-}" ] && [ -r "${PASS_FILE:-}" ] || die 2 "PIA credentials not readable (USER_FILE / PASS_FILE). Next: create the pia_user and pia_pass secrets (see README, Deploy)"
  local dip=""
  if [ -e "${DIP_FILE:-}" ]; then
    [ -r "$DIP_FILE" ] || die 2 "dedicated IP token $DIP_FILE not readable"
    dip=1
    # LOC, if set, only reserves its Domain list folder for the Default exit; tunnel.sh up says so once.
  else
    [ -n "${LOC:-}" ] || die 2 "LOC (PIA region id) not set. Next: set LOC, or add a wg_conf secret for TUNNEL=wireguard"
  fi
  umask 077
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT

  # Login. Credentials and tokens only ever travel in files, never in arguments (visible in ps) or logs. During
  # `tunnel.sh up` the token is kept in PIA_TOKEN_FILE, so several PIA Exits log in once.
  local code rc
  if [ -n "${PIA_TOKEN_FILE:-}" ] && [ -s "$PIA_TOKEN_FILE" ]; then
    cp "$PIA_TOKEN_FILE" "$tmp/token"
    log "reusing this start's PIA login"
  else
    login
    [ -z "${PIA_TOKEN_FILE:-}" ] || install -D -m 600 "$tmp/token" "$PIA_TOKEN_FILE" \
      || log "WARN: cannot keep the PIA login in $PIA_TOKEN_FILE; the next Exit logs in again"
  fi

  # Server list: first line JSON, then a blank line, then the base64 signature over the JSON. With a dedicated IP it
  # only gives the WireGuard port.
  code=$(pia_req "$tmp/list" "$LIST_URL") && [[ $code == 2?? ]] || die 9 "server list unreachable (HTTP $code)"
  head -n1 "$tmp/list" | tr -d '\n' > "$tmp/list.json"
  tail -n +3 "$tmp/list" | base64 -d > "$tmp/list.sig" 2>/dev/null
  openssl dgst -sha256 -verify "$LIST_KEY" -signature "$tmp/list.sig" "$tmp/list.json" >/dev/null 2>&1 \
    || die 4 "server list signature does not verify against $LIST_KEY. Possibly a tampered or intercepted download, or PIA rotated its key (update the image)"
  port=$(jq -r '.groups.wg[0].ports[0]' "$tmp/list.json")
  is_port "$port" || die 4 "server list without a WireGuard port"

  # Register a fresh key: TLS pinned to PIA's CA, connecting to the server's IP under its name.
  wg genkey > "$tmp/private.key"
  pub=$(wg pubkey < "$tmp/private.key")
  local cn ip
  if [ -n "$dip" ]; then
    local found
    found=$(dedicated_ip) || exit $?
    read -r cn ip <<<"$found"
    # The dedicated server takes the DIP token as basic auth, written to a curl config file rather than an argument.
    printf 'user = "dedicated_ip_%s:%s"\n' "$(cat "$tmp/dip")" "$ip" > "$tmp/dip.cfg"
    add_key "$cn" "$ip" --config "$tmp/dip.cfg" && return 0
    die 5 "the dedicated IP server $cn did not accept the key"
  fi
  local servers
  servers=$(jq -r --arg loc "$LOC" '.regions[] | select(.id == $loc) | .servers.wg // [] | .[] | "\(.cn) \(.ip)"' "$tmp/list.json")
  [ -n "$servers" ] || die 2 "region '$LOC' unknown or without WireGuard servers. Next: check LOC against PIA's region ids"
  while read -r cn ip; do
    add_key "$cn" "$ip" --data-urlencode "pt@$tmp/token" && return 0
  done < <(shuf <<<"$servers")
  die 5 "no WireGuard server in '$LOC' accepted the key"
}

case "${1:-}" in
  register) register ;;
  *) echo "usage: pia.sh register" >&2; exit 2 ;;
esac
