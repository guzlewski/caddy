# Standalone

A single container reads your containers' labels and serves your sites. So the process that faces the internet can also
use the Docker API, and whoever gets control of it controls the host. `:ro` on the socket doesn't change that. If you can,
use the [setup with three containers](setup.md).

[Before you begin](setup.md#before-you-begin) applies here too, with two differences. The only container is Caddy's, which runs
as `10001` and needs the group of the Docker socket itself. And your domain's DNS can be anywhere: this example uses Caddy's
default way to get certificates, which needs ports 80 and 443 to be reachable from the internet.

1. Create the folder for the certificates:

   ```sh
   mkdir -p data && sudo chown 10001:10001 data
   ```

2. Create the `compose.yaml`, and replace `whoami.example.com` with your domain:

   ```yaml
   services:
     caddy:
       image: ghcr.io/guzlewski/caddy:latest
       restart: unless-stopped
       read_only: true
       cap_drop: [ALL]
       security_opt: ['no-new-privileges:true']
       user: '10001:10001'
       group_add: ['281']                 # the group of the Docker socket
       ports: ['80:80', '443:443', '443:443/udp']
       volumes:
         - /var/run/docker.sock:/var/run/docker.sock:ro
         - ./data:/data
       tmpfs: ['/config:size=8m,uid=10001,mode=0700']
       networks: [proxy_network]

     # An example app at https://whoami.example.com
     whoami:
       image: traefik/whoami
       networks: [proxy_network]
       labels:
         caddy: whoami.example.com
         caddy.reverse_proxy: '{{upstreams 80}}'

   networks:
     proxy_network:
       name: proxy_network                # for apps in another compose.yaml
   ```

3. Start it with `docker compose up -d --wait`.

If your host has a public IPv6 address, also [turn on IPv6 in the network](setup.md#visitors-over-ipv6).

To get certificates through Cloudflare instead, add the secret and the `caddy_0` labels from the
[setup](setup.md#set-up) to the `caddy` service, and `caddy.import: tls-cloudflare` to each site.

## Use a socket proxy

To keep the socket out of Caddy's container, run a socket proxy, and remove the socket and `group_add`. Then set two variables
for Caddy: `DOCKER_HOST` to the proxy's address, such as `tcp://socket-proxy:2375`, and `CADDY_INGRESS_NETWORKS` to
`proxy_network`. The proxy must allow `HEAD` on `/_ping`, and `GET` on `info`, `events`, `containers/json`, and `networks`.

Not every socket proxy on TCP checks who connects. So put it on a network of its own, which only Caddy joins, with
`internal: true` and the `driver_opts` of `caddy_network` in the [setup](setup.md#set-up). Never put it on
`proxy_network`, where every app could use it.

The `socket-proxy` from the setup does check, and by default, it allows only its own container. To use it over TCP, copy
it together with `x-hardening`. Then replace `network_mode: none` with the new network, remove `SP_PROXYSOCKETENDPOINT`,
`SP_PROXYSOCKETENDPOINTFILEMODE`, and the `docker_socket` volume, and set `SP_LISTENIP: 0.0.0.0` and `SP_ALLOWFROM: caddy`,
which is the name of Caddy's service.
