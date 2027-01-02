# Setup

This setup splits Caddy in three, so that the container that faces the internet never touches Docker:

- The **socket proxy** is the only container with the Docker socket. It allows only the read-only calls that
  caddy-docker-proxy needs.
- The **controller** reads your containers' labels through the socket proxy and turns them into Caddy's configuration. It
  has no internet access.
- The **server** gets its configuration from the controller and serves your sites.

If you'd rather run a single container, see [Standalone](standalone.md). It's simpler, but less isolated.

## Before you begin

- You need Docker Engine 28 or later on Linux, with Docker Compose.
- Your domain's DNS must be at Cloudflare, because the server gets its certificates through it.
- Every container runs as its own user and group: `10001` is the server, `10002` the controller, and `10003` the socket
  proxy. They don't have to exist on your host. If one is already taken, choose another, and change it everywhere. On Unraid,
  you can use `99:100` (`nobody:users`) for all three instead: then change each of these user IDs to `99`, and each group ID
  to `100`.
- The socket proxy also needs the group of the Docker socket. The examples have Unraid's, `281`. On another host, find it, and
  put it in `group_add`:

  ```sh
  stat -c %g /var/run/docker.sock
  ```

- Read [Labels are configuration](security.md#labels-are-configuration). Whoever can label a container controls Caddy.

## Set up

1. In Cloudflare, create an API token with the permission `Zone:DNS:Edit`, only for the zones that Caddy will serve.

2. In the folder for your `compose.yaml`, store the token, and create the folder for the certificates. Paste the token
   when `read` waits for it, and press Enter:

   ```sh
   mkdir -p secrets server/data
   (umask 077 && read -rs token && printf %s "$token" > secrets/cloudflare_api_token)
   sudo chown -R 10001:10001 secrets server/data
   ```

3. Create the `compose.yaml`, and replace `example.com` with your domain:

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
       user: '10003:10003'
       group_add: ['281']                 # the group of the Docker socket
       environment:
         SP_ALLOWHEALTHCHECK: 'true'
         SP_ALLOW_GET: '/v\d+\.\d+/(info|events|containers/json|networks)'
         SP_ALLOW_HEAD: /_ping
         SP_PROXYSOCKETENDPOINT: /socket/docker.sock
         SP_PROXYSOCKETENDPOINTFILEMODE: '0660'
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
       user: '10002:10002'
       group_add: ['10003']               # the group of the socket proxy
       depends_on:
         socket-proxy: {condition: service_healthy}
       environment:
         CADDY_DOCKER_MODE: controller
         CADDY_CONTROLLER_NETWORK: 172.31.255.0/24
         CADDY_INGRESS_NETWORKS: proxy_network
         DOCKER_HOST: unix:///socket/docker.sock
       volumes:
         - docker_socket:/socket:ro
       tmpfs: ['/config:size=1m,uid=10002,mode=0700']
       networks: [caddy_network]
       labels:
         # A snippet that the sites import: certificates through Cloudflare
         caddy_0: (tls-cloudflare)
         caddy_0.tls.dns: cloudflare {file./run/secrets/cloudflare_api_token}
         caddy_0.tls.resolvers: 1.1.1.1
         # A wildcard certificate, and no answer for unknown subdomains
         caddy_1: '*.example.com'
         caddy_1.import: tls-cloudflare
         caddy_1.abort: ''

     server:
       <<: *hardening
       image: ghcr.io/guzlewski/caddy:latest
       user: '10001:10001'
       depends_on:
         controller: {condition: service_healthy}
       ports: ['80:80', '443:443', '443:443/udp']
       environment:
         CADDY_DOCKER_MODE: server
         CADDY_CONTROLLER_NETWORK: 172.31.255.0/24
       volumes:
         - ./server/data:/data
       tmpfs: ['/config:size=8m,uid=10001,mode=0700']
       secrets: [cloudflare_api_token]
       networks: [caddy_network, proxy_network]
       labels:
         caddy_controlled_server: ''

     # An example app at https://whoami.example.com
     whoami:
       image: traefik/whoami
       networks: [proxy_network]
       labels:
         caddy: whoami.example.com
         caddy.import: tls-cloudflare
         caddy.reverse_proxy: '{{upstreams 80}}'

   networks:
     caddy_network:                       # only the controller and the server
       internal: true                     # no internet access
       driver_opts:
         com.docker.network.bridge.gateway_mode_ipv4: isolated   # no access from the host
       ipam:
         config:
           - subnet: 172.31.255.0/24
     proxy_network:                       # the server and your apps
       name: proxy_network                # CADDY_INGRESS_NETWORKS needs this exact name

   volumes:
     docker_socket:
       driver_opts:
         type: tmpfs
         device: tmpfs
         o: 'size=4k,uid=10003,gid=10003,mode=0750,noexec,nosuid,nodev'

   secrets:
     cloudflare_api_token:
       file: ./secrets/cloudflare_api_token
   ```

4. Start it, and wait until every container is healthy:

   ```sh
   docker compose up -d --wait
   ```

5. In Cloudflare, point `whoami.example.com` to your server, and open it. The first certificate can take a minute or
   two. If it doesn't come, `docker compose logs server` says why. If it says that the API token appears invalid, the
   whole token is in that line, and also in the controller's log. Remove it before you show them to anyone.

If Cloudflare proxies your sites (the orange cloud), also [set the SSL/TLS mode](cloudflare.md#set-the-ssltls-mode) and
[set up the real client IP](cloudflare.md#show-the-real-client-ip). If your host has a public IPv6 address, also
[turn on IPv6 in the network](#visitors-over-ipv6).

## Add a site

Give the app's container three labels, and connect it to `proxy_network`:

```yaml
    networks: [default, proxy_network]
    labels:
      caddy: app.example.com
      caddy.import: tls-cloudflare
      caddy.reverse_proxy: '{{upstreams 8080}}'   # the port that the app listens on in its container
```

Keep `default` if the app needs other services of its `compose.yaml`, such as a database. Leave those off
`proxy_network`, because [all apps there can reach each other](security.md#your-apps-can-reach-each-other).

Caddy picks up the change when the container starts. For an app in another `compose.yaml`, declare `proxy_network` there
with `external: true`. The
[caddy-docker-proxy documentation](https://github.com/lucaslorentz/caddy-docker-proxy#labels-to-caddyfile-conversion)
explains how labels become a Caddyfile.

## Visitors over IPv6

In this setup, `proxy_network` has only IPv4. If a visitor reaches your host over IPv6, Docker passes the request on, and it
seems to come from the network's gateway, which has a private address. So a rule that lets in only private addresses lets in
everyone who comes over IPv6. Caddy also doesn't recognize Cloudflare when it connects over IPv6.

If your host has a public IPv6 address, turn on IPv6 in the network:

```yaml
networks:
  proxy_network:
    name: proxy_network
    enable_ipv6: true
```

Leave it out if IPv6 is turned off in the host's kernel, with `ipv6.disable=1`. Docker can't create such a network there.

If the setup is already running, the network has to be created again. All sites are down until that's done:

1. Run `docker compose down` for every other `compose.yaml` with an app in `proxy_network`. Take out containers that don't
   come from a `compose.yaml` with `docker network disconnect proxy_network CONTAINER`. To see which ones are still connected,
   run `docker network inspect proxy_network`.
2. Run `docker compose down` here. If another container is still connected, Docker can't remove the network.
3. Add the line, and run `docker compose up -d --wait`.
4. Start the other apps again, and connect the containers that you took out with
   `docker network connect proxy_network CONTAINER`.

## Rules for this setup

- **Set the same `CADDY_CONTROLLER_NETWORK` on the controller and the server.** The server opens its admin API on its IP
  in that network, and the controller sends the configuration there. The server doesn't start if the value also covers its
  address in `proxy_network`.
- **Keep `CADDY_DOCKER_MODE: controller` on the controller.** Without it, the controller counts as `standalone`, and doesn't
  start. If it has no `CADDY_CONTROLLER_NETWORK` either, it starts, and opens the server's admin API to your apps.
- **Leave the admin API's address alone.** Don't set `CADDY_ADMIN`, or an `admin` option in labels or a Caddyfile. With each
  configuration, the server's admin API moves there, and then your apps [may reach it](security.md#the-admin-api).
- **Use the same version of this image for both, and [update them together](maintenance.md#updates-and-image-tags).** An
  older controller, or another build of caddy-docker-proxy, can move the server's admin API to where your apps may reach it.
  Your sites still work, so it's easy to miss. An older server refuses a newer controller's configuration. It goes on with
  its last one, but after a restart, all sites are down.
- **Keep `CADDY_INGRESS_NETWORKS` set.** Without it, caddy-docker-proxy also inspects its own container, which the socket
  proxy doesn't allow.
- **Port 80 and 443 need no extra rights.** Docker lets unprivileged users open them in a container. Other runtimes, such as
  rootless Podman, may need the sysctl `net.ipv4.ip_unprivileged_port_start=0`.
