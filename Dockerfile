# syntax=docker/dockerfile:1
# Base: official Alpine, multi-arch index digest (ADR-0001). Base and package pins are kept current by Renovate
# (renovate.json5); the Alpine release in the FROM tag and in renovate.json5 (alpine_3_NN) must change together.
FROM docker.io/library/alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

RUN apk add --no-cache \
      bash=5.3.9-r1 curl=8.23.0-r0 jq=1.8.2-r0 bind-tools=9.20.30-r0 tini=0.19.0-r3 \
      dnsdist=2.0.12-r0 nginx=1.30.9-r0 nginx-mod-stream=1.30.9-r0 \
      openssl=3.5.10-r0 ca-certificates=20261020-r0 \
      wireguard-tools=1.0.20260223-r0 iproute2=7.0.0-r0 nftables=1.1.6-r1 \
 && mkdir -p /etc/sniexit/domains.d

# Smart DNS. The Domain list is the operator's directory, mounted at /etc/sniexit/domains.d.
COPY smartdns/dnsdist.conf /etc/dnsdist/dnsdist.conf
COPY smartdns/nginx.conf /etc/nginx/sniexit.conf
# Tunnel trust anchors from PIA (see README): CA for addKey, key that signs the server list.
COPY tunnel/ca.crt tunnel/serverlist.pem /etc/pia/

COPY supervisor.sh probe.sh country.sh smartdns/allowed-clients.sh smartdns/domainlist-watch.sh smartdns/tls-watch.sh tunnel/tunnel.sh egress/egress.sh /usr/local/bin/
# Tunnel library and providers (TUNNEL selects one; see tunnel/tunnel.sh).
COPY tunnel/lib.sh smartdns/tls-lib.sh /usr/local/lib/sniexit/
COPY tunnel/providers/ /usr/local/lib/sniexit/providers/
RUN chmod 644 /etc/pia/* /usr/local/lib/sniexit/lib.sh /usr/local/lib/sniexit/tls-lib.sh \
 && chmod 755 /usr/local/bin/*.sh /usr/local/lib/sniexit/providers/*.sh \
 && ln -s /usr/local/bin/probe.sh /usr/local/bin/status

ENV MONITOR_INTERVAL=20 MONITOR_RETRIES=3 KEEPALIVE=25 TUNNEL_TIMEOUT=240 \
    USER_FILE=/run/secrets/pia_user PASS_FILE=/run/secrets/pia_pass DIP_FILE=/run/secrets/pia_dip_token

HEALTHCHECK --interval=30s --timeout=15s --start-period=120s --retries=3 CMD ["/usr/local/bin/probe.sh", "all"]
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/supervisor.sh"]
CMD []
