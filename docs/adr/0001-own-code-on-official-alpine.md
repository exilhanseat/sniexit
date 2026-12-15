# Own code on the official Alpine image, no third-party images or scripts

The first build was based on two third-party images, one for Smart DNS and one for the Tunnel. Our glue had to know
11 internals of those images (exact strings to `sed`, a global Lua name, an iptables rule used as readiness, a comment
line in `wg0.conf`), so any change there could break us silently. We build on the official Alpine image
(pinned by digest, packages pinned by version) and write the Smart DNS config, Tunnel and Egress policy ourselves.
Other projects' code is reference only.

## Considered Options

- **Copy their scripts into the repo, pinned.** Rejected: removes the registry dependency but keeps every one of
  the 11 leaks, and leaves ~1 000 lines we do not use.
- **`FROM scratch` + Alpine minirootfs tarball.** Rejected: the official image is that tarball; no real gain.

## Consequences

- PIA's CA certificate and server-list signing key are the only third-party files in the repo, taken from PIA's own
  `pia-foss` repository and pinned by sha256.
