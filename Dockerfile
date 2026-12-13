FROM --platform=$BUILDPLATFORM caddy:2.11.9-builder-alpine@sha256:9b3b78b3c3217d80a9c3b1ed0bef225f88a08b13b6ab49d2acb9c25236ce2d8b AS builder

FROM builder AS caddy

RUN apk add --no-cache mailcap tzdata \
    && mkdir -p /rootfs/config /rootfs/data

# renovate: datasource=go depName=github.com/caddy-dns/cloudflare
ARG CLOUDFLARE_DNS_VERSION=v0.2.4
# renovate: datasource=go depName=github.com/guzlewski/caddy-cloudflare-ip
ARG CLOUDFLARE_IP_VERSION=v0.1.1
# renovate: datasource=go depName=github.com/lucaslorentz/caddy-docker-proxy/v2
ARG DOCKER_PROXY_VERSION=v2.13.1

ARG TARGETOS TARGETARCH TARGETVARIANT
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH GOARM=${TARGETVARIANT#v} \
    XCADDY_SETCAP=0 xcaddy build \
    --output /usr/bin/caddy \
    --with github.com/caddy-dns/cloudflare@${CLOUDFLARE_DNS_VERSION} \
    --with github.com/guzlewski/caddy-cloudflare-ip/src@${CLOUDFLARE_IP_VERSION} \
    --with github.com/lucaslorentz/caddy-docker-proxy/v2@${DOCKER_PROXY_VERSION}

FROM builder AS healthcheck

ARG TARGETOS TARGETARCH TARGETVARIANT
COPY src/healthcheck/main.go /src/
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH GOARM=${TARGETVARIANT#v} \
    go build -trimpath -ldflags="-s -w" -o /usr/bin/healthcheck /src/main.go

FROM scratch

ENV XDG_CONFIG_HOME=/config XDG_DATA_HOME=/data

COPY --from=caddy /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=caddy /etc/mime.types /etc/mime.types
COPY --from=caddy /usr/share/zoneinfo /usr/share/zoneinfo
COPY --from=caddy /usr/bin/caddy /bin/caddy
COPY --from=caddy --chown=65534:65534 /rootfs/ /
COPY --from=healthcheck /usr/bin/healthcheck /bin/healthcheck

USER 65534:65534

HEALTHCHECK --timeout=5s --start-period=15s \
    CMD ["/bin/healthcheck"]

ENTRYPOINT ["/bin/caddy"]
CMD ["docker-proxy"]
