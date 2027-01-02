# Maintenance

## Updates and image tags

The image is published for `linux/amd64` and `linux/arm64` with the following tags:

- `ghcr.io/guzlewski/caddy:latest`: the latest build. The [setup](setup.md#set-up) uses this one.
- `ghcr.io/guzlewski/caddy:CADDY_VERSION`: the latest build with this version of Caddy, for example `2.11.9`.
- `ghcr.io/guzlewski/caddy:sha-COMMIT`: the latest build from a specific commit of this repository, for example
  `sha-1a2b3c4`. Not every commit has one.

`latest` and `2.11.9` change without a new version of Caddy, for example when a plugin is updated or the image itself
changes. Updates are built, tested, and published without a manual approval. To stay on one version of this
repository, use its `sha-` tag. Only a digest, as in `ghcr.io/guzlewski/caddy@sha256:DIGEST`, never changes.

To update the setup with three containers, run the following command:

```sh
docker compose pull &&
  docker compose up -d --wait controller &&
  docker compose up -d --wait server &&
  docker compose restart controller &&
  docker compose up -d --wait
```

All sites are down for a few seconds, or for about 10 more if a download is running. If the first `up` fails, they stay up
with the old server. Fix that before you update or restart an app, because Caddy doesn't notice its new address. The last
`up` updates your apps. It also fails if one of them isn't healthy or ends by itself, but by then, Caddy is already updated.
In the [standalone](standalone.md) setup, `docker compose pull && docker compose up -d --wait` is enough.

The tag doesn't say if a build needs a change to your setup. The
[pull requests](https://github.com/guzlewski/caddy/pulls?q=is%3Apr+is%3Amerged) list what changed.

New builds aren't announced, not even those with a security fix. So update regularly, for example once a month, or use a tool
that tells you about new images, such as [Diun](https://crazymax.dev/diun/).

### Go back to an earlier build

Before you update, note the builds that you run. In the standalone setup, leave out the socket proxy:

```sh
docker image inspect --format '{{index .RepoDigests 0}}' \
  ghcr.io/guzlewski/caddy:latest ghcr.io/wollomatic/socket-proxy:1
```

To go back, use the name that it printed, with its `@sha256:` part, as the `image`, and run `docker compose up -d --wait`.
The controller and the server need the same one. That build gets no fixes, so return to the tag once a fixed one is out.

## If all sites are down after the server restarted

In the setup with three containers, all sites can stay down if only the `server` restarts or is recreated. That happens
after a crash, after a change to its part of the `compose.yaml`, or with a tool that updates one container at a time. The
server still counts as healthy. To bring the sites back, restart the controller:

```sh
docker compose restart controller
```

This is a [bug in caddy-docker-proxy](https://github.com/lucaslorentz/caddy-docker-proxy/issues/870): the controller thinks
that the server still has its configuration, and doesn't send it again.

## Change the Cloudflare token

In the folder of your `compose.yaml`, run the following command. Paste the new token when `read` waits for it, and press
Enter:

```sh
(read -rs token && [ "${#token}" -ge 35 ] && printf %s "$token" | sudo tee secrets/cloudflare_api_token > /dev/null) ||
  echo "The token wasn't changed."
```

If it says that the token wasn't changed, and gives no other reason, the new one was empty or cut off. Run it again.

Caddy reads the token only when it loads a configuration. So recreate the containers, which takes all sites down until
they have started:

```sh
docker compose up -d --force-recreate --wait
```

The containers count as healthy even if Caddy refuses the token. So open one of your sites afterwards. If it's down, look
at `docker compose logs controller`, or in the standalone setup, `docker compose logs caddy`. If that says that the API
token appears invalid, repeat both steps. The whole token is in that line, so remove it before you show the log to anyone.

A site that works doesn't prove that the token is the right one, because Caddy uses it only to get or renew a certificate.

## If WebSocket connections break when another app restarts

Caddy closes them whenever its configuration changes, and that happens each time an app starts or stops. To keep them
open for longer, add this label to the app that uses them:

```yaml
      caddy.reverse_proxy.stream_close_delay: 1h
```

During that time, Caddy also keeps the old configuration in memory.

## Look at the generated Caddyfile

```sh
docker compose exec controller caddy fmt /config/caddy/Caddyfile.autosave
```

Look for your site in there. In the [standalone](standalone.md) setup, the controller and the server are both the
service `caddy`.

- **If it's missing,** check its labels, and look for `Removing invalid block` in `docker compose logs controller`.
- **If it has no address after `reverse_proxy`,** connect the app to `proxy_network`.
- **If it's complete but doesn't work,** look at `docker compose logs server`. If that says `loading new config`, the
  server refused the whole configuration, maybe because of another site. Until you fix what it names, no change to any
  site arrives.

## Check where an image comes from

Every image carries build provenance that records the commit and the workflow that it was built from. The provenance isn't
signed, so it shows how an image was built, but doesn't prove it. To read it, run the following command:

```sh
docker buildx imagetools inspect ghcr.io/guzlewski/caddy:latest --format '{{json .Provenance}}'
```

To list the versions of Caddy's modules in the image, run
`docker run --rm ghcr.io/guzlewski/caddy:latest list-modules --versions`. With `build-info` instead, it lists every Go
module.
