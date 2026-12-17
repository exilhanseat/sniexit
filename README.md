# sniexit

[![CI](https://github.com/exilhanseat/sniexit/actions/workflows/ci.yml/badge.svg)](https://github.com/exilhanseat/sniexit/actions/workflows/ci.yml)

**sniexit** sends connections for selected domains through one or more WireGuard Tunnels. It runs Smart DNS
and an SNI proxy in one container. Point a device at sniexit for DNS, or [forward selected domains from your
resolver](#use-it-from-your-resolver-recommended). Clients need no WireGuard software.

For a listed name, sniexit answers an A query with this host's External IP. The proxy then connects to the real
server through the selected Exit. For other names, sniexit asks the Upstream through the Default exit and the
client connects directly.

[Deploy](#deploy) · [Upgrade](#upgrade) · [Configuration](#configuration) · [Operate](#operate) · [Troubleshooting](#troubleshooting)

- Exit through **Private Internet Access (PIA)** WireGuard servers in any PIA region, picked and registered
  automatically, or through **any WireGuard server** from its configuration file (Mullvad, Proton VPN, AirVPN, your
  own VPS, …).
- **Several regions at once**: each Domain list folder can leave through its own exit, e.g. beIN from the
  Philippines and a Swiss channel from Switzerland (see [Several exits](#several-exits)).
- **[Automatic Domain list reload](#operate)** is on by default. Use `!name` to exclude a subtree and a more
  specific entry to include part of it again.
- **[DNS over TLS](#dns-over-tls)** and **[DNS over HTTPS](#dns-over-https)** share your certificate pair.
  Renew it on the host; sniexit picks up replacements without restarting.
- **[Prometheus metrics](#metrics)**, **[SNI access logs](#access-log)** and **[Default exit country warnings](#default-exit-country)**
  are optional and off by default.
- After setup, the **[Egress policy](#egress-policy-and-reply-routing)** permits only WireGuard traffic and replies
  to clients outside the Tunnels. A failed Tunnel triggers a container restart.
- Only **Allowed clients** (IPv4 addresses, CIDRs, DynDNS names) reach DNS and the proxies; the proxies forward only
  names on your Domain list.
- **Ready-made Domain lists** in [`examples/`](examples/) for beIN SPORTS CONNECT, Netflix, YouTube, Zattoo and
  other services, plus one to check the exit's country.
- Built from the official Alpine image with its own small scripts and configuration (dnsdist, nginx, WireGuard,
  nftables); `linux/amd64` and `linux/arm64` images.

See the [glossary](GLOSSARY.md) and [architecture decisions](docs/adr/).

## How it works

```
 DNS :53 / DoT :853 / DoH :8531  →  dnsdist  →  most specific Domain list entry
                                               ├─ listed: A → EXTERNAL_IP; other types → empty
                                               └─ excluded or unlisted → Upstream via Default exit

 HTTPS :443 / HTTP :80  →  nginx  →  listed host  →  selected Exit (wg0, wg1, …)  →  real host
```

The diagram uses host ports. Only DNS and HTTPS proxy traffic are published by default.
`supervisor.sh` validates optional listener settings, then starts the services in this order:

1. **Egress policy, Setup window open** (`egress/egress.sh setup`): only DNS and PIA's login and key registration
   (TCP 443/1337) may leave outside the tunnel, plus WireGuard to the one server being connected to
   (`egress.sh endpoint`, called by the tunnel for each server it tries).
2. **Tunnel** (`tunnel/tunnel.sh up`): the provider (`TUNNEL`) produces the server to connect to:
   `tunnel/providers/pia.sh` logs in to PIA, checks the signed server list and registers a fresh key;
   `tunnel/providers/wireguard.sh` reads your WireGuard configuration. Then `wg0` and routes, the same for both. Failures
   that may be temporary are retried for up to `TUNNEL_TIMEOUT` per Exit. Each independent Exit gets another
   Tunnel (`wg1`, …). Once all are up, Smart DNS and the Probe use the same list of running Exits.
3. **Egress policy, closed** (`egress/egress.sh closed`): from now on only the encrypted WireGuard traffic and replies
   to clients leave outside the tunnel.
4. **Smart DNS**: the Domain list watch takes a baseline before dnsdist loads the lists. nginx starts with the
   published map. Background checks refresh Allowed clients and, when TLS is enabled, watch for renewed certificates.
5. **Tunnel watch**: `probe.sh tunnel` every `MONITOR_INTERVAL`. A check fails only if `PROBE_TARGET` does not answer
   a ping through the tunnel and the last WireGuard handshake is older than 180 s, so an exit that drops ICMP does
   not restart a working tunnel. After `MONITOR_RETRIES` failures in a row, or when
   a supervised component exits, the container stops with exit 1 and Docker starts it fresh with a new tunnel (ADR-0002). A dead
   tunnel is noticed 1 to 4 minutes after it fails (depending on how recent its last handshake was); the restart then
   takes about 30 s. With several exits, any one of them failing restarts the container (ADR-0006).
6. **Optional country check**: `EXPECTED_COUNTRY` starts a separate check at startup and every six hours.
   Its result never changes health or routing.

## Deploy

Requirements: a Linux host with kernel WireGuard (Linux 5.6 or later; not OpenVZ/LXC, see ADR-0004), Docker with
Compose (or Podman), a PIA account or another WireGuard server, and ports 53 and 443 free on the host. That can be a
VPS, or a Raspberry Pi or home server for clients on your own network.

**Port 53 and systemd-resolved** (Ubuntu and other hosts that run it): it usually holds port 53
(`sudo ss -lunp 'sport = :53'` shows `systemd-resolve`), and `docker compose up` then fails with "address already in
use". Turn its stub listener off and let the host use systemd-resolved's own upstream list instead:

```bash
sudo mkdir -p /etc/systemd/resolved.conf.d
printf '[Resolve]\nDNSStubListener=no\n' | sudo tee /etc/systemd/resolved.conf.d/sniexit.conf
sudo ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf && sudo systemctl restart systemd-resolved
```

**1. Files.** Copy `compose.yaml` and `.env.example` from this repository, then next to them:

```bash
mkdir -p secrets domains.d && chmod 755 domains.d
cp .env.example .env              # set EXTERNAL_IP and ALLOWED_CLIENTS
```

**2. The Tunnel**, one of:

- **PIA:** put your credentials into `secrets/` and set `LOC` in `.env` to the region id
  (`regions[].id` in https://serverlist.piaservers.net/vpninfo/servers/v6, e.g. `philippines`):

  ```bash
  echo -n 'PIA_USERNAME' > secrets/pia_user; echo -n 'PIA_PASSWORD' > secrets/pia_pass; chmod 600 secrets/*
  ```

  **Dedicated IP** (a PIA add-on: an exit address only you use, which streaming services block less often than
  PIA's shared ones): also put its token into `secrets/`. sniexit then always connects to that server, and `LOC` is
  not needed to choose it. (If you set `LOC` anyway it only reserves the folder of that name for the Default exit, see
  "Several exits"; startup warns.) When the dedicated IP expires the Tunnel stops with exit 3.

  ```bash
  echo -n 'DIP…' > secrets/pia_dip_token; chmod 600 secrets/pia_dip_token
  ```

- **Any other WireGuard server:** download a WireGuard configuration for the exit you want from your provider (or
  write one for your own server), save it as `secrets/wg_conf`, and in `.env` uncomment `TUNNEL=wireguard` and delete
  the `LOC` line (the exit is wherever that server is; a `LOC` left in only reserves a folder name, see "Several exits"):

  ```bash
  cp ~/Downloads/provider-ch-zurich.conf secrets/wg_conf; chmod 600 secrets/wg_conf
  ```

  sniexit takes from it the `[Interface]` `PrivateKey` and first IPv4 `Address`, and the `[Peer]` `PublicKey`,
  `Endpoint` (IPv4 address or host name, any port) and `PresharedKey`. Everything else (`DNS`, `AllowedIPs`, `MTU`,
  `PostUp`, …) is ignored with a log line: sniexit routes all tunnel traffic itself, resolves names through the
  tunnel and keeps its own firewall. The configuration must have exactly one `[Peer]`. The exit is fixed: a restart
  connects to the same server again.

  **Your own server** must pass the tunnel's traffic on to the internet: IP forwarding on
  (`net.ipv4.ip_forward=1`) and NAT for the tunnel's addresses out of its public interface (for example
  `PostUp = iptables -t nat -A POSTROUTING -s 10.0.0.0/24 -o eth0 -j MASQUERADE` in the server's own configuration).
  Without that the handshake works but nothing gets through, and sniexit stops with exit 7.

**3. The Domain list.** `domains.d/` holds your `*.lst` files, one name per line. The image ships no list; `examples/`
has ready-made ones, listed with the region to pick in [`examples/README.md`](examples/README.md). For example:

```bash
base=https://raw.githubusercontent.com/exilhanseat/sniexit/main/examples
curl -fsSL -o domains.d/geo-check.lst $base/geo-check.lst   # check the exit's country
curl -fsSL -o domains.d/bein.lst $base/bein.lst             # beIN SPORTS CONNECT (Philippines exit, e.g. LOC=philippines)
```

**4. Start:**

```bash
docker compose up -d && docker compose logs -f    # pulls ghcr.io/exilhanseat/sniexit:latest
```

**Ports.** Publish only the services you use and restrict host firewall access to your clients.
For optional services, enable the listener and add or uncomment its mapping in `compose.yaml`.

| Service | Host → container | How to enable |
|---|---|---|
| Plain DNS | `53 → 5300` UDP and TCP | Published by default |
| SNI proxy | `443 → 8443` TCP | Published by default |
| HTTP proxy | `80 → 8080` TCP | Add `"80:8080/tcp"` for plain HTTP |
| [DNS over TLS](#dns-over-tls) | `853 → 8530` TCP | Supply `secrets/tls_cert` and `secrets/tls_key` |
| [DNS over HTTPS](#dns-over-https) | `8531 → 8531` TCP | Supply the same pair and set `DOH=1`; use `/dns-query` |
| [Prometheus metrics](#metrics) | `9153 → 9153` TCP (example) | Set `METRICS_PORT=9153`; scrape `/metrics` |

A successful start ends with these lines (with PIA; with `TUNNEL=wireguard` the first line names the `Endpoint` from
`wg_conf`, e.g. `up: vpn.example.net (198.51.100.7:51820)`):

```
[tunnel] up: Server-… (217.145.74.…:1337), tunnel address 10.…
[egress] Setup window closed: untunnelled only WireGuard to …:1337 and replies to clients
[supervisor] Smart DNS started (mode=all)
[allowed-clients] ready: 127.0.0.0/8 <home address> 127.0.0.1 172.16.0.0/12
```

## Upgrade

Compare your deployment with the current [`compose.yaml`](compose.yaml) and [`.env.example`](.env.example).
Keep your existing `.env`, `secrets/` and `domains.d/`. Copy any new environment entries and port mappings
you want into your Compose file. If you pin the image, select a tag that includes the features you need.

```bash
docker compose pull
docker compose up -d
docker exec sniexit status
```

Domain list edits now apply automatically. To require manual reloads, add `DOMAIN_LIST_WATCH: "0"` under
`services.sniexit.environment` before upgrading. Review any `!name` lines: they now exclude a subtree.
An older image will ignore those exclusions on rollback, so a listed parent can match those names again.

## Several exits

By default every listed name leaves through the one tunnel set by `LOC` (or `TUNNEL=wireguard`): the **Default
exit**. To send some lists out through another region as well, put them into a subfolder of `domains.d/` named after
that **Exit**. Each independent Exit gets one Tunnel at startup:

```
domains.d/
├── geo-check.lst            # Default exit (LOC=philippines)
├── bein.lst                 # Default exit
├── swiss/srf.lst            # Exit "swiss": the PIA region with that id (Switzerland)
└── zurich/zattoo.lst        # Exit "zurich": the WireGuard server in secrets/wg_conf.zurich
```

- **A folder is a PIA region** (its name is the region id, as for `LOC`; PIA logs in once for all of them), unless
  `secrets/wg_conf.<folder>` exists: then it is that WireGuard server. Providers can be mixed. A PIA dedicated IP
  applies to the Default exit only.
- **`LOC` also names the Default exit's folder, whatever the Provider.** An explicit, non-empty `LOC` reserves
  `domains.d/<LOC>/` for the Default exit: its lists leave through the Default exit and no extra tunnel is started,
  even with a PIA dedicated IP or `TUNNEL=wireguard` (where `LOC` does not choose the server), and even when
  `secrets/wg_conf.<LOC>` exists. Startup then warns instead of stopping: that `LOC` only reserves the folder, and/or
  that the secret is shadowed and not used. To make the folder an independent Exit, remove `LOC` (or choose another)
  and run `docker compose up -d`. Without `LOC` every folder is resolved on its own as above: a PIA region, or its WireGuard secret. PIA
  Exits still need the PIA credentials; a regional PIA Default exit still needs `LOC` to pick its server.

  | Default exit | `LOC=ch`, folder `ch/` | `LOC` unset, folder `ch/` |
  |---|---|---|
  | PIA region | Default exit (shadowed `wg_conf.ch`: warning) | startup stops: no region for the Default exit |
  | PIA dedicated IP | Default exit; warning: `LOC` only reserves the folder (and the shadowed secret) | PIA region `ch`, or WireGuard if `wg_conf.ch` exists |
  | `TUNNEL=wireguard` | as dedicated IP | as dedicated IP |

  Adding `domains.d/<LOC>/` while running needs no restart: it uses the running Default exit.
- **Folder names:** 1–32 lower-case letters, digits, `_` or `-`; folders readable by others, like `domains.d/`. Any
  other name, or an unknown PIA region, stops startup (exit 2), as does an Exit whose tunnel cannot be built.
- **Every tunnel needs its own address:** some providers put the same `Address` (e.g. `10.2.0.2/32`) into every
  configuration. Exits are told apart by it, so two tunnels with the same one stop startup (exit 2).
- **Adding an independent Exit needs a restart** (`docker compose restart`). Until then, reloads warn and skip
  that folder. Removing a folder drops its entries on reload, but its Tunnel stays up until the next restart.
  Recreating a folder for a running Exit or adding the `LOC` alias takes effect on [reload](#operate).
- **A name in lists of two exits:** the Default exit wins, otherwise the alphabetically first folder, with a warning.
  A more specific name wins over a shorter one (`video.example.com` in one folder, `example.com` in another).
- **What goes through an Exit:** the proxied connections for its names. DNS for unlisted names, and the proxies' own
  lookups of the real servers' addresses, always use the Default exit, so a CDN may hand out servers near the
  Default exit for an Exit's names. Sites usually decide the region by the connecting address, which is the Exit's.
- **Never the wrong region:** an Exit's connections can only use its own tunnel. If that tunnel fails they fail too,
  and the container restarts within a few minutes.
- **One list of what runs:** once every tunnel is up, `tunnel.sh` writes `/run/tunnel/exits` (the Default exit with its
  folder alias, then each Exit in name order). Smart DNS and the Probe read that list instead of reconstructing it
  from `LOC`. If the file is malformed, Smart DNS warns and skips all folders, including the alias. The Probe fails
  and repeated failures trigger a restart. If the file is absent, compatibility mode checks `wg0` alone and skips
  all folders. In both cases top-level lists still use the Default exit.
- `status` lists each Exit (`exit:swiss=up(Server-…)`); startup logs `Exit swiss: wg1` and its `up:` line.

## Use it from your resolver (recommended)

If your network already has a resolver such as AdGuard Home, Pi-hole or dnsmasq, keep it as every client's DNS server
and forward only the listed names to sniexit. Every other name then never touches sniexit or the tunnel, which matters:
sniexit resolves unlisted names through the tunnel, so pointing all of a client's DNS at it makes CDNs pick servers
near the exit region for everything, not just the sites you meant.

| Resolver | Forward `example.com` (and its subdomains) to sniexit at `203.0.113.10` |
|---|---|
| AdGuard Home | Upstream DNS servers: `[/example.com/]203.0.113.10` |
| Pi-hole v6 | Settings → All settings → Miscellaneous → `misc.dnsmasq_lines`: `server=/example.com/203.0.113.10` |
| dnsmasq | `server=/example.com/203.0.113.10` |

Allow the resolver's source address for DNS and the devices' source addresses for proxy connections.
If they share a public address, one entry in `ALLOWED_CLIENTS` covers both.

## Configuration

The supplied `compose.yaml` reads `EXTERNAL_IP`, `ALLOWED_CLIENTS`, `TUNNEL`, `LOC`, `ACCESS_LOG`, `DOH`,
`METRICS_PORT` and `EXPECTED_COUNTRY` from `.env`. For other settings, add the variable directly under
`services.sniexit.environment` in `compose.yaml`. Run `docker compose up -d` after changing the environment or
port mappings. `docker compose restart` reuses the old container settings.

| Variable | Default | Meaning |
|---|---|---|
| `EXTERNAL_IP` | required | Public address of this host; every spoofed answer carries it. |
| `ALLOWED_CLIENTS` | required | Comma-separated IPv4 addresses, CIDRs or DynDNS names allowed to use DNS and the proxies. Everyone else is dropped by the firewall. |
| `ALLOW_OPEN_ACCESS` | unset | `1` accepts `ALLOWED_CLIENTS` ranges wider than /8 (e.g. `0.0.0.0/0`). Without it the container refuses to start with them: an open resolver gets abused for DNS amplification within hours. |
| `TUNNEL` | `pia` | Tunnel provider: `pia` (PIA servers, picked and registered automatically) or `wireguard` (the server in `WG_CONF`). |
| `LOC` | required for regional PIA | PIA region id (`regions[].id` in https://serverlist.piaservers.net/vpninfo/servers/v6). With a dedicated IP or `TUNNEL=wireguard`, a valid `LOC` only reserves `domains.d/<LOC>/` for the Default exit (see [Several exits](#several-exits)). |
| `DOMAIN_LIST_WATCH` | `1` (on) | Automatically [reload Domain lists](#operate) after edits. Set to `0` for manual reloads only. |
| `DIP_FILE` | `/run/secrets/pia_dip_token` | With `TUNNEL=pia`: PIA dedicated IP token (`secrets/pia_dip_token`). If the file exists, the Tunnel uses that dedicated server only. |
| `WG_CONF` | `/run/secrets/wg_conf` | With `TUNNEL=wireguard`: the WireGuard configuration file (`secrets/wg_conf`). |
| `TLS_CERT` / `TLS_KEY` | `/run/secrets/tls_cert` / `/run/secrets/tls_key` | Certificate chain and private key (PEM) for [DNS over TLS](#dns-over-tls). If neither file exists and neither variable is set, the listener is off. |
| `DOH` | unset (off) | `1` also serves [DNS over HTTPS](#dns-over-https) on container port `8531` at `/dns-query`, with the same certificate pair as DNS over TLS. Without a pair the container refuses to start. |
| `DISCOVERY_SUFFIXES` | empty (off) | Comma-separated suffixes; unlisted names queried under them are logged once as `DISCOVER`. |
| `ACCESS_LOG` | unset (off) | `1` logs one JSON record per completed SNI proxy session to the container log, refusals included. See [Access log](#access-log). |
| `METRICS_PORT` | unset (off) | Container TCP port (1024–65535) that serves Prometheus metrics at `/metrics` to Allowed clients and loopback. Unset: no listener. Publishing the port is separate. See [Metrics](#metrics). |
| `EXPECTED_COUNTRY` | unset (off) | Two-letter country code (`DE`, any case) the Default exit's traffic should appear from. Checked at startup and every 6 h; a mismatch is logged and changes nothing else. See [Default exit country](#default-exit-country). |
| `MONITOR_INTERVAL` / `MONITOR_RETRIES` | `20` s / `3` | Tunnel watch interval and failures before a restart. |
| `TUNNEL_TIMEOUT` | `240` s | How long startup retries temporary failures per Exit. |
| `KEEPALIVE` | `25` s | WireGuard persistent keepalive. |
| `ALLOWED_CLIENTS_REFRESH` | `900` s | How often DynDNS names are resolved again. |
| `SNI_RESOLVER` | `127.0.0.1:5301` | Resolver nginx uses for the real addresses of proxied hosts. The default is dnsdist's own loopback listener, which answers from the Upstream (encrypted, through the tunnel, cached). |
| `PROBE_TARGET` | `1.1.1.1` | Address pinged through each Tunnel at startup and when its handshake is stale. |

Secrets: `compose.yaml` mounts `secrets/` read-only at `/run/secrets`: `pia_user` and `pia_pass` for PIA (and
optionally `pia_dip_token`), `wg_conf` for `TUNNEL=wireguard`, `wg_conf.<exit>` for a WireGuard Exit, and
`tls_cert` and `tls_key` for DNS over TLS. `ALLOWED_CLIENTS` in `compose.yaml` also contains
`127.0.0.1` and `172.16.0.0/12`: queries from the host itself arrive from the Docker bridge.

## DNS over TLS

Optional, off by default. Plain DNS on port 53 and the SNI proxy on 443 are unchanged either way. When a certificate
and its key are supplied, Smart DNS also answers DNS over TLS (RFC 7858) on container port `8530`, with the same
Allowed clients, Spoof, Discovery and Upstream behaviour as plain DNS. You bring the certificate; the container does
no ACME and no issuance.

1. Put the certificate chain (leaf first, PEM) and its unencrypted private key (PEM) next to your other secrets:

   ```bash
   cp fullchain.pem secrets/tls_cert; cp privkey.pem secrets/tls_key; chmod 600 secrets/tls_cert secrets/tls_key
   ```

   Use a certificate whose name your clients will connect to (for example `dns.example.org`, pointing at the
   host's address). `compose.yaml` already mounts `secrets/` at `/run/secrets`; `TLS_CERT` and `TLS_KEY` override the
   two paths. The files are read by the container's root, not by dnsdist, so mode 600 is enough. Keep the key out of images, logs and version control; sniexit never prints it.
2. Publish the port: uncomment `"853:8530/tcp"` in `compose.yaml` (host port 853 is the standard DoT port) and open
   TCP 853 for your clients in the host firewall. The Egress policy admits the port to Allowed clients only, and
   Reply routing sends answers back out of the interface the query came in on, as for plain DNS.
3. `docker compose up -d`. The log shows `INFO [DoT] DNS over TLS enabled on container port 8530 (certificate
   expires …)`.

Neither file present and neither variable set: no listener, nothing in the log. One of the two, or a pair that is
unreadable, not PEM, an encrypted key, or a key that does not match the certificate, stops startup with an
`ERROR [DoT]` line naming the file (never its contents) and the fix. An expired certificate only warns.

**Clients.** Configure the client's private DNS or resolver with the certificate's name and port 853: Android
"Private DNS" `dns.example.org`; systemd-resolved `DNS=203.0.113.10#dns.example.org` with `DNSOverTLS=yes`; Unbound
`forward-tls-upstream: yes` with `forward-addr: 203.0.113.10@853#dns.example.org`. Check from an Allowed client:

```bash
dig +tls +tls-ca +tls-hostname=dns.example.org @203.0.113.10 example.com    # use +tls-ca=<ca.pem> for a private CA
```

The client must verify the name; a certificate for another name fails verification. The same advice as
[above](#use-it-from-your-resolver-recommended) applies: forward only the listed names if you can.

**Renewal.** Renew the certificate with your own tool (certbot, acme.sh, a private CA) on the host; the container
adopts the new pair by itself, with no restart and no interruption of DNS. It compares the content of the two files
every 2 seconds. A change counts once it has stayed the same for two checks, so a renewal that replaces the
certificate and then the key is judged as a pair, not half way. A new pair is checked as at startup (readable, PEM
certificate, unencrypted PEM key, key belongs to certificate) and only then given to dnsdist, which uses it for
**new** TLS connections. Connections that are open keep the certificate they started with until they end; plain DNS and
the SNI proxy are not touched. The log shows `INFO [DoT] adopted the renewed DNS over TLS certificate for new
connections (serial …, expires …)`; check with `openssl s_client -connect <host>:853 -servername dns.example.org`.

- **A bad replacement never replaces a good pair.** A mismatched, unreadable, missing, non-PEM or encrypted
  pair leaves the previous pair active and logs one `WARN [DoT] the replaced DNS over TLS certificate and key were not
  adopted: …` naming the files and the problem (never any key data). Nothing is retried or logged again while the
  files stay as they are; correcting them (or putting the old pair back) is a change like any other and is adopted
  without further steps. Until then the previous certificate keeps serving, so watch its expiry date.
- **Unchanged files:** idle checks read the files without reloading or logging. A timestamp change alone has no effect.
- **Temporary failures:** if staging fails or dnsdist does not acknowledge the reload, the watch retries at
  intervals of at least 5 seconds. It logs a warning on failure and reports recovery.
- **Mounts.** The container sees a file only through its mount, so how you replace it matters:
  - Mount the **directory** that holds the pair (for example `./tls:/run/secrets/tls:ro` with `TLS_CERT=/run/secrets/tls/fullchain.pem`
    and `TLS_KEY=/run/secrets/tls/privkey.pem`), and replace files by renaming new ones over the old ones. Both
    atomic replacement and in-place writing are seen. Symbolic links work if their targets are inside the mount, so a
    certbot `live/` directory works when you mount `/etc/letsencrypt` and point `TLS_CERT` and `TLS_KEY` into it.
  - A **single file** mounted on its own (a Compose file secret, or `-v file:/run/secrets/tls_cert`) is bound to the
    host file's inode. Rewriting the file **in place** (`cat new > tls_cert`) is seen; replacing it by **rename**
    (`mv new tls_cert`, what most renewal tools do) is not: the container keeps the old file until it is restarted.
    Mount the directory instead.
  - Make the replacement readable by the container's root as before (mode 600 is enough). dnsdist itself reads a copy
    the container makes for it under `/run/sniexit-tls`: owned by root, outside the directory dnsdist can write, and
    read-only for dnsdist (group read, mode 640 / 750). It is recreated at every start.

## DNS over HTTPS

Optional, off by default, and a second opt-in on top of [DNS over TLS](#dns-over-tls): supplying a certificate turns on
DoT only. With `DOH=1` Smart DNS also answers DNS over HTTPS (RFC 8484, HTTP/2) on container port `8531`, at the path
`/dns-query`, with the **same** certificate pair, the same Allowed clients, the same Spoof and Upstream and the same
Reply routing as plain DNS and DoT. It has a port of its own: the SNI proxy keeps `443` and is not touched, there is no
sharing of one listener, no second certificate and no ACME. Port `8532` is reserved for metrics and is not used here.

1. Supply the pair as for DoT (`secrets/tls_cert`, `secrets/tls_key`, or `TLS_CERT` and `TLS_KEY`).
2. Set `DOH=1` (add `DOH=1` to `.env`; `compose.yaml` passes it on) and publish the port: uncomment `"8531:8531/tcp"`
   in `compose.yaml` and open TCP 8531 for your clients in the host firewall. The Egress policy admits the port to
   Allowed clients only; strangers are dropped silently.
3. `docker compose up -d`. The log shows `INFO [DoH] DNS over HTTPS enabled on container port 8531 at /dns-query
   (same certificate as DNS over TLS)`.

`DOH=1` without a certificate pair stops startup with `ERROR [DoH] …` (it would otherwise serve nothing); a bad pair
stops it with the usual `ERROR [DoT]` line. Any other non-empty value than `1` or `0` is ignored with one
`WARN [DoH]`. Without `DOH=1` nothing listens on 8531 and nothing is logged, whether or not DoT is on.

**Clients.** Use the URL `https://dns.example.org:8531/dns-query`, with the certificate's name (a private CA must be
trusted by the client). Any client that takes a DoH URL template accepts it as is (for example the "Custom" provider in Firefox's DNS over HTTPS
setting). Check from an Allowed client:

```bash
dig +https=/dns-query +tls-ca +tls-hostname=dns.example.org @203.0.113.10 -p 8531 example.com   # use +tls-ca=<ca.pem> for a private CA
curl --http2 -s -o /dev/null -w '%{http_code}\n' https://dns.example.org:8531/other    # any other path: 404
```

Any path but `/dns-query` is answered with an HTTP error, not a DNS answer. The port is not a general web server and
does not take part in the SNI proxy. A browser's own DoH setting still bypasses sniexit for names it resolves
elsewhere (see [limitations](#security-notes-and-limitations)); pointing it at this URL keeps them on sniexit.

**Renewal.** DoH uses the staged copy of the same pair, so [renewal](#dns-over-tls) is shared: when the container adopts a
renewed pair (`INFO [DoT] adopted the renewed …`, no restart), **new** HTTPS connections get the new certificate
as well as new DoT connections. Open connections keep theirs until they end. A bad replacement never replaces a good
pair for either listener, and the same mount advice applies (mount the directory that holds the pair).

## Access log

Off by default. With `ACCESS_LOG=1` the SNI proxy (HTTPS, port 8443) writes one JSON record to the container log
when each session ends, whether the name was forwarded or refused:

```json
{"time":"2026-12-16T10:00:00+00:00","client":"192.0.2.5","sni":"example.com","listed":true,"upstream":"198.51.100.9:443","bytes_in":812,"bytes_out":5120,"duration":0.31}
```

`listed` is true for names on the Default exit's list and on any Exit's list, false for refused names (unlisted, or
no SNI), which also have an empty `upstream`. `bytes_in` is from the client, `bytes_out` to the client, `duration`
in seconds. Find them with `docker logs sniexit 2>&1 | grep '^{"time"'`.

Privacy and volume: records name every site each Allowed client visits, so treat the log as personal data and
leave this off unless you need it. Expect one line per connection, which is a lot for busy clients. No payload or
secret is logged. Plain HTTP (port 8080) is not logged.

## Metrics

Off by default: with `METRICS_PORT` unset nothing listens and no metrics process runs. Setting it serves dnsdist's
Prometheus counters at `/metrics` on that container TCP port, to the same Allowed clients as DNS and the proxies
(DynDNS names follow their reload) and to loopback inside the container. There is no separate scraper identity: scrape
from a host or address that is in `ALLOWED_CLIENTS`.

1. Choose a port from 1024 to 65535 that the container does not use already. These are refused at startup with an
   `ERROR [Metrics]` line: anything else that is not a plain number, and 5300, 5301, 8080, 8081, 8443, 8444, 8530, 8531
   (reserved for DNS over HTTPS) and 8532 (dnsdist's internal web server). Set `METRICS_PORT=9153` in `.env`.
2. Publish it: uncomment `"9153:9153/tcp"` in `compose.yaml` (use the same number on both sides) and open the port
   for your scraper in the host firewall. Publish it only on the interface Prometheus reaches, for example
   `"192.168.1.5:9153:9153/tcp"`; the Egress policy still drops everyone who is not an Allowed client, and Reply
   routing sends the answers back out of the interface the scrape came in on, as for DNS.
3. `docker compose up -d`, then check from an Allowed client:

   ```bash
   curl -s http://203.0.113.10:9153/metrics | grep -E '^dnsdist_(queries|cache_hits|cache_misses|latency_avg1000|dyn_blocked) '
   ```

Prometheus scrape example (the scraper's address must be an Allowed client):

```yaml
scrape_configs:
  - job_name: sniexit
    static_configs:
      - targets: ['203.0.113.10:9153']
```

Useful series: `dnsdist_queries` (all queries), `dnsdist_cache_hits` and `dnsdist_cache_misses` (Upstream answers),
`dnsdist_latency_avg1000` and the `dnsdist_latency_bucket` histogram (response latency), `dnsdist_dyn_blocked`
(queries dropped by the rate limit's dynamic blocks) and `dnsdist_dyn_block_nmg_size` (clients blocked now). Counters
cover DNS traffic, the proxies' own lookups included; they hold no client address and no queried name.

**What is exposed.** Use `GET /metrics` over plain HTTP on a trusted network. Other paths and methods return
errors. The dashboard, API and configuration stay on loopback. nginx authenticates to dnsdist with a key
generated at each start. Scrapes are not written to the access log.
A stranger is dropped by the firewall; a client removed by a DynDNS change loses access when the list is applied.
Turn it off by unsetting `METRICS_PORT` (and removing the `ports` line) and recreating the container.

## Default exit country

Off by default. Set `EXPECTED_COUNTRY` (for example `DE`; upper or lower case) to the country the **Default exit**'s
traffic should appear from. The container then asks Cloudflare's trace (`https://1.1.1.1/cdn-cgi/trace`) through the
Default exit's interface, reads its `loc=`, and compares it with the setting:

- **At startup**, once the Tunnel is up, and then **every 6 hours**. Nothing else is requested, and the interval is fixed.
- **Scope:** the Default exit only, which is the Tunnel set by `LOC` or `TUNNEL` (see [Several exits](#several-exits)).
  Per-Exit expectations are not checked; the Exits in `domains.d/<exit>/` are not compared.
- **Unset or empty:** no periodic requests and no changes to the status line.
- **Invalid value** (anything but two letters, such as `Germany`, `DEU` or `D1`): one warning at startup,
  no periodic requests and `expected_country=invalid(ignored)` in status. Fix `.env` and run `docker compose up -d`.

The check never affects health: the Docker health check, `probe.sh`, the Tunnel watch and the container's life are
unchanged (a failing or stuck check cannot restart the container). The log shows periodic observations.
`status` uses its own live trace request, so it can show a more recent result:

| Result | Log line | `status` shows |
|---|---|---|
| Country matches | `INFO [Country] Default exit country DE matches EXPECTED_COUNTRY DE.` (at startup, and when it matches again after a problem) | `expected_country=DE actual_country=DE match` |
| Country differs | `WARN [Country] Default exit country is SG but EXPECTED_COUNTRY is DE.` (every check, every 6 h) | `expected_country=DE actual_country=SG mismatch` |
| Not observed (timeout, no `loc=`, `XX`, no Default exit interface) | `WARN [Country] Default exit country could not be observed (…)` once, then silent until it recovers | `expected_country=DE actual_country=unobserved` |

An unobserved country is not a mismatch: the Tunnel may be fine, and the Probe and the Tunnel watch judge that. Some
PIA regions are virtual locations, so geolocation can place the exit in a neighbouring country; a mismatch means
the address is placed elsewhere, not that traffic has left the Tunnel. Read `docker exec sniexit status` for the
Exit IP. Before setting this, check which country the geolocation the target sites use reports (see
[Check that it works](#check-that-it-works)).

## Check that it works

On the host:

```bash
docker exec sniexit status          # server= is the PIA server, or the Endpoint from wg_conf
# tunnel=up server=Server-…(…:1337) handshake=…s ago exit_ip=…(SG) upstream_dns=ok dnsdist=up nginx=up
dig +short @127.0.0.1 probe.sniexit.local               # EXTERNAL_IP (always spoofed)
dig +short @127.0.0.1 example.com                        # real addresses
# with examples/geo-check.lst in domains.d/: the Tunnel's exit country
curl -s --connect-to ipinfo.io:443:127.0.0.1:443 https://ipinfo.io/country
docker exec sniexit curl -s --max-time 8 --interface eth0 https://1.1.1.1/; echo "rc=$?"   # must fail: rc=28
```

From a client, use the same commands against `EXTERNAL_IP` instead of `127.0.0.1`.

Some PIA regions are virtual locations: geolocation databases may place the exit address in a neighbouring country.
What counts is the geolocation the target site uses.

## Operate

- **Status:** `docker exec sniexit status`. The Docker health check runs `probe.sh all`.
  **Probe timing:** the health check has 15 s for `probe.sh all`. It checks the Spoof, the Upstream and all Tunnels
  (Default exit and every Exit) in one pass. Tunnels are checked in parallel: a fresh handshake needs no ping, and a
  stale one is pinged with a 3 s wait, so Tunnels add no waiting one after another (tested with six). Each DNS check
  waits at most 3 s. With a local DNS answer (dnsdist on loopback) that makes about 9 s at worst; it holds only while
  those waits and the host's ability to start the pings stay as they are, so don't raise them without raising the
  health timeout. A Tunnel is down only if its ping fails *and* its handshake is stale, and the failure names the Exit.
  Test: `test/probe-timing.sh` (no Podman).
- **Add domains:** put names (one per line; subdomains match too) into a `*.lst` file in `domains.d/` (or in an
  existing Exit folder). **The container reloads by itself:** a created, edited (even if the size stays the same),
  replaced, renamed or deleted list, or an added or removed folder, is noticed within about 2 s of the last edit,
  once it has stopped changing. DNS follows then, the proxies within about 5 s more: about 10 s in normal operation,
  a target and not a limit. Proxies are updated in a 5 s cycle and only count as updated once nginx confirms the new
  map, so a slow or failed nginx reload (or a rejected configuration) delays them by a further 5 s per attempt. dnsdist
  writes a record of the exact bytes it parsed with every list it publishes; the watch compares that record with the
  files and reloads again if they differ, so an edit made and undone while dnsdist was reading cannot leave an
  intermediate list active (a reload answer alone would not prove it).
  - A burst of edits (an editor's temporary files, a sync of many lists) ends in one reload; a change undone before
    it settles reloads nothing; an idle container never reloads. Hidden files, other extensions and timestamps alone
    are no change. The log says what changed:
    `[domainlist-watch] Domain list files changed (added: ch/srf.lst; changed: geo.lst); reloading`.
  - **Manual reload** stays available and acts at once: `dig @127.0.0.1 reload.domainlist.sniexit.local`. Use it
    right after an edit if you cannot wait; the automatic reload then repeats it harmlessly.
  - A new independent Exit needs a restart. A new alias folder uses the running Default exit (see "Several exits").
    An unreadable file or an invalid name is skipped with a warning.
  - If the map cannot be published, the previous list stays active. If only the record fails after the map is
    published, DNS follows the new map. In either case the manual reload returns `SERVFAIL` and dnsdist retries
    every 5 s. The watch warns once and retries until the record matches. If nginx rejects its configuration,
    the log includes a check to run. Fix the named file and the proxies retry without a restart.
  - The watch logs `watching … for Domain list changes` at start. `DOMAIN_LIST_WATCH=0` turns the automatic reload off;
    only the manual reload applies then.
  Ready-made lists are in [`examples/`](examples/README.md).
- **Exclude part of a listed name:** `!name` leaves `name` and everything under it unlisted (the Upstream answers it
  and the proxies refuse it). The most specific (longest) matching entry decides, so a narrower name can be listed
  again inside an excluded subtree. With `example.test`, `!api.example.test` and `pay.api.example.test` in `domains.d/`:

  | Name | Result |
  |---|---|
  | `example.test`, `www.example.test` | Spoof; the proxies forward |
  | `api.example.test`, `v1.api.example.test` | Upstream; HTTP 403, SNI closed |
  | `pay.api.example.test`, `x.pay.api.example.test` | Spoof; the proxies forward (through the Exit of the folder that lists `pay`) |

  The same suffix rules apply across files and folders. For a listed name, A returns the External IP and AAAA
  returns an empty answer. For an excluded name, both go to the Upstream. Case and a trailing dot do not matter.
  The same name both listed and excluded is excluded, and the
  log says so (`tie.test is listed for the Default exit and excluded in Exit ch: excluded`). Two listings of one name
  still follow "Several exits": the Default exit, else the alphabetically first Exit, with a warning. An exclusion in
  a folder that is no running Exit is skipped with that folder. Added or removed exclusions apply on the next reload,
  like any other change.
- **The proxies forward only names on the Domain list.** Connections for any other name are closed (SNI proxy) or
  answered 403 (HTTP proxy), so sniexit is not a general-purpose proxy for your Allowed clients.
- **Find missing hosts:** set `DISCOVERY_SUFFIXES` to the site's domains; `docker logs sniexit 2>&1 | grep DISCOVER`
  then lists names under them that were queried but aren't on the Domain list.
- **Allowed clients:** DynDNS names are resolved again every 15 min, and a failed lookup keeps the last known address.
  To refresh immediately: `dig @127.0.0.1 reload.acl.sniexit.local` (takes effect within about 5 s).
  DNS, the firewall list (Egress policy) and the proxies (nginx) each take the new list on their own: if one of them
  refuses it, the log says which, and that one is tried again every 5 s with the current list until it accepts it,
  even though the addresses no longer change. A newer change replaces a pending one, and a restart applies the list
  again. nginx counts as updated only once it confirms (on a loopback-only check) that it loaded the current list; a
  reload signal alone proves nothing. A failure is logged once, and so is the recovery; idle refreshes change nothing.
- **Update:** `docker compose up -d` pulls the newest image and recreates the container if it changed.

## Troubleshooting

**The tunnel does not come up.** The log shows `tunnel not up (tunnel.sh exit N)`:

| Exit | Meaning |
|---|---|
| 2 | Configuration error (missing secrets, `LOC`, unknown `TUNNEL`, a malformed or IPv6-only `wg_conf`, …); the log line before it says what |
| 3 | PIA refused the login, or the dedicated IP token (expired or unknown) |
| 4 | PIA's server list signature is invalid |
| 5 | No PIA server in the region (or the dedicated IP server) accepted the key |
| 6 | WireGuard is not available on the host |
| 7 | The tunnel carries no traffic (with `wireguard`: wrong keys or `PresharedKey`, the server is down, or your own server does not forward and NAT, see Deploy) |
| 9 | PIA's API is unreachable, or the `wg_conf` `Endpoint` host name does not resolve |

**Reading the log.** Use `docker logs sniexit 2>&1` to see startup errors, recovery messages and suggested checks. Secrets,
keys, tokens and the provider's response bodies are never printed. A healthy container logs nothing per check. Each
case below gives a message, the likely cause, a safe action and how to verify recovery.

| You see | Likely cause | Do | Verify |
|---|---|---|---|
| `cannot resolve … keeping last known address` or `no last known address: not allowed` | DynDNS lookup failed; only previously resolved names retain access | Check the A record and `ALLOWED_CLIENTS`, then run `dig @127.0.0.1 reload.acl.sniexit.local` | Look for `DynDNS lookup recovered` and retry from that client |
| `Egress policy did not accept the Allowed clients list` | The firewall list could not be updated, so a new client may be dropped and a removed one still allowed there. Retried every 5 s | `docker exec sniexit nft list set inet egress clients`; fix what the message names | `Egress policy accepts the Allowed clients list again`, then retry from that client |
| `proxies keep the previous Allowed clients` | nginx could not load the new list (DNS already follows it); retried every 5 s | `docker logs sniexit 2>&1 \| grep nginx`; `docker exec sniexit nginx -t -c /etc/nginx/sniexit.conf` | `proxies follow Allowed clients again`, then retry from that client |
| `nginx rejects its configuration` | A configuration file could not be loaded; proxies keep their previous settings | Run `docker exec sniexit nginx -t -c /etc/nginx/sniexit.conf` and correct the reported input | Look for `Domain list changed: proxies follow it` and retry the site |
| `ERROR [Tunnel] startup failed (exit 2)` | A setting or secret is missing or malformed; the line above names it | Fix the named secret, `LOC` or `wg_conf`, then `docker compose up -d` | No `ERROR [Tunnel]`; `docker exec sniexit status` shows `tunnel=up` |
| `[tunnel] WARN: LOC=ch does not choose the Default exit's server … only reserves the folder domains.d/ch/` | `LOC` is set with a PIA dedicated IP or `TUNNEL=wireguard`: it names no server but still reserves the folder for the Default exit, so lists there leave through it, and no `ch` Exit is started | If that is wanted, nothing; for an independent `ch` Exit remove `LOC` and restart | No warning after the restart; `Exit ch: wg1` in the log |
| `[tunnel] WARN: LOC=ch reserves domains.d/ch/ for the Default exit, so secrets/wg_conf.ch is not used as an Exit` | The alias takes precedence over a matching WireGuard secret | Unset or change `LOC` to use the secret as its own Exit, or rename the secret and the folder | As above |
| `[smartdns] cannot trust the list of running Exits (…)` (a warning) | `/run/tunnel/exits` is damaged or contradicts itself; Exit folders (and the `LOC` alias folder) are skipped rather than guessed, top-level lists still use the Default exit | `docker restart sniexit` rewrites it; if it recurs, report the line named in the warning | No warning after the reload |
| `ERROR [DoT] DNS over TLS is half configured` / `… is missing, not a file, or not readable` / `… not a PEM certificate` / `… not a usable PEM private key` / `… does not belong to the certificate` | The container stops: only one of `tls_cert` and `tls_key` exists, a file cannot be read, is not PEM or is an encrypted key, or the key is not the certificate's | Supply both files, correctly paired and unencrypted, or remove both to leave DNS over TLS off; then `docker compose up -d` | `INFO [DoT] DNS over TLS enabled …`, or no `[DoT]` line when off |
| `ERROR [DoH] DOH=1 asks for DNS over HTTPS, but there is no certificate and key …` | The container stops: `DOH=1` is set but no `tls_cert` and `tls_key` (or `TLS_CERT` and `TLS_KEY`) exist | Supply the DoT pair, or remove `DOH=1`; then `docker compose up -d` | `INFO [DoH] DNS over HTTPS enabled …` |
| DNS over HTTPS clients get 404, no answer or a verification error | A path other than `/dns-query`, a port that is not published or open (8531), a client that is not an Allowed client (dropped silently), or a certificate that does not name the host | Use `https://<certificate name>:8531/dns-query`; check `DOH=1`, the published port and `ALLOWED_CLIENTS`; test with `dig +https …` as above | The `dig +https` check answers |
| DNS over TLS clients fail to verify, or `WARN [DoT] the certificate … has expired` | The certificate does not name the host the client connects to, is from an untrusted CA, or has expired | Check with `dig +tls +tls-hostname=<name> @<address>`; renew on the host (a renewed pair is adopted without a restart; if the log says `not adopted`, fix the files it names; with a single-file mount, see [Renewal](#dns-over-tls)) | The `dig` check answers |
| `… (exit 3)`, `PIA refused the login` | Wrong PIA username or password, or an expired dedicated IP token. Not retried | Check `pia_user`, `pia_pass` (or `pia_dip_token`) and log in to PIA's website once | As above |
| `… (exit 6)`, `no default route` | The container has no usable network (not a WireGuard fault) | `docker network inspect`, check the compose network | As above |
| `… (exit 6)`, `cannot create a WireGuard interface` | `NET_ADMIN` missing or no `wireguard` module on the host | Keep `cap_add: NET_ADMIN`; `modprobe wireguard` on the host | As above |
| `… (exit 7)`, `connected but carries no traffic` | Possibilities: wrong keys or `PresharedKey`, UDP to the endpoint blocked, a server that does not forward and NAT | Check `wg_conf` and the endpoint; try another `LOC` | As above |
| `WARN [Tunnel] attempt N failed … retrying in 10s` | A transient startup failure (provider API, endpoint name, no server accepted the key); the earlier line says which | Wait; it ends in exit 5, 7 or 9 after `TUNNEL_TIMEOUT` | `[tunnel] up: …` appears |
| `WARN [Tunnel] tunnel: Exit ch: no ping answer and no recent handshake on wg1 (1/3)` | The Probe found that Tunnel down; the Exit is named. Only the first failure and changed reasons are logged | `docker exec sniexit status` (last handshake); check that peer | `INFO [Tunnel] Probe passed again after N failure(s)` |
| `ERROR [Tunnel] … (3/3) … stopping the container` | `MONITOR_RETRIES` failures in a row; Docker restarts the container with a fresh Tunnel (ADR-0002) | If it repeats: provider status, endpoint, `wg_conf` | After the restart there is no `ERROR [Tunnel]` and the health check passes |
| `WARN [Country] Default exit country is SG but EXPECTED_COUNTRY is DE.` | The Default exit's traffic appears from another country (opt-in `EXPECTED_COUNTRY`, see [Default exit country](#default-exit-country)); health is unaffected | `docker exec sniexit status` (`exit_ip=`); check `LOC` or `TUNNEL`/`wg_conf`, or correct `EXPECTED_COUNTRY`; virtual PIA locations can show a neighbour | `INFO [Country] … matches EXPECTED_COUNTRY … again` at the next check |
| `WARN [Country] Default exit country could not be observed (…)` | No usable country from Cloudflare's trace through the Default exit: a timeout, no `loc=`, or `XX`. Not a mismatch | `docker exec sniexit status` (the Tunnel and `exit_ip=`); the Probe and Tunnel watch say whether the Tunnel is down | `INFO [Country] … matches EXPECTED_COUNTRY … again (was unobserved)` |
| `WARN [Country] EXPECTED_COUNTRY is not a two-letter country code …` | The setting is ignored; nothing is checked | Set a code such as `DE`, or remove the setting, then `docker compose up -d` | No such line |

**Ports time out from outside, SSH still works.** First check that the source address is in
`nft list set inet egress clients` (your home address changed and the DynDNS name is not resolved yet?
`dig @127.0.0.1 reload.acl.sniexit.local` refreshes it). Then check whether the packets arrive at all:
`tcpdump -ni any port 53 or port 443`. Nothing arriving means a firewall in front of the container (provider panel,
ufw). Packets arriving without replies point at Reply routing:

```bash
docker exec sniexit nft list table inet egress
docker exec sniexit ip rule              # needs: fwmark 0x10000/0xf0000 lookup 100
docker exec sniexit ip route show table 100
```

**A site still sees your real region.** Check that the client really asks sniexit for the site's names (a resolver
such as AdGuard Home or Pi-hole must forward them; browsers with their own DNS-over-HTTPS bypass it), and use
`DISCOVERY_SUFFIXES` to find hosts missing from the Domain list.

## Egress policy and Reply routing

One nftables table, `inet egress` (`egress/egress.sh`, every rule is commented there). Input and output default to
drop. IPv6 is dropped completely. After setup, the default route uses `wg0`. Proxy connections for other Exits
use their own Tunnels. Only WireGuard traffic and replies to clients may leave outside the Tunnels.

The service ports (the opt-in `METRICS_PORT` too, when set) accept new connections only from the set `clients`, which `allowed-clients.sh` fills with the
Allowed clients (DynDNS names resolved) through `egress.sh clients <file>` whenever the list changes. Strangers, such
as internet scanners, are dropped silently before they reach dnsdist or nginx. Inspect:
`nft list set inet egress clients`.

Because the default route is `wg0`, replies to clients would otherwise go into the tunnel. New connections arriving
on eth0 for the service ports get conntrack mark bit `0x10000/0xf0000`. The bit is copied onto their packets in
prerouting (so strict rp_filter, with `src_valid_mark=1`, accepts them) and in output. The rule
`ip rule fwmark 0x10000/0xf0000 lookup 100 pref 5` sends them through table 100, which holds the original default
route via eth0.

## Security notes and limitations

- **DNS between client and sniexit is plain DNS** (port 53, unencrypted) unless you enable
  [DNS over TLS](#dns-over-tls) or [DNS over HTTPS](#dns-over-https) with your own certificate; plain DNS stays available either way, and plain DNS
  reveals which listed names you look up.
  The proxied connections themselves stay end-to-end TLS: sniexit only reads the host name (SNI) and never decrypts.
- **Check the client's resolver.** Browser DoH, Android Private DNS and iCloud Private Relay can bypass the
  network resolver. Where supported, select sniexit's DoT or DoH endpoint or a resolver that forwards to sniexit.
- **Encrypted Client Hello (ECH)** hides the real host name; sites that use it cannot be proxied by SNI.
- **IPv4 only**, also for the tunnel: a WireGuard configuration needs an IPv4 `Address` and an IPv4 (or host name)
  `Endpoint`. Listed names get empty answers for AAAA (and every type but A) so clients fall back to IPv4; IPv6 is
  dropped entirely.
- **Several exits share the Default exit's DNS**: lookups for an Exit's names are made through the Default exit
  (see "Several exits").
- **Plain HTTP** needs port 80 published (see Deploy); most sites only need 443.
- Use sniexit for services you are entitled to use, and check their terms. Some sites forbid access from outside
  their licensed regions.

## Development

```
Dockerfile, supervisor.sh, probe.sh   image, start order, health and status
country.sh   the opt-in Default exit country check (EXPECTED_COUNTRY)
smartdns/    dnsdist.conf, nginx.conf, allowed-clients.sh, domainlist-watch.sh, tls-lib.sh, tls-watch.sh
examples/    ready-made Domain lists (beIN, geo check, streaming services)
tunnel/      tunnel.sh (provider-neutral), lib.sh, providers/{pia,wireguard}.sh, ca.crt, serverlist.pem
egress/      egress.sh
test/        integration suites, standalone checks and fixtures
```

Build locally with `docker build -t sniexit:dev .` (or `podman build`).

**Tests.** The four integration suites need Podman with NET_ADMIN and kernel WireGuard, but no PIA account
or external network after the image build. Run them one at a time on a shared host: they reuse container names
and the `sniexit:test` image. [CI](.github/workflows/ci.yml) runs ShellCheck, eight standalone suites and
all four integration suites on pull requests, pushes to `main`, `v*` tags, manual runs and a weekly schedule.
Only successful push builds publish multi-arch images to `ghcr.io/exilhanseat/sniexit`: `:latest` from `main`
and `:X.Y.Z` and `:X.Y` from version tags.

```bash
test/dns.sh       # Smart DNS: spoof, upstream, reload and automatic reload, Discovery, Allowed clients, SNI/HTTP proxy, DNS over TLS, DNS over HTTPS, metrics, lifecycle, Probe
test/tunnel.sh    # Tunnel: registration against a fake PIA (test/fixtures/pia), WireGuard configurations, connect to a real peer
test/egress.sh    # Egress policy: Setup window, closed state, Reply routing under strict rp_filter (TCP, UDP, DNS over TLS, DNS over HTTPS and metrics ports), IPv6 dropped
test/origin-routing.sh  # HTTP and TLS through two real Tunnels, including (automatic) reload and failure without fallback
test/dns.sh reload   # only the tests whose name contains "reload" (test/dns.sh auto_reload: the automatic reload, ~5 min)

# Standalone (no Podman)
test/domainlist-watch.sh   # the Domain list watch against a fake dnsdist
test/tls-watch.sh          # certificate renewal: the watch against a fake dnsdist and a real TLS server, disposable certificates
REQUIRE_LUA=1 test/exit-identity.sh  # running Exits at startup and on reload (requires Lua 5.4)
REQUIRE_LUA=1 test/exclusions.sh     # "!name" exclusions: longest suffix, ties, reload (requires Lua 5.4)
test/probe-timing.sh
test/diagnostics.sh         # operator diagnostics, including the DOH=1 startup check
test/country.sh              # Default exit country: fake clock and trace, no network
test/metrics.sh              # METRICS_PORT: validation, generated nginx/dnsdist settings, key handling, no Podman
```

**Pinned inputs.**

| Input | Version | Pin |
|---|---|---|
| `docker.io/library/alpine` (base) and its packages (dnsdist, nginx, nftables, …) | Alpine 3.24, see `Dockerfile` | index digest and exact package versions in `Dockerfile`, kept current by Renovate |
| `tunnel/ca.crt` (PIA CA for key registration) | pia-foss/manual-connections @645377e, `ca.rsa.4096.crt` | sha256:32e9b1d1433ea97614f2a14c6e358e3f57c0570cc9f6b2ee812699ba696c66ab |
| `tunnel/serverlist.pem` (key that signs PIA's server list) | pia-foss/desktop @13fc29e, `daemon/src/environment.cpp` | sha256:2b6bf6193169d33ab3810bcd9c1817c210f3ae163d9e30b0df0e7d4b86f39654 |

## License

MIT, see `LICENSE`. sniexit is not affiliated with Private Internet Access or any site it may be used with; see
`NOTICE` for third-party files.
