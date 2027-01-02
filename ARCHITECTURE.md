# caddy: architecture

For anyone who changes or reviews the image. The [README](README.md) and `docs/` describe how to use it. This file holds
only what neither they nor the code says: why it's built this way, what it relies on, what must always hold, and which
trade-offs are deliberate.

## Scope

- The image is Caddy with three plugins. Its only own code is the health check and the protection of the admin API. Whatever
  else Caddy or a plugin should do differently belongs in that project.
- It's made for one Docker host with tens of sites. Docker Swarm isn't tested.
- Labels are trusted. A prefix can keep out those of images, but not whoever can start containers. The docs say what
  that means.

## Map

```text
plugin.go                  our own code in Caddy, for xcaddy
internal/adminapi          closes the server's admin API to everyone outside the controller network
internal/healthcheck       the `caddy healthcheck` command
Dockerfile                 compiles Caddy and puts the image together
tests/smoke.sh             tests the built image, and the setups and some commands in docs/
tests/*.override.yaml      fit the setups to a test host
```

## How xcaddy is used

xcaddy generates `main.go` and sets the build flags, so a change to Caddy's own doesn't have to be copied. Only
`.golangci.yml` repeats its build tags. The owner chose this on 2026-12-30, instead of an own `main.go`.

The `Dockerfile` has the versions of Caddy and the plugins that go into the image. Caddy's is the tag of its builder image,
which also brings Go and xcaddy. xcaddy takes our own code from a folder, which then has to be a module, so there's a
`go.mod`. The unit tests and lint use the versions in there. The owner chose this on 2026-12-31.

- For the image, the versions in `go.mod` are only minimums, because Go takes the highest that any module asks for.
- Renovate updates Caddy there too, so that the unit tests use the same one as the image. Unlike the image's, that update
  waits for 3 days, so until then, they can use an older one. Renovate leaves the other modules alone, because a newer one
  would also get into the image, without Caddy or a plugin asking for it.
- A new builder image can come out later than its version of Caddy. Until then, an update of only `go.mod` fails in CI,
  because Go refuses to build with an older Caddy than a module asks for.

Without `plugin.go`, Caddy still builds, but the server's admin API is open to apps. The smoke tests notice that.

## What the code relies on

This was checked in the source of Caddy v2.11.9, caddy-docker-proxy v2.13.1, caddy-dns/cloudflare v0.2.4, xcaddy v0.4.7,
and Go 1.27.5. The smoke tests notice most changes.

### caddy-docker-proxy

In `cmd.go`, `loader.go`, and `generator/generator.go`:

- `CADDY_DOCKER_MODE` is case-sensitive, comes before `--mode`, and means `standalone` with any unknown value. A `standalone`
  also sends the configuration to servers with the `caddy_controlled_server` label, so a mistyped `controller` would open the
  server's admin API to apps. So in this image, `docker-proxy` refuses unknown values.
- A controller whose `CADDY_DOCKER_MODE` is missing counts as `standalone` too. So with `CADDY_CONTROLLER_NETWORK`, which a
  standalone container has no use for, the image also refuses `standalone`. If both variables are missing, it can't tell the
  controller from a real standalone. A standalone container with that variable would also open its own admin API in that
  network, until its first configuration.
- A `controller` turns its admin API off. A `server` opens it on port 2019 of its first IP address in
  `CADDY_CONTROLLER_NETWORK`, or of `localhost` without one. In `standalone` mode, the first generated configuration moves it
  to `localhost`, whatever the network. `CADDY_ADMIN` comes before all of this, and `off` also counts in upper case.
- If a server has more than one IP address in `CADDY_CONTROLLER_NETWORK`, the value also covers another of its networks, and
  the apps in there would count as the controller. So in this image, it exits instead and names the addresses. Docker doesn't
  let networks overlap, so the value of `caddy_network` alone always has exactly one.
- A controller that can't read `CADDY_CONTROLLER_NETWORK` only logs an error, and goes on as if it weren't set. An IPv6 one
  can't work, because caddy-docker-proxy looks only at the containers' IPv4 addresses. So in this image, the controller and
  the server refuse both. The controller doesn't need an address in the network to start.
- Without an IP address in `CADDY_CONTROLLER_NETWORK`, or without the variable, a server listens on `localhost`, where no
  controller reaches it. So in this image, it exits instead and says why. With only `CADDY_ADMIN`, it starts, but
  can't open the protected listener. So the controller then needs `CADDY_ADMIN` too. With `CADDY_ADMIN=off`, it would be
  healthy, but never get a configuration, so it exits too.
- The flags `--mode` and `--controller-network` do the same as the variables. The image refuses them, because the health
  check and the protection of the admin API go by the variables.
- Each configuration that the controller sends also says where the server's admin API moves: to the controller's
  `CADDY_ADMIN`, or else to `tcp/` with the server's IP address. So the server can't choose its listener alone. With
  `CADDY_ADMIN=off` on the controller, it's `tcp/` too, which would open the server's admin API to apps. So in this image,
  the controller exits instead.
- A configuration with an `admin` block but no address, such as from the global option `persist_config off`, names none. The
  server's Caddy then uses its own default, which it reads from `CADDY_ADMIN` before our code runs. An empty value there means
  a random port on every interface, also with a Caddyfile. So `Protect` sets that default too. It resolves the server's IP
  address in it, because Caddy doesn't fill in placeholders there.
- If labels have an `admin` option without an address, the controller puts its own default into the configuration. So it has
  the protected listener there too.
- A controller without `CADDY_CONTROLLER_NETWORK` sends the configuration to every IP address of the server. So in this
  image, it asks for the protected listener too, or it would open the admin API of a server that has the variable.
- It pings Docker at the start, and exits if that fails.
- With `CADDY_INGRESS_NETWORKS`, it needs only `_ping`, `info`, `events`, `containers/json`, and `networks`. Without, it also
  inspects its own container, whose ID it gets from `/proc` or the hostname, and that container's networks. With the Docker
  socket, that works, so the standalone setup leaves the variable out. Swarm needs more.
- If it misses Docker's events, it still looks for changes every 30 seconds. If the server's admin API isn't open yet, the
  controller also waits for the next event or for these 30 seconds. So the smoke tests give the first site 45 seconds, and
  accept that one error.
- After v2.13.1, the controller first asks a server with `GET /id/...` whether it still has the configuration. This was
  checked in commit `4acac31`. If the server's admin API isn't open yet, the error then names this check. The smoke
  tests accept both errors, and don't take these requests for health checks. Ours ask for `/metrics`. If the server doesn't
  have the configuration, it logs its answer 404 as an error, which the smoke tests accept too.
- A controller remembers which configuration it sent to which IP address, until it restarts. So a server that comes back with
  the same address gets none until a label changes. That's
  [issue 870](https://github.com/lucaslorentz/caddy-docker-proxy/issues/870). For now, the image doesn't work around it. Once
  it's fixed, remove this, the
  [section in Maintenance](docs/maintenance.md#if-all-sites-are-down-after-the-server-restarted), and the lines with
  `server` and `restart` in the update command there.
- A server starts without sites, and doesn't load its saved configuration. It needs the controller, which needs the socket
  proxy. And `docker compose up` replaces all changed containers before it starts the first one. So the update command first
  updates only the controller and the socket proxy. If one of them is broken, the old server keeps the sites up.
- `docker compose up --wait` fails if any service that it starts isn't healthy, or ends by itself. So the update command
  updates the server alone, and restarts the controller before it gets to the apps. Otherwise, one broken app would keep
  all sites down.

### Caddy

- `caddycmd.AdminAPIRequest` understands every form of an admin address except for placeholders, but has no time limit.
  The `HEALTHCHECK` ends it after 5 seconds.
- `caddy.RegisterNetwork` adds a type of listener, which an address then names instead of `tcp`. It's marked as
  experimental. `tcp` itself can't be replaced.
- Placeholders in the admin API's address, such as `{env.NAME}`, are filled in where the configuration runs, not where it's
  made. So the controller can send an address with the server's own IP.
- Admin requests are logged at info level, except for `/metrics`, at debug level.
- A command's error goes through Caddy's logger, and its exit code is 1.
- A Caddy that stops takes no new connections, but waits for running requests without a limit. Until Docker ends it, after 10
  seconds by default, no site answers. That's safe for the certificates, because certmagic replaces each file in one step.
- `reverse_proxy` replaces a visitor's `X-Forwarded-For`, `-Host`, and `-Proto`. From a trusted proxy, it adds to the first,
  and keeps the other two. It passes on all other headers that name a client, such as `X-Real-IP`. So the labels for apps in
  `docs/cloudflare.md` replace or remove them. They leave out `X-Forwarded-Proto`, because if a proxy takes HTTPS and asks
  Caddy over HTTP, only the proxy knows the right value.
- A site that a wildcard certificate covers doesn't get one of its own, not even with `tls internal`. So the app in the smoke
  tests has another domain.
- `caddy version` reads the version from the binary's list of modules, so Caddy must stay a normal dependency.

### caddy-dns/cloudflare

In `cloudflare.go`:

- The plugin refuses a token with fewer than 35 characters, and some longer ones. The server then refuses the whole
  configuration, and a new server has no earlier one to go on with. So the command for a new token in
  [Maintenance](docs/maintenance.md#change-the-cloudflare-token) doesn't store one that's shorter. It doesn't copy the rest
  of the plugin's rules, so the page also says to open a site afterwards.

### xcaddy

In `environment.go`, `builder.go`, and `cmd/main.go`:

- Nothing can be added to its `main` function. So `adminapi.Protect` runs in an `init` function, which is early enough,
  because caddy-docker-proxy reads the variables only when its command runs.
- `XCADDY_GO_BUILD_FLAGS` replaces all of its flags: the tags, `-trimpath`, and `-ldflags`.
- The builder image sets `XCADDY_SETCAP=1`, so xcaddy gives the binary the capability to open low ports. It then wouldn't
  start in a container without capabilities, so the `Dockerfile` sets 0.
- In `caddy build-info`, the version of this repository's own module says nothing: it's a placeholder of zeros, or that of an
  older commit. The line after it, `=> /build`, is what was built.

### Go

- `http.Server` tries again if `Accept` returns a temporary error, such as too many open files, but only if it isn't wrapped.
  Otherwise, the server's admin API would stop for good. So our listener returns these errors as they are.
- Go reads the CA certificates from the file in `SSL_CERT_FILE`, and also from all files in `/etc/ssl/certs`. The image's
  file is in there, so the variable adds to it. Only `SSL_CERT_DIR` makes Go read another folder instead.
- Caddy also has CA certificates compiled in. Go uses them only if it finds no others.
- Go knows only a few MIME types by itself, and reads the others from `/etc/mime.types`. Without them, a `.woff2` file has
  no `Content-Type`.
- Go reads the time zone in `TZ` from `/usr/share/zoneinfo`. xcaddy's `main.go` also compiles the time zones in, but that's
  not enough: by the time they're initialized, something has already asked for the local time, and without the files, Go
  keeps UTC from then on. This was tried. Caddy's log is in UTC by default anyway. `TZ` matters for the log option
  `time_local`, and for placeholders such as `{time.now}`.

### Docker and Linux

- A network with `internal: true` still gives the host an address, so the host and containers with `network_mode: host` reach
  every container in it. The gateway mode `isolated` prevents that, and needs Docker 28.
- Docker publishes ports over IPv6 too. If the container's network has only IPv4, the userland proxy passes these connections
  on, and they come from the network's gateway. With `enable_ipv6: true`, the container gets the visitor's address. If IPv6 is
  turned off in the kernel with `ipv6.disable=1`, Docker can't create such a network. With the sysctl `disable_ipv6`, it can.
  All of this was tried on Docker 29.10.
- Linux accepts a packet for any of its addresses on every interface. So a container in `proxy_network` can send one for the
  server's address in `caddy_network` to the server directly, and gets an answer. It needs `NET_RAW` to build the packet, or
  `NET_ADMIN` to set a route. This was tried on Docker 29.10, also with `isolated`.
- The answer goes to the packet's source address. If that's a faked one in `caddy_network`, the sender doesn't get it. But
  under a flood, Linux uses SYN cookies, and then enough blind guesses could open a connection. With `rp_filter=1`, Linux
  drops these packets, which was tried. The higher value of `all` and the interface counts, and 2 is weaker than 1. So the
  [optional setting](docs/security.md#optional-drop-packets-with-a-faked-address) also has `default`, which Docker's
  interfaces start with.

## What must always hold

Each of these has a test.

1. The `compose.yaml` files in the docs work as they're written: unprivileged, with a read-only root filesystem, without
   capabilities, and with only the Docker API calls that the socket proxy allows.
2. The health check asks for exactly what the container's mode uses: Docker, the admin API, or both.
3. Another service on the admin API's port doesn't pass for Caddy.
4. A failed check exits with code 1 and says why. A successful one logs nothing in the server.
5. Neither the host nor an app can reach the server's admin API.
6. With the labels from the docs, an app gets the client's IP address and the site's name from Caddy, not from the visitor.
7. The image holds only the files that the docs list under [Security](docs/security.md#what-the-image-does).
8. The public CA certificates, the MIME types, and the time zones are there.
9. If the new socket proxy can't start, the documented update command leaves the sites up. If an app isn't healthy, the
   sites still come back.
10. Caddy gets certificates, also from a certificate authority whose own CA is only in `SSL_CERT_FILE`.

The tests don't cover everything that the docs describe. Among others, these are missing: certificates through
Cloudflare, a socket proxy on TCP, Cloudflare in front of the standalone setup, IPv6, the Caddyfile example, everything
that the docs call optional, and the steps in Maintenance other than the update of the three containers, storing
a new token, and the generated Caddyfile. So if you change one of these, try it by hand.

## Deliberate trade-offs

These are decisions. Reopen one only if a new fact breaks its premise.

- **The tags follow Caddy's versions,** and move with every rebuild. So a breaking change to the image doesn't show in them.
  The `sha-` tags name the commit. The owner chose this on 2026-12-30.
- **Indirect modules have the versions that Caddy and the plugins ask for,** which is what those are tested with. Renovate
  doesn't update them, so a vulnerability can stay although it has a fix. To fix one earlier, add
  `--replace MODULE=MODULE@VERSION` to the `xcaddy` command in the `Dockerfile`, which was tried. Remove it again once Caddy
  or a plugin asks for that version, because it also keeps out newer ones. In `go.mod`, it wouldn't last, because
  `go mod tidy` removes modules that our own code doesn't use. The owner chose this on 2026-12-30.
- **Nothing scans the image or its indirect modules for vulnerabilities.** Renovate checks only the modules that this
  repository names. It already updates Caddy and the plugins, and their newest versions are the best that the image can
  have without choosing indirect modules itself. The owner chose this on 2026-12-30.
- **Updates are released without approval.** Once CI passes, Renovate merges updates other than major ones 3 days after their
  release, and security fixes in the plugins at once. Updates of the builder image don't wait either, because they bring the
  security fixes in Caddy and Go, and Renovate doesn't recognize those. The owner chose this on 2027-01-01.
- **Updates of GitHub Actions are merged like all others,** also if a tag was moved to another commit. Without a new GitHub
  release, Renovate counts the 3 days from the date of the commit or tag, which whoever pushes it can choose. So the wait
  doesn't protect against an action that was taken over. The owner trusts these actions, and chose this on 2027-01-01.
- **The build starts from Caddy's builder image,** not from Go's. Its versions of Go, xcaddy, and Caddy belong together, so
  there's only one to update. In return, a security fix in Go gets into the image only once the builder image has it. The
  owner chose this on 2026-12-31.
- **The health check doesn't look at sites, or at what the controller sends.** One broken label would make Caddy unhealthy
  for every site, and a container that waits for it wouldn't start.
- **The admin API goes by the source address, not a password.** caddy-docker-proxy can't send one. The alternative was to
  tell operators to take `NET_RAW` from every app, which is easy to forget. The owner chose this on 2026-12-30.
- **The setup doesn't set `rp_filter`,** so a flood of packets with a faked address could, in theory, get a request to the
  server's admin API. That takes an app with `NET_RAW` and a lot of luck. The docs have it as an option, which the smoke
  tests don't check. The owner chose this on 2027-01-01.
- **The setups don't turn on IPv6 in `proxy_network`,** because they then wouldn't start on a host whose kernel has it turned
  off. In return, IPv6 visitors seem to come from a private address until the operator follows
  [Visitors over IPv6](docs/setup.md#visitors-over-ipv6).
- **Each container of the setup has its own user and group,** so that one that's taken over can't use another's files, even if
  it gets out of its container. Only the controller is also in the socket proxy's group, because it has to open its socket.
  One user for all, as is usual on Unraid, is only an option in the docs. The owner chose this on 2027-01-02.
- **The setups keep Docker's 10 seconds for stopping Caddy,** so a running download can make an update's outage that much
  longer. A shorter `stop_grace_period` would avoid it, but isn't worth another line in the setups. The owner chose this on
  2027-01-02.
- **A controller of this image needs a server of this image.** Another one can't open the listener that the configuration
  asks for, and refuses it. In an update of both, the server goes on with its last configuration until it's updated too.
- **The binary is `/bin/caddy`,** not `/caddy`, so that `docker exec CONTAINER caddy` works.
- **The MIME types and the time zones come from Alpine's current `mailcap` and `tzdata`,** without a pinned version, because
  Alpine removes old packages, and the build would then fail.
- **The public CA certificates come from Alpine's package in the builder image,** not from Caddy's compiled-in ones. So a new
  builder image can update them without a new version of Caddy. In return, a plain file can't limit a CA: the compiled-in
  ones refuse Izenpe's certificates from after 2026-04-15, and the file doesn't. The owner chose this on 2026-12-31.
- **`SSL_CERT_FILE` adds to the public CAs,** and doesn't replace them. So an operator's file needs only their own CA, but
  by itself, it can't limit what Caddy trusts. In `/etc/ssl/cert.pem`, the image's file would be replaced. The owner chose
  this on 2026-12-31.
- **The image has no license texts,** although the licenses of many modules ask for them to come with the binary. The owner
  chose this on 2026-12-30.
- **CI builds the image without a cache.** A release never contains something old from a cache, and a build takes only a few
  minutes.

## Testing, build, and release

- Unit tests use no framework. The health check talks to `httptest` servers.
- The smoke tests take the `compose.yaml`, the commands that create its folders, the labels for Cloudflare, and the
  commands for an update and a new token from the pages in `docs/`, so what's documented is what's tested. The script
  gives the ports, the subnet, and the name of the proxy network other values everywhere at once, so two that don't fit
  together in the docs still fail. The override files change what else a test host needs. The tests need Docker 28, Docker
  Compose 2.24.4 or later, and OpenSSL.
- The smoke tests look for errors in the server's log too, but not for those from `tls`, `tls.obtain`, `pki.ca.local`, and
  `http.log.error`. The test itself causes them: it has no certificate authority for the wildcard certificate, Caddy can't
  install the root certificate of `tls internal` on a read-only file system, and an app may not listen yet when its site
  starts.
- A search that finds nothing proves nothing if Caddy's log looks different after an update. So the smoke tests also check
  that the searches for errors and health checks find what has to be there: a refused configuration, and the controller's
  requests.
- In CI, the smoke tests need a runner with Docker 29, such as `ubuntu-26.04`. Docker 28 on `ubuntu-24.04` can't load
  the archive from the build job.
- No real certificate authority is asked for a certificate. In the standalone setup, the app gets one from
  [Pebble](https://github.com/letsencrypt/pebble), a certificate authority for tests. Nothing tests certificates through
  Cloudflare, because that needs a real token.
  - Pebble is set on the site, not as a global option. If one global option is invalid, caddy-docker-proxy drops them all,
    and Caddy would then ask Let's Encrypt.
  - The app starts only once Caddy is healthy, so that Pebble is ready by then. If Caddy's first try fails, the next one comes
    after a minute.
  - Two variables turn off Pebble's random delays and refusals. The script makes the certificate for Pebble's own API, because
    the one in its image expires.
- CI runs the commands in the README's [Development](README.md#development) section. The run's summary shows the unit tests'
  coverage. It's only for information: no minimum is enforced.
- CI runs the unit tests and lint with the builder image's version of Go. Without Go, use the images `golang:<that version>`
  and `golangci/golangci-lint:<version from ci.yml>-alpine`. To read it, run `printenv GOLANG_VERSION` in the builder image.
- A new plugin goes into the `Dockerfile`, with a comment for Renovate, the README, and the list of plugins in
  `tests/smoke.sh`. Its license must allow distribution in the image.
- A new input of the image must be added to `.dockerignore`, which lists what the build may use, and to the paths that the
  release job compares.
- The image is built once, for both platforms. The smoke tests run it on each platform, and the release pushes the same
  archive, so what's released is what was tested. Both download it by its artifact ID, because any job of the run could
  replace it under its name.
- A push to `master` releases if an input of the image changed since the commit that the label of `latest` names. To release
  anyway, run the CI workflow by hand on `master`. Only the newest commit is released, so a rerun of an older run can't bring
  back code that was reverted.
- `latest` is pushed last. If a push fails before it, the next run releases what's missing. The exception is a revert right
  after that: nothing seems to be missing then, but Caddy's version tag may have the reverted code. So run CI by hand. If the
  registry doesn't show `latest` with its commit, a push fails and releases nothing. A run by hand still releases, and gives
  `latest` its commit back.
- If a run on `master` fails, the `report` job opens an issue for the owner. GitHub itself tells only whoever started the run,
  which is Renovate's bot after an automatic merge. The job goes by the release job's result, because `failure()` may miss a
  job that ran out of time. A run that was cancelled as a whole isn't reported. No other job may write issues.
- The release tries a push again if the registry is unavailable or the connection drops, but not after every error. The
  archive is kept for a week, so that only the failed jobs have to run again. After that, run CI by hand.
- The untagged versions in the registry belong to tagged images: they're the platforms and the provenance. Don't delete them.

## Conventions

- Priorities, in this order: correct, safe, tested, lean.
- Short, idiomatic Go. Defaults and the standard library come before custom code.
- Reasons go in this file, or in `docs/` if operators need them, not in comments. A clearer name beats both. Comments
  that tools read or the linter requires stay, such as Renovate's, shellcheck's, and `//nolint`.
- Errors get context where the callee doesn't already give it.
- Tests: arrange, act, assert. Each covers one behavior and is named after it. Fakes, not mocks.
- Each `//nolint` names the rule and the reason.
- A reported problem needs a concrete failing case.
