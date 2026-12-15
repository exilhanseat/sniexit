# A Tunnel failure restarts the container; no reconnect in place

When the Tunnel stops carrying traffic, the supervisor exits and Docker restarts the whole container, which logs in,
picks a server and builds everything fresh. We rejected reconnecting in place because it needs temporary
firewall holes and routing rules to send login traffic outside the Tunnel mid-run, which is the riskiest code in both
the Tunnel and the Egress policy, while the outage is similar either way: unlisted names cannot resolve while the
Tunnel is down in both models.

## Consequences

- The Setup window happens only at container start, before Smart DNS starts, and never reopens.
- Nothing needs refreshing during a container's life (PIA auth token, server choice).
