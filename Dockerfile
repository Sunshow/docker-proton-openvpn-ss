FROM alpine:3.20

RUN apk --no-cache add \
    bash \
    ca-certificates \
    curl \
    openresolv \
    openvpn \
    shadowsocks-rust \
    socat

RUN curl -fsSL "https://raw.githubusercontent.com/ProtonVPN/scripts/master/update-resolv-conf.sh" \
    -o "/etc/openvpn/update-resolv-conf" && \
    chmod +x "/etc/openvpn/update-resolv-conf"

RUN mkdir -p /dev/net && \
    ( [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200 ) && \
    chmod 600 /dev/net/tun

ENV VPN_INTERFACE=tun0 \
    SS_BIND_INTERFACE=true \
    HEALTHZ_MODE=google_cn \
    POST_CONNECT_CHECK=true \
    AUTO_RECONNECT=true \
    HEALTHZ_CHECK_INTERVAL=30 \
    HEALTHZ_FAIL_THRESHOLD=2 \
    HEALTHZ_GEO_CACHE_TTL=300 \
    HEALTHZ_BLOCK_COUNTRIES=CN \
    HEALTHZ_HTTP_ENABLE=true \
    HEALTHZ_PORT=8080

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY healthz.sh /usr/local/bin/healthz.sh
COPY healthz-http.sh /usr/local/bin/healthz-http.sh

RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/healthz.sh /usr/local/bin/healthz-http.sh && \
    ln -sf /usr/local/bin/healthz.sh /usr/local/bin/healthz

EXPOSE 5162 8080

HEALTHCHECK --interval=30s --timeout=15s --start-period=25s --retries=2 \
    CMD ["/usr/local/bin/healthz"]

ENTRYPOINT ["entrypoint.sh"]
