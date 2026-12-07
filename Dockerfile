FROM caddy:2.11.9-builder-alpine@sha256:86e132d1d6db8850352b2dbc15f82a4cb25363ac305ee41e11405873e5931f37 AS builder

RUN apk add --no-cache mailcap tzdata

# renovate: datasource=go depName=github.com/caddy-dns/cloudflare
ARG CLOUDFLARE_VERSION=v0.2.4
# renovate: datasource=go depName=github.com/lucaslorentz/caddy-docker-proxy/v2
ARG DOCKER_PROXY_VERSION=v2.13.1

RUN XCADDY_SETCAP=0 xcaddy build \
    --output /usr/bin/caddy \
    --with github.com/caddy-dns/cloudflare@${CLOUDFLARE_VERSION} \
    --with github.com/lucaslorentz/caddy-docker-proxy/v2@${DOCKER_PROXY_VERSION}

WORKDIR /src/healthcheck
COPY healthcheck/main.go .
RUN go mod init hc && \
    CGO_ENABLED=0 go build -ldflags="-s -w" -o /usr/bin/healthcheck .

FROM scratch

ENV XDG_CONFIG_HOME=/config
ENV XDG_DATA_HOME=/data

COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=builder /etc/mime.types /etc/mime.types
COPY --from=builder /usr/share/zoneinfo /usr/share/zoneinfo

COPY --from=builder /usr/bin/caddy /bin/caddy
COPY --from=builder /usr/bin/healthcheck /bin/healthcheck

HEALTHCHECK --interval=30s --timeout=5s --retries=3 --start-period=15s CMD ["/bin/healthcheck"]

ENTRYPOINT ["/bin/caddy"]
CMD ["docker-proxy"]
