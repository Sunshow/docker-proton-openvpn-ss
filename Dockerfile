FROM alpine:3.20

WORKDIR /data

# Install runtime dependencies
RUN apk add --no-cache \
    bash \
    ca-certificates \
    curl \
    openresolv \
    openvpn \
    shadowsocks-rust \
    socat \
    tzdata \
    wget

# Create runtime directories
RUN mkdir -p /data/conf/openvpn /data/conf/shadowsocks /data/log /etc/openvpn

# Copy OpenVPN DNS helper, default Shadowsocks config, and supervisor/healthz scripts
COPY scripts/update-resolv-conf.sh /etc/openvpn/update-resolv-conf
COPY conf/shadowsocks/config.json /data/conf/shadowsocks/config.json
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY healthz.sh /usr/local/bin/healthz.sh
COPY healthz-http.sh /usr/local/bin/healthz-http.sh

RUN chmod +x \
        /etc/openvpn/update-resolv-conf \
        /usr/local/bin/entrypoint.sh \
        /usr/local/bin/healthz.sh \
        /usr/local/bin/healthz-http.sh && \
    ln -sf /usr/local/bin/healthz.sh /usr/local/bin/healthz

# Default environment variables
ENV TZ=Asia/Shanghai \
    VPN_INTERFACE=tun0 \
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

EXPOSE 5162 8080

HEALTHCHECK --interval=30s --timeout=15s --start-period=25s --retries=2 \
    CMD ["/usr/local/bin/healthz"]

ENTRYPOINT ["entrypoint.sh"]
