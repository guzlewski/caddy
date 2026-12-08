FROM caddy:2.11.9-builder-alpine@sha256:86e132d1d6db8850352b2dbc15f82a4cb25363ac305ee41e11405873e5931f37 AS builder

FROM builder AS caddy

RUN apk add --no-cache mailcap tzdata \
    && mkdir -p /rootfs/config /rootfs/data

# renovate: datasource=go depName=github.com/caddy-dns/cloudflare
ARG CLOUDFLARE_VERSION=v0.2.4
# renovate: datasource=go depName=github.com/lucaslorentz/caddy-docker-proxy/v2
ARG DOCKER_PROXY_VERSION=v2.13.1

RUN XCADDY_SETCAP=0 xcaddy build \
    --output /usr/bin/caddy \
    --with github.com/caddy-dns/cloudflare@${CLOUDFLARE_VERSION} \
    --with github.com/lucaslorentz/caddy-docker-proxy/v2@${DOCKER_PROXY_VERSION}

FROM builder AS healthcheck

COPY src/healthcheck/main.go /src/
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /usr/bin/healthcheck /src/main.go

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
