# Example: beIN SPORTS CONNECT (Philippines)

Watch your own beIN SPORTS CONNECT subscription for the Philippines from elsewhere. The sniexit setup is the same
for any service; only these settings and the Domain list are specific.

```bash
cp examples/bein/bein.lst domains.d/
```

In `.env`:

```
LOC=philippines
```

Optional, to find hosts the list is missing. Add to `environment:` in `compose.yaml`:

```yaml
      DISCOVERY_SUFFIXES: "beinsports.com, beiniz.biz, akamaized.net"
```

Then `docker logs sniexit 2>&1 | grep DISCOVER` lists names under those suffixes that clients queried but that
aren't on the Domain list. Add the ones that belong to beIN to `domains.d/bein.lst` and reload
(`dig @127.0.0.1 reload.domainlist.sniexit.local`). `akamaized.net` is shared by many sites, so add only the exact
hosts beIN uses, not the whole suffix.

## Notes

- PIA's `philippines` region is a virtual location: the exit address geolocates to Singapore in most databases
  (`status` shows `SG`), but beIN's geolocation treats it as the Philippines. Akamai serves it from its Singapore edge.
- Linear channels: in testing, a channel's manifest (`index.mpd` on `apac-live.akamaized.net`) answered 403
  "Access Denied" outside live events through every path, including without sniexit. Test channels during a live
  event; on-demand videos play at any time.
- If the client's DNS is a resolver such as AdGuard Home or Pi-hole, forward only the beIN names to sniexit (see the
  main README, "Use it from your resolver") and make sure nothing blocks them there.
