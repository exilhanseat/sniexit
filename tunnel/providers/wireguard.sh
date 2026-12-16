#!/bin/bash
# Tunnel provider for any WireGuard server (TUNNEL=wireguard): Mullvad, Proton, AirVPN, your own VPS... See tunnel.sh
# for the exit codes and tunnel/lib.sh for the Peer description this leaves behind.
#   wireguard.sh register  read the wg-quick style configuration WG_CONF (default /run/secrets/wg_conf) and turn it
#                          into the Peer description: [Interface] PrivateKey and the first IPv4 Address, the one
#                          [Peer]'s PublicKey, Endpoint (IPv4 address or host name, resolved now) and PresharedKey.
# Other keys (DNS, MTU, AllowedIPs, PostUp, ...) are ignored with a log line: routing, DNS and the firewall are
# sniexit's own. Anything malformed is a configuration error (exit 2); an endpoint name that does not resolve may be
# temporary (exit 9).
set -u
LIB=${SNIEXIT_LIB:-/usr/local/lib/sniexit}
# shellcheck source=tunnel/lib.sh
. "$LIB/lib.sh"
CONF=${WG_CONF:-/run/secrets/wg_conf}

trim() { local s=$1; s=${s#"${s%%[![:space:]]*}"}; printf '%s' "${s%"${s##*[![:space:]]}"}"; }

register() {
  [ -r "$CONF" ] || die 2 "WireGuard configuration not readable: $CONF (WG_CONF). Next: create the wg_conf secret (see README, Deploy)"
  umask 077
  local section="" peers=0 line key value item priv="" addr="" pub="" psk="" endpoint="" ignored=()
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(trim "${line%%#*}")
    [ -n "$line" ] || continue
    if [[ $line =~ ^\[([A-Za-z]+)\]$ ]]; then
      section=${BASH_REMATCH[1],,}
      [ "$section" = peer ] && peers=$((peers + 1))
      [ "$section" = interface ] || [ "$section" = peer ] || die 2 "unknown section [$section] in $CONF"
      continue
    fi
    [[ $line == *=* ]] || die 2 "not a 'Key = value' line in $CONF (line text not shown, it may hold a key)"
    key=$(trim "${line%%=*}"); key=${key,,}
    value=$(trim "${line#*=}")
    case "$section/$key" in
      interface/privatekey) priv=$value ;;
      interface/address)
        if [ -z "$addr" ]; then
          for item in ${value//,/ }; do item=${item%/*}; is_ipv4 "$item" && { addr=$item; break; }; done
        fi ;;
      peer/publickey) pub=$value ;;
      peer/presharedkey) psk=$value ;;
      peer/endpoint) endpoint=$value ;;
      /*) die 2 "'$key' outside any section in $CONF" ;;
      *) ignored+=("$key") ;;
    esac
  done < "$CONF"

  [ "$peers" = 1 ] || die 2 "$CONF must have exactly one [Peer] section (found $peers)"
  is_wgkey "$priv" || die 2 "no valid [Interface] PrivateKey in $CONF"
  [ -n "$addr" ] || die 2 "no IPv4 [Interface] Address in $CONF (sniexit is IPv4 only)"
  is_wgkey "$pub" || die 2 "no valid [Peer] PublicKey in $CONF"
  [ -z "$psk" ] || is_wgkey "$psk" || die 2 "invalid [Peer] PresharedKey in $CONF"
  [[ $endpoint =~ ^([^:]+):([0-9]+)$ ]] || die 2 "no [Peer] Endpoint as host:port in $CONF (IPv6 endpoints are not supported): '$endpoint'"
  local host=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]} ip
  is_port "$port" || die 2 "invalid Endpoint port in $CONF: $port"
  if is_ipv4 "$host"; then
    ip=$host
  else
    is_name "$host" || die 2 "invalid Endpoint host in $CONF: $host"
    ip=$(dig +short +time=3 +tries=2 "$host" A 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1)
    [ -n "$ip" ] || die 9 "cannot resolve the Endpoint host $host"
    log "Endpoint $host -> $ip"
  fi
  [ "${#ignored[@]}" -eq 0 ] || log "ignored in $CONF (sniexit handles these itself): ${ignored[*]}"

  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  printf '%s\n' "$priv" > "$tmp/private.key"
  [ -z "$psk" ] || printf '%s\n' "$psk" > "$tmp/preshared.key"
  write_peer "$host" "$ip" "$port" "$pub" "$addr" "$tmp/private.key" ${psk:+"$tmp/preshared.key"} \
    || die 2 "could not write the Peer description from $CONF"
  log "configured for $host ($ip:$port), tunnel address $addr"
}

case "${1:-}" in
  register) register ;;
  *) echo "usage: wireguard.sh register" >&2; exit 2 ;;
esac
