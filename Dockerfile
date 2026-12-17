# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
FROM --platform=$BUILDPLATFORM docker.io/library/caddy:2.11.9-builder-alpine@sha256:9b3b78b3c3217d80a9c3b1ed0bef225f88a08b13b6ab49d2acb9c25236ce2d8b AS build

RUN apk add --no-cache mailcap tzdata \
    && mkdir -p /rootfs/config /rootfs/data

# renovate: datasource=go depName=github.com/caddy-dns/cloudflare
ARG CLOUDFLARE_DNS_VERSION=v0.2.4
# renovate: datasource=go depName=github.com/guzlewski/caddy-cloudflare-ip
ARG CLOUDFLARE_IP_VERSION=v0.1.3
# renovate: datasource=go depName=github.com/lucaslorentz/caddy-docker-proxy/v2
ARG DOCKER_PROXY_VERSION=v2.13.1

ARG TARGETOS TARGETARCH
ENV CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH

COPY healthcheck /build/healthcheck
RUN XCADDY_SETCAP=0 xcaddy build \
    --output /usr/bin/caddy \
    --with github.com/caddy-dns/cloudflare@${CLOUDFLARE_DNS_VERSION} \
    --with github.com/guzlewski/caddy-cloudflare-ip@${CLOUDFLARE_IP_VERSION} \
    --with github.com/lucaslorentz/caddy-docker-proxy/v2@${DOCKER_PROXY_VERSION} \
    --with github.com/guzlewski/caddy/healthcheck=/build/healthcheck

FROM scratch AS runtime

ENV XDG_CONFIG_HOME=/config XDG_DATA_HOME=/data

COPY --link --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --link --from=build /etc/mime.types /etc/mime.types
COPY --link --from=build /usr/share/zoneinfo /usr/share/zoneinfo
COPY --link --from=build /usr/bin/caddy /bin/caddy
COPY --link --from=build --chown=65534:65534 /rootfs/ /

USER 65534:65534
EXPOSE 80 443 443/udp

HEALTHCHECK --timeout=5s --start-period=15s \
    CMD ["/bin/caddy", "healthcheck"]

ENTRYPOINT ["/bin/caddy"]
CMD ["docker-proxy"]
