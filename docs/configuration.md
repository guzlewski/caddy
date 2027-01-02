# Configuration

Sites come from [labels](setup.md#add-a-site). Everything else comes from environment variables. These are the ones that the
setups use, or that behave differently in this image:

| Variable | Default | Description |
|---|---|---|
| `CADDY_DOCKER_MODE` | `standalone` | `controller`, `server`, or `standalone`, in lower case. With any other value, `docker-proxy` doesn't start. The flag `--mode` isn't supported. |
| `CADDY_CONTROLLER_NETWORK` | None | The network of the controller and the server, as a single IPv4 CIDR that covers none of the server's other networks. Only its containers can use the server's [admin API](security.md#the-admin-api). Without it, `docker-proxy` doesn't start in `server` mode, unless `CADDY_ADMIN` has an address. With it, `docker-proxy` doesn't start in `standalone` mode. The flag `--controller-network` isn't supported. |
| `CADDY_INGRESS_NETWORKS` | The networks of the container that reads Docker: in `controller` mode, the controller's, and otherwise Caddy's | The networks where Caddy reaches your apps, by their exact names, with commas and no spaces in between. |
| `CADDY_ADMIN` | See [Health check](health-check.md#settings) | The address of the admin API, or `off`, which is only for `standalone` and a Caddyfile. With `off`, `docker-proxy` doesn't start in `controller` or `server` mode. Leave it unset, or the admin API [isn't protected](security.md#the-admin-api). |
| `DOCKER_HOST` | `unix:///var/run/docker.sock` | The Docker API. For TLS, also set `DOCKER_TLS_VERIFY` and `DOCKER_CERT_PATH`. |
| `CADDY_DOCKER_LOG_LEVEL` | `INFO` | `DEBUG` also logs each generated Caddyfile. |
| `SSL_CERT_FILE` | None | A file with your own CA certificates. Caddy trusts them in addition to the public ones. |

The [caddy-docker-proxy documentation](https://github.com/lucaslorentz/caddy-docker-proxy#options) lists the rest. Of
those, the image's health check can't see `CADDY_DOCKER_SOCKETS`, or what's in a `CADDY_DOCKER_ENVFILE`. So set
`DOCKER_HOST` as a normal variable instead.

## Folders

| Path | Contents |
|---|---|
| `/data` | Certificates, their keys, and other state. Keep it in a volume, or Caddy requests every certificate again after an update. |
| `/config` | The last configuration. At every start, Caddy makes it again, or in `server` mode gets it from the controller. So a `tmpfs` is enough. |

Both must be writable by the user that the container runs as. By default, that's `65534:65534` (`nobody`).

## Use a Caddyfile instead

The image also runs without Docker's labels, as plain Caddy. Put a Caddyfile in the folder `caddy`, mount that
folder, and change the command:

```yaml
    command: [run, --adapter, caddyfile, --config, /etc/caddy/Caddyfile]
    environment:
      CADDY_DOCKER_MODE: server           # so that the health check doesn't look for Docker
    volumes:
      - ./caddy:/etc/caddy:ro
```

Mount the folder and not only the file, because many editors replace the file when they save, and the container then
keeps the old one. After a change, run the following command, with the name of your service:

```sh
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

Caddy doesn't need the Docker socket and `group_add` then, so remove them. Also leave `CADDY_CONTROLLER_NETWORK` unset,
or the health check looks for the admin API there.

If the Caddyfile has an `admin` option, set `CADDY_ADMIN` to the same address, so that the health check finds the admin
API. It can't have placeholders, and if the option has `origins`, they must include the address.
