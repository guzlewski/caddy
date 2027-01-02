# Health check

The image's `HEALTHCHECK` runs `caddy healthcheck` every 30 seconds. What it checks depends on `CADDY_DOCKER_MODE`:

| Mode | Healthy if |
|---|---|
| `controller` | The Docker API answers. |
| `server` | Caddy's admin API answers. |
| `standalone` | Both answer. |

To see why a container is unhealthy, run the check yourself. It prints the reason:

```sh
docker compose exec server caddy healthcheck
```

Name the service that's unhealthy, such as `controller`, or `caddy` in the [standalone](standalone.md) setup. If Docker
says that it's restarting or not running, look at `docker compose logs` instead. A common reason is the wrong group in
`group_add`.

It doesn't check your sites. A server is healthy before it has any, and also after a configuration that it couldn't
load, because it goes on with the last good one. A controller is healthy even if it can't reach the server. Its log says
what happened:

| In the controller's log | Meaning |
|---|---|
| `Successfully configured` | The server took the configuration. If it restarted since then, [it may have lost it](maintenance.md#if-all-sites-are-down-after-the-server-restarted). |
| `Failed to send configuration to` | The controller can't connect, or the server refuses the configuration. |
| Neither | The controller finds no server. It isn't running, lacks the label `caddy_controlled_server`, or has no address in the controller's `CADDY_CONTROLLER_NETWORK`. |

Docker doesn't restart an unhealthy container, and tells nobody about it. If the controller is unhealthy, fix it before
you update or restart an app, although your sites still work. Caddy doesn't notice new addresses, and could send
visitors to the wrong app.

## Watch your sites

The health check doesn't notice if Caddy can't renew a certificate, for example because the Cloudflare token has
expired. Caddy starts to try when a third of the certificate's lifetime is left, and logs errors from `tls.renew`. So
let a monitor on another machine open one of your sites regularly. It should warn you if the site doesn't answer, or if
its certificate expires in less than 10 days.

For a site that Cloudflare proxies, the monitor sees Cloudflare's certificate instead of Caddy's. So let it connect to
your server's own IP address, with the site's name.

## Settings

The check reads the same variables as caddy-docker-proxy:

- `DOCKER_HOST`, `DOCKER_TLS_VERIFY`, and `DOCKER_CERT_PATH` say where the Docker API is.
- `CADDY_ADMIN` says where the admin API is. With `off`, it isn't checked. Without a value, the check uses port 2019 on
  `127.0.0.1`, or in `server` mode on the container's IP address in `CADDY_CONTROLLER_NETWORK`. In the setup with
  three containers, don't set it. On the server alone, it makes the container unhealthy, because each configuration
  moves the admin API. On the controller, it leaves the server's admin API
  [without protection](security.md#the-admin-api).

It can't see an `admin` address that's set with labels or in a Caddyfile, the command's flags, or an env file.
