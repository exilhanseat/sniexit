# Several Exits, one per Domain list folder; any dead Exit restarts the container

One Tunnel serves one region, but a household wants beIN from the Philippines and a Swiss channel from Switzerland at
the same time. The Domain list therefore names its Exit by folder: `domains.d/<exit>/*.lst` leaves through the
Tunnel `<exit>`, and the top-level `domains.d/*.lst` keeps using the Default exit (`LOC` / `TUNNEL`, as before). The
folders are the only declaration: each subfolder is an Exit. An Exit is a WireGuard server if
`secrets/wg_conf.<exit>` exists, and otherwise the PIA region with that id, so providers can be mixed. All Exits come
up during the one Setup window at start, and a dead Exit restarts the whole container, as a dead Tunnel does today
(ADR-0002).

## Considered Options

- **Exit named in each file** (`# exit: philippines` header). Rejected: the mapping hides inside files, and the
  ready-made lists in `examples/` would need editing instead of copying into a folder.
- **Mapping in the environment** (`EXIT_bein=philippines`, or a separate `EXITS=` list next to the folders).
  Rejected: two places to keep in sync, and renaming a file or folder silently moves its names elsewhere.
- **One provider for all Exits.** Rejected: the rule "a `wg_conf.<exit>` makes it WireGuard" is small, and PIA plus
  one self-run server is a likely mix.
- **Only the dead Exit stops, or its names fall back to the Default exit.** Rejected: stopping one needs per-Exit
  health, status and refusal logic for a state that only a restart ends anyway; falling back sends names out from the
  wrong region, the very thing the folder was meant to prevent.

## Consequences

- Names never change region silently. A connection for a name in `domains.d/<exit>/` leaves only through that
  Exit's interface: nginx binds it to the Exit's tunnel address, a source rule picks the Exit's routing table, and
  that table has no route but the Exit (no fall through to the main table).
- Since the tunnel address alone selects the Exit, no two Tunnels may share one. Some providers hand out the same
  private address in every configuration; startup stops with exit 2 instead of sending names through the wrong Exit.
- Unlisted names, the Upstream and the proxies' own lookups of real addresses go through the Default exit. CDNs may
  then pick servers near the Default exit for a name served by another Exit. We accept that: sites decide the region
  by the connecting address, and per-Exit lookups would need one nginx resolver (and listener) per Exit, since
  nginx's resolver cannot follow a per-request variable.
- A folder whose name is no Exit (unknown PIA region, malformed name) stops startup with exit 2. A folder added
  while running is skipped with a warning that a restart is needed; a folder removed while running unlists its
  names, and its Tunnel stays up until the next restart. A folder named like the Default exit's folder alias
  (an explicit, non-empty `LOC`, whatever the Provider) uses the Default exit, even when `secrets/wg_conf.<exit>` exists
  (the secret is shadowed; startup warns). A folder added while running under that name uses the running Default exit.
- A name on lists of two Exits: the more specific suffix wins; for the same name the Default exit wins, otherwise
  the alphabetically first Exit, with a warning. The same rule order holds for `!name` exclusions (any folder): the
  most specific suffix decides, and an exact tie between a listing and an exclusion is excluded, with a warning; the
  tie rule above applies to listings only.
- Startup grows by one registration per Exit. PIA logs in once and reuses the token for every PIA Exit;
  `TUNNEL_TIMEOUT` applies per Exit. Exit names match `^[a-z0-9_-]+$` (PIA region ids); interfaces are numbered
  (`wg0` the Default exit, `wg1`… the others in name order) and each extra Exit gets routing table `101+i`.
- The Egress policy's closed state allows WireGuard to every Exit's server; `probe.sh tunnel` checks each Exit, any
  one failing counts as a failure, and the status line lists them.
- A PIA dedicated IP applies to the Default exit only.
- Which Exits run, and the Default exit's alias, are resolved once by `tunnel.sh up` into `/run/tunnel/exits` (the
  Default exit first, then the others in name order); Smart DNS and the Probe read only that list. A missing or damaged
  list resolves no folder: names are never sent through a guessed Exit.
