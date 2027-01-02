# Security

## Labels are configuration

caddy-docker-proxy reads the `caddy` labels of **every** container on the host, whatever network it's in. Whoever can label a
container can route any of your hostnames, and make Caddy read any file that it can read. That includes whoever publishes an
image, because images can have labels too. For example, `respond {file./run/secrets/cloudflare_api_token}` shows the
Cloudflare token to everyone, and the keys of your certificates in `/data` can leak the same way. In the
[standalone](standalone.md) setup, a label can even give access to the Docker socket, and with it to the host.

So do the following:

- Run only images that you trust.
- Look for labels that you didn't write, with `docker inspect`.
- Limit the Cloudflare token to `Zone:DNS:Edit`, and to the zones that Caddy serves.

### Optional: ignore the labels that come with images

Choose a prefix that nobody can guess, such as `x7f3a9c`. Set it as `CADDY_DOCKER_LABEL_PREFIX` on the controller, or on
Caddy's container if it runs standalone. Then write it instead of `caddy` at the start of all labels, also of
`caddy_controlled_server`. Only `caddy_ingress_network` keeps its name. Caddy ignores the other `caddy` labels then.
This doesn't stop someone who can see your labels.

## The admin API

Whoever reaches the server's admin API can change its whole configuration, and so read the Cloudflare token and the keys of
your certificates. It has no password. In the [setup](setup.md) with three containers, only the controller can reach it:

- It listens in `caddy_network`, which the internet and the host can't reach.
- An app in `proxy_network` could still send its packets straight to that address. So this image closes every connection
  that doesn't come from `CADDY_CONTROLLER_NETWORK`, and logs a warning with the sender's address. If you see one, look into
  that container, because no app does this by accident.

Don't connect other containers to `caddy_network`. In the [standalone](standalone.md) setup, the admin API is only open
inside Caddy's own container.

### Optional: drop packets with a faked address

An app could also fake an address from `caddy_network`. It doesn't get the answers, so it would have to flood the server with
packets and guess blindly. That's unlikely to work, but if you run apps that you don't trust, the kernel can drop these
packets. Add this to the `server` in the setup:

```yaml
    sysctls:
      net.ipv4.conf.all.rp_filter: 1
      net.ipv4.conf.default.rp_filter: 1
```

Leave it out if you connect the server to more networks, and visitors come in through another one than their answers go out
through. The kernel would drop their packets too.

## Your apps can reach each other

All apps in `proxy_network` can reach each other without Caddy, so a sign-in that Caddy adds doesn't protect them there.
With Docker's default rights, an app can also read what Caddy sends to the others. To prevent that, set
`cap_drop: [NET_RAW]` for your apps.

Give an app that you don't trust a network of its own. Connect the server to that network too, and add its exact name to
[`CADDY_INGRESS_NETWORKS`](configuration.md) on the controller. In the [standalone](standalone.md) setup, connect Caddy's
container. It needs the name only if you've set that variable.

## What the image does

- It's built `FROM scratch`, with no shell or package manager. It holds only the static `caddy` binary, `/etc/mime.types`,
  the public CA certificates in `/etc/ssl/certs/ca-certificates.crt`, the time zones in `/usr/share/zoneinfo`, and the empty
  folders `/config` and `/data`.
- It runs as the unprivileged user `65534:65534`, and works with a read-only root filesystem, no capabilities, and
  `no-new-privileges`.
- Caddy's builder image, which has Go and xcaddy, the Dockerfile frontend, and the BuildKit image are pinned by digest, and
  GitHub Actions by commit SHA. Caddy and the plugins are pinned by version, and Go's public checksum database ensures that a
  version doesn't change. The MIME types and the time zones come from Alpine's current `mailcap` and `tzdata` packages, and
  the CA certificates from the `ca-certificates-bundle` package in the builder image.
- All other Go modules have the versions that Caddy and the plugins ask for. So a known vulnerability in one stays until they
  update it, even if there's a fix.

Report vulnerabilities as described in the [security policy](../SECURITY.md).
