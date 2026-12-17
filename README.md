# Caddy image with Docker Proxy and Cloudflare

This is a minimal Caddy image for Docker hosts. Caddy builds its configuration from Docker labels,
gets certificates through Cloudflare, and logs the real client IP behind Cloudflare's proxy. The
image is built `FROM scratch` and runs as a non-root, read-only container.

The image includes the following plugins:

- [caddy-docker-proxy](https://github.com/lucaslorentz/caddy-docker-proxy) builds the Caddy
  configuration from Docker labels.
- [caddy-dns/cloudflare](https://github.com/caddy-dns/cloudflare) solves ACME DNS-01 challenges
  through Cloudflare.
- [caddy-cloudflare-ip](https://github.com/guzlewski/caddy-cloudflare-ip) supplies Cloudflare's IP
  ranges to `trusted_proxies`, so Caddy logs and matches the real client IP behind Cloudflare's
  proxy.

Besides the `caddy` binary, the image contains only CA certificates, `/etc/mime.types` for serving
static files, and timezone data.

## Image tags

The image is published with the following tags:

| Tag | Description |
|---|---|
| `ghcr.io/guzlewski/caddy:latest` | The latest build. |
| `ghcr.io/guzlewski/caddy:CADDY_VERSION` | The latest build of a Caddy version, for example `2.11.9`. |

Both tags are multi-platform images for `linux/amd64` and `linux/arm64`, and Docker pulls the right
one automatically. GitHub Actions builds every image from `master`, runs the smoke tests on native
amd64 and arm64 runners, and only then pushes it.

Both tags are rebuilt whenever a plugin or the base image is updated, so `2.11.9` can change
without a new Caddy release. For an exact build, pin the digest:
`ghcr.io/guzlewski/caddy@sha256:DIGEST`, where `DIGEST` is the image digest from the registry.
Images are kept for at least 90 days after they're pushed.

Every image has a build provenance attestation that records the commit and workflow it was built
from. To read it, run the following command:

```sh
docker buildx imagetools inspect ghcr.io/guzlewski/caddy:latest --format '{{json .Provenance}}'
```

## Choose a setup

The image runs as user `65534:65534` (`nobody`) by default. Caddy stores its configuration in
`/config`, and its certificates and other state in `/data`.

caddy-docker-proxy can run in one of the following setups, from most to least isolated:

- **[Socket proxy, controller, and server](#run-a-socket-proxy-controller-and-server)**: the
  socket proxy is the only container with the Docker socket, and it allows only the read-only calls
  caddy-docker-proxy needs. The controller watches Docker through the socket proxy and generates the
  configuration, without internet access. The server serves traffic and never touches Docker. Use
  this setup unless you have a reason not to.
- **[Controller and server without a socket proxy](#run-a-controller-and-server-without-a-socket-proxy)**:
  the controller reads the Docker socket directly.
- **[Standalone](#run-caddy-standalone)**: one container both watches Docker and serves traffic.

The examples use Unraid's user and group IDs: containers run as `99:100` (`nobody:users`), and the
Docker socket belongs to group `281`, which `group_add` adds wherever the socket is read. On other
hosts, use any unprivileged user, change every `99` to match, and set `group_add` to the group that
owns the Docker socket. To find that group, run the following command:

```sh
stat -c %g /var/run/docker.sock
```

### Run a socket proxy, controller, and server

In this setup, the server faces the internet and has no access to Docker. The controller talks to
[wollomatic/socket-proxy](https://github.com/wollomatic/socket-proxy) over a unix socket on a
shared tmpfs volume, and the controller has no internet access.

To run the setup, use the following `compose.yaml`:

```yaml
x-hardening: &hardening
  restart: unless-stopped
  read_only: true
  cap_drop: [ALL]
  security_opt: ['no-new-privileges:true']

services:
  socket-proxy:
    <<: *hardening
    image: ghcr.io/wollomatic/socket-proxy:1
    user: '99:100'
    group_add: ['281']                 # Unraid: docker group (owns the socket)
    environment:
      SP_ALLOWHEALTHCHECK: 'true'
      SP_ALLOW_GET: '/v\d+\.\d+/(info|events|containers/json|networks)'
      SP_ALLOW_HEAD: /_ping            # used by the controller's healthcheck
      SP_PROXYSOCKETENDPOINT: /socket/docker.sock
      SP_STOPONWATCHDOG: 'true'
      SP_WATCHDOGINTERVAL: '10'
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - docker_socket:/socket
    network_mode: none
    healthcheck:
      test: ['CMD', './healthcheck']
      start_period: 5s

  controller:
    <<: *hardening
    image: ghcr.io/guzlewski/caddy:latest
    user: '99:100'
    depends_on:
      socket-proxy: {condition: service_healthy}
    environment:
      CADDY_DOCKER_MODE: controller
      CADDY_CONTROLLER_NETWORK: 172.31.255.0/24
      CADDY_INGRESS_NETWORKS: proxy_network
      DOCKER_HOST: unix:///socket/docker.sock
    volumes:
      - docker_socket:/socket:ro
    tmpfs: ['/config:size=1m,uid=99,mode=0700']
    networks: [caddy_network]
    labels:
      # Reusable snippet: DNS-01 certificates through Cloudflare
      caddy_0: (tls-cloudflare)
      caddy_0.tls.dns: cloudflare {file./run/secrets/cloudflare_api_token}
      caddy_0.tls.resolvers: 1.1.1.1
      # Wildcard certificate; unknown subdomains are rejected
      caddy_1: '*.example.com'
      caddy_1.import: tls-cloudflare
      caddy_1.abort: ''

  server:
    <<: *hardening
    image: ghcr.io/guzlewski/caddy:latest
    user: '99:100'
    depends_on:
      controller: {condition: service_healthy}
    ports: ['80:80', '443:443', '443:443/udp']
    environment:
      CADDY_DOCKER_MODE: server
      CADDY_CONTROLLER_NETWORK: 172.31.255.0/24
    volumes:
      - ./server/data:/data
    tmpfs: ['/config:size=8m,uid=99,mode=0700']
    secrets: [cloudflare_api_token]
    networks: [caddy_network, proxy_network]
    labels:
      caddy_controlled_server: ''

  # Example app, served at https://whoami.example.com
  whoami:
    image: traefik/whoami
    networks: [proxy_network]
    labels:
      caddy: whoami.example.com
      caddy.import: tls-cloudflare
      caddy.reverse_proxy: '{{upstreams 80}}'

networks:
  caddy_network:                       # controller <-> server only, no internet access
    internal: true
    ipam:
      config:
        - subnet: 172.31.255.0/24
  proxy_network:                       # server <-> apps
    name: proxy_network                # CADDY_INGRESS_NETWORKS matches this exact name

volumes:
  docker_socket:
    driver_opts:
      type: tmpfs
      device: tmpfs
      o: 'size=4k,uid=99,mode=0700,noexec,nosuid,nodev'

secrets:
  cloudflare_api_token:
    file: ./secrets/cloudflare_api_token   # must be readable by uid 99
```

Keep the following in mind:

- The server binds ports 80 and 443 as user 99 without any capabilities. This works because Docker
  sets `net.ipv4.ip_unprivileged_port_start=0` in containers by default. Other runtimes, such as
  rootless Podman, might need that sysctl set explicitly.
- Set the same `CADDY_CONTROLLER_NETWORK` on both containers: the server opens its admin API on its
  IP in that network, and the controller pushes the configuration there.
- Leave `CADDY_ADMIN` unset on both containers. Each push moves the server's admin API to the
  controller's `CADDY_ADMIN`, so if you set it, set the same value on both: port 2019 on the
  server's fixed IP in that network, for example `tcp/172.31.255.2:2019` with an `ipv4_address`.
  Never set `off` on the server, which blocks the pushes, or a wildcard such as `:2019`, which opens
  the admin API, without any Host check, to every network the server is on.
- The socket proxy allows only the calls caddy-docker-proxy makes when `CADDY_INGRESS_NETWORKS` is
  set. Without it, caddy-docker-proxy also inspects its own container and networks.
- Both containers keep `/config` on a tmpfs, because its contents are regenerated on every start:
  the controller rebuilds the Caddyfile from Docker labels, and the server gets its configuration
  from the controller.

The image has no shell or `cat`. To see the Caddyfile that the controller generated, print it with
`caddy fmt`:

```sh
docker compose exec controller caddy fmt /config/caddy/Caddyfile.autosave
```

### Run a controller and server without a socket proxy

The controller can read the Docker socket directly instead of going through the socket proxy. To
set this up, start from the [socket proxy setup](#run-a-socket-proxy-controller-and-server):

1. Remove the `socket-proxy` service.
2. Remove the `docker_socket` volume.
3. Replace the controller with the following service, keeping its labels:

```yaml
  controller:
    <<: *hardening
    image: ghcr.io/guzlewski/caddy:latest
    user: '99:100'
    group_add: ['281']                 # Unraid: docker group (owns the socket)
    environment:
      CADDY_DOCKER_MODE: controller
      CADDY_CONTROLLER_NETWORK: 172.31.255.0/24
      CADDY_INGRESS_NETWORKS: proxy_network
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    tmpfs: ['/config:size=1m,uid=99,mode=0700']
    networks: [caddy_network]
```

The server is unchanged and still has no access to Docker. The controller still has no internet
access, but `:ro` doesn't limit what the Docker API allows: an attacker who gains control of the
controller controls Docker, and with it the host.

### Run Caddy standalone

Standalone is caddy-docker-proxy's default mode, used when `CADDY_DOCKER_MODE` isn't set. A single
container both watches Docker and serves traffic, so the process that faces the internet also has
access to the Docker API.

Caddy reads the Docker API either from the socket itself or through a Docker socket proxy set in
`DOCKER_HOST`, such as [wollomatic/socket-proxy](https://github.com/wollomatic/socket-proxy) or
[tecnativa/docker-socket-proxy](https://github.com/Tecnativa/docker-socket-proxy). With
`CADDY_INGRESS_NETWORKS` set, as in the following example, the proxy must allow `/_ping`, and `GET`
on `info`, `events`, `containers/json`, and `networks`. Without it, caddy-docker-proxy also inspects
its own container and networks.

To run Caddy standalone, use the following `compose.yaml`:

```yaml
services:
  caddy:
    image: ghcr.io/guzlewski/caddy:latest
    restart: unless-stopped
    read_only: true
    cap_drop: [ALL]
    security_opt: ['no-new-privileges:true']
    user: '99:100'
    group_add: ['281']                 # Unraid: docker group; remove when using DOCKER_HOST
    ports: ['80:80', '443:443', '443:443/udp']
    environment:
      CADDY_INGRESS_NETWORKS: proxy_network
      # Through a socket proxy instead of the socket:
      # DOCKER_HOST: tcp://socket-proxy:2375
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro   # remove when using DOCKER_HOST
      - ./data:/data
    tmpfs: ['/config:size=8m,uid=99,mode=0700']
    networks: [proxy_network]

  # Example app, served at https://whoami.example.com
  whoami:
    image: traefik/whoami
    networks: [proxy_network]
    labels:
      caddy: whoami.example.com
      caddy.reverse_proxy: '{{upstreams 80}}'

networks:
  proxy_network:
    name: proxy_network
```

Mounting the socket is the simplest setup, but `:ro` doesn't limit what the Docker API allows: an
attacker who gains control of Caddy controls Docker, and with it the host. A socket proxy that allows
only the calls caddy-docker-proxy needs avoids that. Put the proxy on its own `internal: true`
network that only Caddy joins, not on `proxy_network`: a TCP socket proxy doesn't check who
connects, so every app on a shared network could use it too.

## Use Caddy behind Cloudflare's proxy

When Cloudflare proxies your sites (orange cloud), Caddy gets Cloudflare's IPs as the client IPs. To
log and match the real client IP, add the following labels to the controller, or to the Caddy
container in standalone mode:

```yaml
      caddy.servers.trusted_proxies: cloudflare
      caddy.servers.client_ip_headers: CF-Connecting-IP
```

Only requests from Cloudflare's IP ranges can set the client IP, and Cloudflare overwrites
`CF-Connecting-IP`, so clients can't spoof it. Don't use `X-Forwarded-For` instead: Cloudflare
appends to it, so its first entry is whatever the client sent.

Caddy downloads Cloudflare's IP ranges and refreshes them every hour. Until the first download
succeeds, it uses a snapshot built into the image.

### Trust other proxies

If other proxies on your network also forward traffic to Caddy, list their IPs or CIDRs after
`cloudflare`:

```yaml
      caddy.servers.trusted_proxies: cloudflare 192.168.1.10
```

Caddy uses the `CF-Connecting-IP` header in every request from a trusted proxy. A proxy normally
passes on the headers its clients send, so a client could add `CF-Connecting-IP: 1.2.3.4` and Caddy
would log and match it as `1.2.3.4`. To prevent that, configure each of those proxies to replace
`CF-Connecting-IP` with the IP of the client that connects to it. For example, in nginx:

```nginx
proxy_set_header CF-Connecting-IP $remote_addr;
```

Use `private_ranges`, which trusts all private IPs, only if no client can reach Caddy from a private
IP. Docker's userland proxy, used for example for IPv6 clients, and rootless port forwarding make
clients appear to come from the bridge gateway, which has a private IP, so any client could set its
own IP. For the same reason, never list a Docker bridge gateway, such as `172.18.0.1`, as a proxy.

To confirm the setup, check that `remote_ip` in Caddy's access log is the real client for direct
requests over both IPv4 and IPv6.

## Docker labels and security

caddy-docker-proxy turns the `caddy*` labels of **every** container on the host into Caddy
configuration, whatever network the container is on. Whoever can label a container, including the
publisher of an image that ships `caddy*` labels, can route any hostname and make Caddy read any
file it can read. For example, `respond {file./run/secrets/cloudflare_api_token}` exposes the
Cloudflare token, and the same works for the certificate keys in `/data`. When the Docker socket is
mounted directly in standalone mode, a label can even proxy to the socket, which gives control of
the host.

To limit that risk:

- Run only images you trust.
- Check `docker inspect` for labels you didn't write.
- Limit the Cloudflare token to `Zone:DNS:Edit` on the zones Caddy serves.

## Health check

The image has a built-in `HEALTHCHECK` that runs `caddy healthcheck`. It reads the same
environment variables as caddy-docker-proxy and checks different things depending on the mode:

| Mode | Healthy when |
|---|---|
| `server` | The admin API answers `/metrics` with Caddy's metrics. |
| `standalone` | The Docker API answers a ping, and the `server` check passes. |
| `controller` | The Docker API answers a ping. caddy-docker-proxy turns the admin API off in this mode. |

The mode comes from `CADDY_DOCKER_MODE`, and, as in caddy-docker-proxy, any other value means
`standalone`. Set the mode with `CADDY_DOCKER_MODE`, not with the `--mode` flag: the healthcheck
doesn't read command-line flags.

The health check also reads the following environment variables:

| Variable | Description |
|---|---|
| `CADDY_ADMIN` | Server and standalone mode. The admin API address, for example `localhost:2999` or `tcp/172.31.255.2:2019`; `off` skips the admin API check. Defaults to port 2019 on `127.0.0.1`, or in server mode on this container's IP in `CADDY_CONTROLLER_NETWORK`. In server mode, it must match the controller's. An `admin` address set with labels isn't read. |
| `CADDY_CONTROLLER_NETWORK` | Server mode without `CADDY_ADMIN`. A CIDR; an invalid CIDR makes the check fail. |
| `DOCKER_HOST` | Controller and standalone mode. The Docker API address, read by Docker's own client as caddy-docker-proxy does, with TLS through `DOCKER_TLS_VERIFY` and `DOCKER_CERT_PATH`. Defaults to `unix:///var/run/docker.sock`. `CADDY_DOCKER_SOCKETS` isn't read. |

A server counts as healthy before it has any sites, and after a configuration fails to load,
because Caddy keeps serving the previous one.

The healthcheck reads the live state of the running Caddy, not files. It requests only `/metrics`
from the admin API, which Caddy logs at debug level, so it adds nothing to the default logs.

## Development

The repository has the following layout:

```text
Dockerfile        builds Caddy with the plugins and the healthcheck into a scratch image
healthcheck/      the caddy healthcheck command, built into Caddy
tests/smoke.sh    end-to-end checks against a built image
```

To build and test the image, you need Docker and access to its socket: the smoke tests start a
standalone container against the host's Docker socket, `/var/run/docker.sock`, or the path in
`DOCKER_SOCK`. Run the following commands:

```sh
docker build -t caddy:dev .
bash tests/smoke.sh caddy:dev
```

The last line of the output is `All smoke tests passed for caddy:dev.` To also check the Caddy
version, set `EXPECTED_VERSION`, for example `EXPECTED_VERSION=2.11.9`.

To lint the healthcheck, run `golangci-lint run` in the `healthcheck` directory.

Renovate keeps the plugin versions in the `Dockerfile`, the base image, and the GitHub Actions up to
date. After CI passes, it merges updates other than major ones automatically, 3 days after their
release, and security fixes without waiting. The healthcheck's `go.mod` only sets minimum versions,
because the builder image and caddy-docker-proxy decide the versions that are built.

## License

This project is licensed under the [MIT License](LICENSE).
