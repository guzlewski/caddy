# Caddy with Docker Proxy and Cloudflare

A minimal Caddy image built `FROM scratch` with these plugins:

- [caddy-docker-proxy](https://github.com/lucaslorentz/caddy-docker-proxy): builds the Caddy config from Docker labels
- [caddy-dns/cloudflare](https://github.com/caddy-dns/cloudflare): ACME DNS-01 challenges through Cloudflare
- [caddy-cloudflare-ip](https://github.com/guzlewski/caddy-cloudflare-ip): Cloudflare's IP ranges for
  `trusted_proxies`, so Caddy sees the real client IP behind Cloudflare's proxy

The image contains only the `caddy` binary, a small healthcheck binary, CA certificates,
`/etc/mime.types` (for serving static files) and timezone data.

```text
ghcr.io/guzlewski/caddy:latest
ghcr.io/guzlewski/caddy:<caddy version>    e.g. 2.11.9
```

Both tags are multi-arch images for `linux/amd64` and `linux/arm64`; Docker pulls the right
one automatically. Images are built, smoke-tested on native amd64 and arm64 runners, and
pushed from `master` by GitHub Actions.

Both tags are rebuilt whenever a plugin or the base image is updated, so `2.11.9` can change
without a new Caddy release. For an exact build, pin the digest
(`ghcr.io/guzlewski/caddy@sha256:…`); images are kept for at least 90 days after they are pushed.

## Usage

The image runs as a non-root, read-only container (`65534:65534`, i.e. `nobody`, by
default). Caddy stores its config in `/config` and its certificates and other state in
`/data`.

The most secure setup, used in the first example below, splits caddy-docker-proxy into
three containers:

- **socket-proxy**: the only container with the Docker socket; allows only the read-only
  calls caddy-docker-proxy needs.
- **controller**: watches Docker through the socket proxy and generates the config; has no
  internet access.
- **server**: serves traffic and never touches Docker.

Other setups are described in [Other setups](#other-setups).

The user and group IDs in the examples are Unraid's: containers run as `99:100`
(`nobody:users`), and the Docker socket belongs to group `281`, which is added with
`group_add` wherever the socket is read. On other hosts, use any unprivileged user, put the
host's `docker` group (`stat -c %g /var/run/docker.sock`) in `group_add`, and change every
`99` to match.

### Socket proxy, controller and server

The server faces the internet and has no access to Docker at all. The controller talks to
[wollomatic/socket-proxy](https://github.com/wollomatic/socket-proxy) over a unix socket on
a shared tmpfs volume, and the controller itself has no internet access.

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
  proxy_network: {}                    # server <-> apps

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

Notes:

- The server binds ports 80 and 443 as user 99 without any capabilities. This works because
  Docker sets `net.ipv4.ip_unprivileged_port_start=0` in containers by default. Other
  runtimes (e.g. rootless Podman) may need that sysctl set explicitly.
- `CADDY_CONTROLLER_NETWORK` must be the same on both containers: the server opens its admin
  API on its IP in that network, and the controller pushes the config there. Leave
  `CADDY_ADMIN` unset on both. Each push moves the server's admin API to the controller's
  `CADDY_ADMIN`, so a value must be the same on both and be port 2019 on the server's fixed
  IP in that network (e.g. `tcp/172.31.255.2:2019` with an `ipv4_address`). Never use `off`
  on the server, which blocks the pushes, or a wildcard such as `:2019`, which opens the
  admin API, without any Host check, to every network the server is on.
- Both containers keep `/config` on a tmpfs. Its contents are regenerated on every start
  (the controller rebuilds the Caddyfile from Docker labels, the server gets its config from
  the controller), so the autosave files the healthcheck reads always come from the
  current run.

To see the Caddyfile the controller generated (the image has no shell or `cat`, but
`caddy fmt` prints the file):

```sh
docker compose exec controller caddy fmt /config/caddy/Caddyfile.autosave
```

### Behind Cloudflare's proxy

When sites are proxied by Cloudflare (orange cloud), Caddy sees Cloudflare's IPs as the
clients. To log and match on the real client IP, add these labels to the controller:

```yaml
      caddy.servers.trusted_proxies: cloudflare
      caddy.servers.client_ip_headers: CF-Connecting-IP
```

Only requests from Cloudflare's IP ranges may set the client IP; Cloudflare overwrites
`CF-Connecting-IP`, so clients cannot spoof it. Don't add `X-Forwarded-For`: Cloudflare
appends to it, so its first entry is whatever the client sent. The server downloads the
ranges and refreshes them hourly; until the first download succeeds it uses a snapshot built
into the image.

If other proxies on your network also forward traffic to Caddy, trust them too by listing
their IPs or CIDRs:

```yaml
      caddy.servers.trusted_proxies: cloudflare 192.168.1.10
```

`private_ranges` trusts all private IPs, but only use it if no client can reach Caddy from
one. Docker's userland proxy (e.g. for IPv6 clients) and rootless port forwarding make
clients appear to come from the bridge gateway, a private IP, so any client could set its own
IP. For the same reason, never list a Docker bridge gateway (e.g. `172.18.0.1`) as a proxy.
Check that `remote_ip` in Caddy's access log is the real client for direct requests over both
IPv4 and IPv6.

Caddy believes the `CF-Connecting-IP` header in every request from trusted proxies. A proxy
normally passes on the headers its clients send, so a client could add
`CF-Connecting-IP: 1.2.3.4` and Caddy would log and match it as `1.2.3.4`. To prevent that,
configure each of those proxies to replace `CF-Connecting-IP` with the IP of the client
connecting to it, e.g. in nginx:

```nginx
proxy_set_header CF-Connecting-IP $remote_addr;
```

### Labels are configuration

caddy-docker-proxy turns the `caddy*` labels of **every** container on the host into Caddy
config, whatever network the container is on. Whoever can label a container, including the
publisher of an image that ships `caddy*` labels, can route any hostname and make Caddy read
any file it can read, e.g. the Cloudflare token
(`respond {file./run/secrets/cloudflare_api_token}`) or the certificate keys in `/data`.
With the Docker socket mounted directly, a label can even proxy to the socket, i.e. hand out
the host. Only run images you trust, check `docker inspect` for labels you did not write,
and keep the Cloudflare token limited to `Zone:DNS:Edit` on the zones Caddy serves.

### Other setups

#### Controller and server without a socket proxy

The controller can read the Docker socket directly instead of going through the socket
proxy. Start from the example above, remove the `socket-proxy` service and the
`docker_socket` volume, and change the controller to the following (keeping its labels):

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

The server is unchanged and still has no access to Docker. The controller has no internet
access, but `:ro` does not limit what the Docker API allows: whoever takes over the
controller controls Docker, i.e. the host.

#### Standalone

caddy-docker-proxy's default is **standalone** mode: a single container both watches Docker
and serves traffic, so the internet-facing process also has access to the Docker API. This
is what runs without `CADDY_DOCKER_MODE`.

In standalone mode Caddy reads the Docker API either from the socket itself or through a
Docker socket proxy set with `DOCKER_HOST`
(e.g. [wollomatic/socket-proxy](https://github.com/wollomatic/socket-proxy) or
[tecnativa/docker-socket-proxy](https://github.com/Tecnativa/docker-socket-proxy)). The
proxy must allow `/_ping`, and `GET` on `info`, `events`, `containers/json` and `networks`.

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
      # Through a socket proxy instead of the socket (see below):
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

Mounting the socket is the simplest setup, but `:ro` does not limit what the Docker API
allows: anyone who takes over Caddy controls Docker, i.e. the host. A socket proxy that only
allows the calls above avoids that. Put the proxy on its own `internal: true` network that
only Caddy joins, not on `proxy_network`: a TCP socket proxy does not check who connects, so
every app on a shared network could use it too.

## Healthcheck

The image has a built-in `HEALTHCHECK` (`/bin/healthcheck`). It reads the same environment
variables as caddy-docker-proxy and checks different things depending on the mode:

| Mode           | Healthy when |
|----------------|--------------|
| `server`       | The admin API accepts connections, and `autosave.json` contains an HTTP app. |
| `standalone`   | The Docker API answers `HEAD /_ping` with 2xx, and the `server` checks pass. |
| `controller`   | The Docker API answers `HEAD /_ping` with 2xx, and `Caddyfile.autosave` exists and is not empty. |

The mode comes from `CADDY_DOCKER_MODE`; like caddy-docker-proxy, any other value means
`standalone`. Set the mode with `CADDY_DOCKER_MODE`, not with the `--mode` flag: the
healthcheck does not read command-line flags.

Other environment variables it uses:

| Variable                   | Effect |
|----------------------------|--------|
| `CADDY_ADMIN`              | Server and standalone mode: the admin API address, e.g. `localhost:2999` or `tcp/172.31.255.2:2019`; `off` skips the admin API check. Defaults to port 2019 on `127.0.0.1`, or in server mode on this container's IP in `CADDY_CONTROLLER_NETWORK`. In server mode it must match the controller's. An `admin` address set with labels is not read. |
| `CADDY_CONTROLLER_NETWORK` | Server mode without `CADDY_ADMIN`: a CIDR. An invalid CIDR makes the check fail. |
| `DOCKER_HOST`              | Controller and standalone mode: Docker API address. Supports `unix://`, `tcp://` and `http://` without TLS; defaults to `unix:///var/run/docker.sock`. `CADDY_DOCKER_SOCKETS` is not read. |
| `XDG_CONFIG_HOME`          | Where the autosave files are read from (`$XDG_CONFIG_HOME/caddy/`); the image sets it to `/config`. |

In standalone and server mode the container is unhealthy until at least one site is
configured, because there is no HTTP app to serve until then.

The check makes no HTTP requests to the admin API, so it adds nothing to Caddy's logs.
Because it only looks at the autosave files, keep `/config` on a tmpfs as in the example:
on a persistent volume, a file left over from a previous run counts as present right after
a restart.

## Development

```sh
docker build -t caddy:dev .
bash tests/smoke.sh caddy:dev
```

The smoke tests start a standalone container against the host's Docker socket
(`/var/run/docker.sock`, or set `DOCKER_SOCK`), so they need access to it.

Plugin versions are pinned in the `Dockerfile` and kept up to date by Renovate.

## License

[MIT](LICENSE)
