# syntax=docker/dockerfile:1.7
#
# tproxy-server (Telegram "WEB proxy" relay) + official MTProxy backend
# in one container. linux/amd64 only: the official MTProxy C sources are
# x86-specific (SSE/PCLMUL/CRCs intrinsics) and are built natively here.
#
# Build:
#   podman build -t docker.io/kuyagic/tg-web-tproxy:latest .
#   docker build -t docker.io/kuyagic/tg-web-tproxy:latest .
#
# Publish (requires `podman login docker.io`):
#   ./scripts/publish.sh
#
# Run (the relay only accepts loopback listeners, so it must share the network
# namespace with the HAProxy that fronts it -> host networking or same pod):
#
#   podman run -d --name tproxy-server --network=host \
#     -e TPROXY_HOSTNAME=proxy.example.com \
#     -e TPROXY_SECRET=$(openssl rand -hex 16) \
#     -e TPROXY_EXTRA_HOSTNAMES=alt.example.com \
#     -e TPROXY_PUBLIC_ADDR=<server public ip> \
#     -e TPROXY_LISTEN=127.0.0.1:8080 \
#     -e TPROXY_ADMIN_LISTEN=127.0.0.1:8081 \
#     -v tproxy-data:/var/lib/tproxy \
#     -v /path/to/site:/srv/tproxy-site:ro \
#     docker.io/kuyagic/tg-web-tproxy:latest

ARG MTPROXY_COMMIT=f36d8af769ffaeac36978d38c2c0f6d1104c2137

# ── Build stage: official MTProxy ───────────────────────────────────────────
FROM debian:bookworm-slim AS mtproxy-build
ARG MTPROXY_COMMIT
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl build-essential libssl-dev zlib1g-dev \
 && rm -rf /var/lib/apt/lists/*
COPY patches/ /tmp/patches/
RUN curl --fail --silent --show-error --location \
      "https://github.com/TelegramMessenger/MTProxy/archive/${MTPROXY_COMMIT}.tar.gz" -o /tmp/mtproxy.tar.gz \
 && mkdir -p /src \
 && tar -C /src --strip-components=1 -xzf /tmp/mtproxy.tar.gz \
 && rm /tmp/mtproxy.tar.gz \
 && (cd /src && for p in /tmp/patches/*.patch; do patch -p1 < "$p"; done) \
 && make -C /src -j"$(nproc)" \
 && test -x /src/objs/bin/mtproto-proxy

# ── Build stage: tproxy-server relay from this repository ───────────────────
FROM golang:1.24-bookworm AS relay-build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /out/tproxy-server ./cmd/tproxy-server \
 && test -x /out/tproxy-server

# ── Runtime ─────────────────────────────────────────────────────────────────
FROM debian:bookworm-slim AS runtime
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl iproute2 procps tini \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --home /nonexistent --shell /usr/sbin/nologin tproxy \
 && useradd --system --home /nonexistent --shell /usr/sbin/nologin mtproxy \
 && mkdir -p /opt/MTProxy/objs/bin /etc/mtproxy /etc/tproxy-server /var/lib/tproxy /srv/tproxy-site

COPY --from=mtproxy-build /src/objs/bin/mtproto-proxy /opt/MTProxy/objs/bin/mtproto-proxy
COPY --from=relay-build   /out/tproxy-server /usr/local/bin/tproxy-server
COPY docker/rootfs/ /
RUN chmod 0755 /usr/local/bin/tproxy-entrypoint.sh /usr/local/bin/tproxy-server /opt/MTProxy/objs/bin/mtproto-proxy

# Relay HTTP (TPROXY_LISTEN) and admin/metrics (TPROXY_ADMIN_LISTEN). Both
# default to 127.0.0.1 inside the container. The relay only accepts loopback
# listeners, so front it from the same network namespace (host netns / pod).
EXPOSE 8080 8081

# All ports are overridable; e.g. -e TPROXY_LISTEN=127.0.0.1:18080
ENV TPROXY_LISTEN=127.0.0.1:8080 \
    TPROXY_ADMIN_LISTEN=127.0.0.1:8081 \
    TPROXY_CARRIER_MODE=https \
    TPROXY_STATIC_ROUTES=exact \
    TPROXY_SITE_DIR=/srv/tproxy-site \
    MTPROXY_PORT=2398 \
    MTPROXY_BIND_ADDR=127.0.0.1 \
    MTPROXY_STATS_PORT=8888 \
    MTPROXY_WORKERS=1 \
    MTPROXY_MAX_CONNECTIONS=4096 \
    MTPROXY_REFRESH_HOURS=24 \
    TPROXY_KEY_DIR=/var/lib/tproxy

VOLUME ["/var/lib/tproxy"]
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD curl -fsS "http://${TPROXY_ADMIN_LISTEN}/readyz" || exit 1

# ── Non-host networking note ─────────────────────────────────────────────────
# The relay only accepts loopback listen addresses and loopback peers. With
# Docker/Podman bridge networking and `-p 8080:8080`, requests arrive from the
# bridge gateway and are rejected ("request did not arrive through loopback
# proxy"). Use one of:
#   * --network=host (default recommendation), or
#   * put HAProxy and this container in the SAME netns: Podman pod
#     (`podman pod create` + `--pod` for both), or Docker
#     `network_mode: "service:tproxy-server"` for HAProxy, and let HAProxy
#     connect to 127.0.0.1:${TPROXY_LISTEN_PORT}.

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/tproxy-entrypoint.sh"]
