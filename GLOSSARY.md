# sniexit

One container that makes selected hosts appear to be reached from another region: clients use it as their DNS
server, listed names point at this host, and the connections it then receives leave through a PIA WireGuard tunnel.

## Language

### Smart DNS

**Smart DNS**:
The part that answers clients' DNS queries and carries the resulting connections for listed names through the Tunnel.
Made of the Spoof and the SNI proxy.
_Avoid_: DNS proxy

**Domain list**:
The set of names Smart DNS answers with the External IP: the operator's `*.lst` files in `domains.d/`. A name matches if it is on the list or under a listed name. `!name` **excludes** a name and the names under it; the most specific (longest) entry decides, and an exact tie between a listing and an exclusion is excluded.
_Avoid_: blocklist (wrong meaning here), whitelist

**Spoof**:
Answering a query for a name on the Domain list with the External IP instead of the real address.
_Avoid_: rewrite, redirect

**External IP**:
The public address clients reach this host at; the address every Spoof answer carries.
_Avoid_: public IP, exit IP (that is the Tunnel's address)

**SNI proxy**:
The part that accepts clients' connections for spoofed names and forwards each to the real host named in it,
through the Tunnel. It forwards only names on the Domain list; other names are refused.

**Upstream**:
The resolvers Smart DNS asks for every name not on the Domain list.

**Discovery**:
Logging, once per name, queries for unlisted names under the configured suffixes (`DISCOVERY_SUFFIXES`), so new hosts can be added to the
Domain list.

**Allowed clients**:
The addresses and DynDNS names permitted to use Smart DNS; a DynDNS name keeps its last known address when a lookup
fails.
_Avoid_: ACL (the mechanism, not the concept), whitelist

### Tunnel

**Tunnel**:
A WireGuard connection to one server, from a Provider. It is set up once per container start; if it fails, the
container restarts.
_Avoid_: VPN (too broad), wg0 (the interface, not the concept)

**Exit**:
A named Tunnel that Domain list names leave through: `domains.d/<exit>/*.lst` uses the Exit `<exit>` (a PIA region,
or the server in `secrets/wg_conf.<exit>`). ADR-0006.
_Avoid_: region (PIA's term; an Exit may be any WireGuard server), location

**Default exit**:
The Tunnel set by `LOC` / `TUNNEL`. Top-level `domains.d/*.lst` names, unlisted names and the Upstream go through it.
An explicit, non-empty `LOC` is also its **folder alias**: `domains.d/<LOC>/` uses the Default exit whatever the
Provider and whether or not `LOC` chooses its server, and takes precedence over a matching `secrets/wg_conf.<LOC>`.

**Running Exits**:
The Default exit (with its folder alias, if any) and the Exits that came up at start, in one authoritative order: the
Default exit, then the Exits by name. Resolved once by `tunnel.sh up` into `/run/tunnel/exits`; Smart DNS and the Probe
read only that list.

**Provider**:
The service the Tunnel's server comes from (`TUNNEL`, default `pia`). A provider only registers: it leaves a Peer
description, and everything after that is the same for every provider.

**Peer description**:
What a provider leaves for the Tunnel: the server's name, endpoint and public key, our tunnel address
(`/run/tunnel/peer.env`), and our private key. Written only through `write_peer` (`tunnel/lib.sh`), which checks
every value, because the file is sourced as shell.

**Exit IP**:
The address the Tunnel's traffic appears from on the internet.

**Setup window**:
The phase before the Tunnel is up, when login and key-registration traffic to PIA may leave outside the Tunnel.
It closes once and never reopens for the life of the container.

**Egress policy**:
The single set of rules deciding what may leave the container outside the Tunnel: nothing, except the Tunnel's own
encrypted traffic, Setup window traffic, and Reply routing.
_Avoid_: kill switch (only one part of it), firewall

**Reply routing**:
The part of the Egress policy that sends replies to clients back the way their connection came in, instead of into
the Tunnel.

### Operation

**Probe**:
The single check of whether the Tunnel carries traffic and Smart DNS answers, used for health, status and the
Tunnel watch.
_Avoid_: healthcheck (one of its uses)
