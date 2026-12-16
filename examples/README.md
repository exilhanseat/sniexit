# Example Domain lists

Copy the lists you need into `domains.d/`, set `LOC` in `.env` to a region where the service is available (with
`TUNNEL=wireguard`: use a server in that country), then reload: `dig @127.0.0.1 reload.domainlist.sniexit.local`.

```bash
cp examples/netflix.lst domains.d/
```

Lists for different regions at the same time: put each into a folder named after its region (an Exit, see the main
README, "Several exits"), then restart: `mkdir -p domains.d/philippines && cp examples/bein.lst domains.d/philippines/`.

| File | Service | Region to pick (`LOC`) |
|---|---|---|
| `bein.lst` | beIN SPORTS CONNECT, Philippines (tested) | `philippines` |
| `geo-check.lst` | ipinfo.io, ifconfig.co, wieistmeineip.de: show the exit's country | any |
| `netflix.lst` | Netflix | the catalogue's country |
| `amazon-prime-video.lst` | Amazon Prime Video (also covers amazon.com and amazon.co.uk shopping) | US or UK |
| `hbo.lst` | HBO Max | US |
| `hulu.lst` | Hulu | US |
| `fubo-tv.lst` | Fubo | US |
| `molotov-tv.lst` | Molotov | France |
| `srf.lst` | SRG SSR (SRF, RTS) | Switzerland |
| `zattoo.lst` | Zattoo | Switzerland or Germany |
| `yallo.lst` | yallo TV | Switzerland |
| `youtube.lst` | YouTube | the country you want |

Except for `bein.lst` and `geo-check.lst`, these lists come from
[SniDust](https://github.com/Seji64/SniDust/tree/main/domains.d) and haven't been tested with sniexit.

## Finding missing hosts

Streaming services change their hosts often. To see which names a list is missing, add the service's domains to
`environment:` in `compose.yaml`, for example for beIN:

```yaml
      DISCOVERY_SUFFIXES: "beinsports.com, beiniz.biz, akamaized.net"
```

Then `docker logs sniexit 2>&1 | grep DISCOVER` lists names under those suffixes that clients queried but that
aren't on the Domain list. Add the ones that belong to the service to its `.lst` file in `domains.d/` and reload.
Shared CDN suffixes such as `akamaized.net` serve many sites, so add only the exact hosts the service uses, not the
whole suffix.

## Notes

- Many services block known VPN addresses, including PIA's, whatever list you use. A PIA dedicated IP (see the main
  README, Deploy) or your own server with `TUNNEL=wireguard` is blocked less often.
- `netflix.lst`, `youtube.lst` and `zattoo.lst` carry video through the Tunnel, so they use its bandwidth.
- `amazon-prime-video.lst` sends all of amazon.com through the Tunnel, not just video.
- No list covers all of Akamai (`akamaized.net`, `akamaihd.net`): that would route a large part of the web through
  the Tunnel. Add only the exact CDN hosts a service uses, as `zattoo.lst` and `bein.lst` do.
- If the client's DNS is a resolver such as AdGuard Home or Pi-hole, forward only the listed names to sniexit (see
  the main README, "Use it from your resolver") and make sure nothing blocks them there.

### beIN SPORTS CONNECT

- PIA's `philippines` region is a virtual location: the exit address geolocates to Singapore in most databases
  (`status` shows `SG`), but beIN's geolocation treats it as the Philippines. Akamai serves it from its Singapore edge.
- Linear channels: in testing, a channel's manifest (`index.mpd` on `apac-live.akamaized.net`) answered 403
  "Access Denied" outside live events through every path, including without sniexit. Test channels during a live
  event; on-demand videos play at any time.
