# nftables and manual routing; no wg-quick, no iptables

The Egress policy is one nftables `inet` table applied atomically, and the Tunnel sets up its routing itself with a
few `ip` commands (a host route to the PIA server via eth0, default via wg0); the Egress policy adds the separate table
and rule for Reply routing, next to the marks they depend on.
`wg-quick` was rejected because it adds its own fwmark (`0xca6c`), routing tables and firewall rules that the Egress
policy would have to coordinate with again; iptables was rejected because nothing here needs it any more and
nftables replaces a ruleset atomically.

## Consequences

- All rules deciding what leaves outside the Tunnel, including Reply routing's table and rule, live in `egress/`;
  the Tunnel's own routes live in `tunnel/`.
- IPv6 is dropped entirely in the same table (the Tunnel is IPv4 only).
