# Caddy for Docker and Cloudflare

This is a small [Caddy](https://caddyserver.com) image for Docker hosts. You add a few labels to a container, and Caddy
serves it over HTTPS, with a certificate that it gets through Cloudflare.

It's for self-hosted setups whose domain is at Cloudflare.

## What's in it

Caddy, with three plugins:

- [caddy-docker-proxy](https://github.com/lucaslorentz/caddy-docker-proxy) turns your containers' labels into Caddy's
  configuration.
- [caddy-dns/cloudflare](https://github.com/caddy-dns/cloudflare) proves to the certificate authority that a domain is yours,
  through Cloudflare's DNS. So your server doesn't have to be reachable from the internet.
- [caddy-cloudflare-ip](https://github.com/guzlewski/caddy-cloudflare-ip) shows your visitors' IP addresses instead of
  Cloudflare's.

Besides Caddy, the image has a health check and a protection for the server's admin API, and nothing else: no shell and
no package manager. It runs as an unprivileged user, and works with a read-only file system.

## Before you start

- **Labels control Caddy.** Whoever can label a container on your host, including the publisher of an image, can change what
  Caddy serves, and read its secrets. [See how to limit that](docs/security.md#labels-are-configuration).
- **The tags follow Caddy's versions,** such as `2.11.9`, and are rebuilt when a plugin or the image changes.
  [See how to stay on one build](docs/maintenance.md#updates-and-image-tags).

## Get started

The [setup guide](docs/setup.md) has a complete `compose.yaml`. In it, the container that faces the internet has no access
to Docker. If you prefer a single container, there's a [standalone](docs/standalone.md) setup too.

In the recommended setup, a new site then takes three labels, and a connection to `proxy_network`:

```yaml
networks: [default, proxy_network]
labels:
  caddy: app.example.com
  caddy.import: tls-cloudflare
  caddy.reverse_proxy: '{{upstreams 8080}}'
```

## Documentation

| Page | What you find there |
| --- | --- |
| [Setup](docs/setup.md) | The recommended setup, from the Cloudflare token to the first site |
| [Standalone](docs/standalone.md) | The same with a single container, which is simpler but less isolated |
| [Cloudflare](docs/cloudflare.md) | The SSL/TLS mode, and how to log the real client IP, also behind other proxies |
| [Configuration](docs/configuration.md) | Environment variables, folders, and how to use a Caddyfile instead of labels |
| [Health check](docs/health-check.md) | What it checks in each mode, how to see why it fails, and what else to watch |
| [Maintenance](docs/maintenance.md) | Updating, image tags, a new Cloudflare token, and finding out why a site doesn't work |
| [Security](docs/security.md) | What labels and apps can do, and how the image is built |

## Development

[ARCHITECTURE.md](ARCHITECTURE.md) explains why the image is built this way, what it relies on, and which trade-offs are
deliberate.

To test your changes, run the following commands. The smoke tests need Docker 28 or later on Linux, with Docker Compose
2.24.4 or later and OpenSSL, and neither another caddy-docker-proxy nor other containers with `caddy` labels on the
host.

```sh
go test -race ./...
golangci-lint run
go mod tidy -diff
docker build -t caddy:dev .
tests/smoke.sh caddy:dev
```

## License

This project is licensed under the [MIT License](LICENSE). Caddy and the other code in the image have licenses of their
own.
