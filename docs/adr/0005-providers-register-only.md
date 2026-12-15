# Tunnel providers only register; one generic connect

PIA was the only way to get a Tunnel. Other providers (Mullvad, Proton VPN, AirVPN) and self-run servers hand out a
wg-quick style configuration instead of an API. We split the Tunnel at the Peer description: a provider
(`tunnel/providers/<TUNNEL>.sh`) only produces it, and `tunnel.sh` connects, routes, retries and is watched the same
way for every provider. `wireguard` reads the configuration file and parses it; it does not run `wg-quick` (ADR-0003),
and keys sniexit handles itself (`DNS`, `AllowedIPs`, `MTU`, `PostUp`, …) are ignored.

## Considered Options

- **A provider per VPN company (Mullvad API, Proton API, …).** Rejected for now: each needs credentials handling, an
  API that changes, and a fake for the tests; a downloaded configuration covers all of them and self-run servers.
- **Run `wg-quick up` on the configuration.** Rejected: it brings its own routing, fwmark and DNS (ADR-0003), and
  `PostUp` would run arbitrary commands from the file as root.

## Consequences

- The Peer description is the contract: written only through `write_peer` (`tunnel/lib.sh`), which checks every
  value, because `peer.env` is sourced as shell. Providers use the Tunnel's exit codes.
- The Setup window no longer opens a fixed WireGuard port: `egress.sh endpoint` opens exactly the server in the Peer
  description, for each server tried.
- With `wireguard` the exit is one fixed server; a restart (ADR-0002) reconnects to the same one rather than picking
  another.
