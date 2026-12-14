#!/usr/bin/env bash
# Smoke tests for the Caddy image.
# Usage: tests/smoke.sh IMAGE      e.g. tests/smoke.sh ghcr.io/owner/caddy:latest
# Set EXPECTED_VERSION to also check the Caddy version, e.g. EXPECTED_VERSION=2.11.9.
# The standalone test mounts the host's Docker socket (DOCKER_SOCK, default /var/run/docker.sock).
set -euo pipefail
umask 022

IMAGE="${1:?usage: tests/smoke.sh IMAGE}"
DOCKER_SOCK="${DOCKER_SOCK:-/var/run/docker.sock}"
LIVE="caddy-smoke-$$"
STANDALONE="caddy-smoke-standalone-$$"
CONTAINER="$LIVE"     # container the healthcheck helpers run in
WORKDIR="$(mktemp -d)"
chmod 755 "$WORKDIR"  # the container runs as a non-root user and must read mounted files
trap 'docker rm -f "$LIVE" "$STANDALONE" >/dev/null 2>&1 || true; rm -rf "$WORKDIR"' EXIT

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

section() { printf '\n== %s\n' "$*"; }
pass()    { echo "   ok    $*"; }
fail()    { echo "   FAIL  $*" >&2; exit 1; }

# Run a one-off caddy command in a throwaway container.
caddy() { docker run --rm "$IMAGE" "$@"; }

# Run /bin/healthcheck inside $CONTAINER; arguments are extra `docker exec` flags.
healthcheck() { docker exec "$@" "$CONTAINER" /bin/healthcheck 2>&1; }

expect_healthy() {
  local description=$1; shift
  local output
  if output=$(healthcheck "$@"); then pass "healthy    $description"; else fail "$description: $output"; fi
}

expect_unhealthy() {
  local description=$1; shift
  if healthcheck "$@" >/dev/null; then fail "$description: healthcheck passed but should fail"; fi
  pass "unhealthy  $description"
}

wait_until_healthy() {
  for _ in {1..20}; do
    healthcheck >/dev/null && { pass "healthy    $1"; return; }
    sleep 0.5
  done
  docker logs "$CONTAINER" >&2
  fail "$1: container did not become healthy"
}

# ---------------------------------------------------------------------------
section "Caddy binary"
# ---------------------------------------------------------------------------

version="$(caddy version | awk '{sub(/^v/, "", $1); print $1}')"
[ -n "$version" ] || fail "caddy version printed nothing"
[ -z "${EXPECTED_VERSION:-}" ] || [ "$version" = "$EXPECTED_VERSION" ] \
  || fail "caddy version: $version, expected $EXPECTED_VERSION"
pass "caddy version: $version"

modules="$(caddy list-modules | awk '{print $1}')"
for module in dns.providers.cloudflare http.ip_sources.cloudflare docker_proxy; do
  grep -qxF "$module" <<< "$modules" || fail "module missing: $module"
  pass "module present: $module"
done

# ---------------------------------------------------------------------------
section "Config validation (Cloudflare DNS provider and IP ranges)"
# ---------------------------------------------------------------------------

cat > "$WORKDIR/validate.Caddyfile" <<'EOF'
{
  auto_https off
  admin off
  servers {
    trusted_proxies cloudflare
    client_ip_headers CF-Connecting-IP
  }
}
*.example.com {
  tls {
    dns cloudflare dummy_token_for_caddy_smoke_test_0000000
    resolvers 1.1.1.1
  }
  abort
}
EOF

output="$(docker run --rm -v "$WORKDIR/validate.Caddyfile:/Caddyfile:ro" "$IMAGE" \
  validate --adapter caddyfile --config /Caddyfile 2>&1)" \
  || fail "Caddyfile with Cloudflare DNS and IP ranges did not validate: $output"
pass "Caddyfile with Cloudflare DNS and IP ranges validates"

# ---------------------------------------------------------------------------
section "Healthcheck in a hardened container (fake Docker APIs)"
# ---------------------------------------------------------------------------

# Fake Docker APIs: /_ping answers 200 on port 2020 and the unix socket, 503 on port 2021,
# and on port 2022 redirects to the healthy one on 2020 (redirects must not be followed).
cat > "$WORKDIR/live.Caddyfile" <<'EOF'
{
  auto_https off
}
http://127.0.0.1:2020 {
  bind 127.0.0.1
  respond /_ping 200
}
http://127.0.0.1:2021 {
  bind 127.0.0.1
  respond /_ping 503
}
http://127.0.0.1:2022 {
  bind 127.0.0.1
  redir /_ping http://127.0.0.1:2020/_ping
}
http:// {
  bind unix//data/api.sock
  respond /_ping 200
}
EOF
: > "$WORKDIR/empty.Caddyfile"
# TLS app only; mentions "http" in an ACME challenge setting, which must not count as an HTTP app
echo '{"apps":{"tls":{"automation":{"policies":[{"issuers":[{"module":"acme","challenges":{"http":{"disabled":true}}}]}]}}}}' > "$WORKDIR/nohttp.json"

# Runs plain `caddy run` with CADDY_DOCKER_MODE=server, so the image's healthcheck has no
# Docker to check; each test overrides the mode and other settings with `docker exec -e`.
# Mounted autosave files (each directory is used as XDG_CONFIG_HOME):
#   /tmp/cfg    -> non-empty Caddyfile.autosave      (controller)
#   /tmp/empty  -> empty Caddyfile.autosave          (controller)
#   /tmp/nohttp -> autosave.json without an HTTP app (server)
docker run -d --name "$CONTAINER" \
  --read-only \
  --cap-drop=ALL \
  --security-opt=no-new-privileges:true \
  --user 99:100 \
  --tmpfs /config:rw,uid=99,gid=100 \
  --tmpfs /data:rw,uid=99,gid=100 \
  -e CADDY_DOCKER_MODE=server \
  -v "$WORKDIR/live.Caddyfile:/Caddyfile:ro" \
  -v "$WORKDIR/live.Caddyfile:/tmp/cfg/caddy/Caddyfile.autosave:ro" \
  -v "$WORKDIR/empty.Caddyfile:/tmp/empty/caddy/Caddyfile.autosave:ro" \
  -v "$WORKDIR/nohttp.json:/tmp/nohttp/caddy/autosave.json:ro" \
  "$IMAGE" run --adapter caddyfile --config /Caddyfile >/dev/null

wait_until_healthy "server: admin API and autosave.json are up"

server=(-e CADDY_DOCKER_MODE=server)
on_loopback=(-e CADDY_CONTROLLER_NETWORK=127.0.0.0/8)
no_interface=(-e CADDY_CONTROLLER_NETWORK=198.51.100.0/24)
expect_healthy   "server: admin API found via CADDY_CONTROLLER_NETWORK"   "${server[@]}" "${on_loopback[@]}"
expect_unhealthy "server: autosave.json missing"                          "${server[@]}" "${on_loopback[@]}" -e XDG_CONFIG_HOME=/nonexistent
expect_unhealthy "server: autosave.json has no HTTP app"                  "${server[@]}" "${on_loopback[@]}" -e XDG_CONFIG_HOME=/tmp/nohttp
expect_unhealthy "server: no interface in CADDY_CONTROLLER_NETWORK"       "${server[@]}" "${no_interface[@]}"
expect_unhealthy "server: invalid CADDY_CONTROLLER_NETWORK"               "${server[@]}" -e CADDY_CONTROLLER_NETWORK=127.0.0.0/8,10.0.0.0/8
expect_healthy   "server: CADDY_ADMIN overrides CADDY_CONTROLLER_NETWORK" "${server[@]}" "${no_interface[@]}" -e CADDY_ADMIN=:2019
expect_healthy   "server: CADDY_ADMIN with a TCP/ prefix"                 "${server[@]}" -e CADDY_ADMIN=TCP/127.0.0.1:2019
expect_healthy   "server: CADDY_ADMIN on a unix socket with file mode"    "${server[@]}" -e 'CADDY_ADMIN=unix//data/api.sock|0222'
expect_unhealthy "server: nothing listening at CADDY_ADMIN"               "${server[@]}" -e CADDY_ADMIN=127.0.0.1:2999
expect_healthy   "server: CADDY_ADMIN=Off skips the admin API"            "${server[@]}" "${no_interface[@]}" -e CADDY_ADMIN=Off
expect_unhealthy "server: CADDY_ADMIN=off still checks autosave.json"     "${server[@]}" -e CADDY_ADMIN=off -e XDG_CONFIG_HOME=/tmp/nohttp

if grep -q '"logger":"admin.api"' <<< "$(docker logs "$CONTAINER" 2>&1)"; then
  fail "server: healthcheck caused admin API log entries"
fi
pass "server: healthcheck leaves no admin API log entries"

controller=(-e CADDY_DOCKER_MODE=controller)
docker_ok=(-e DOCKER_HOST=tcp://127.0.0.1:2020)
docker_down=(-e DOCKER_HOST=tcp://127.0.0.1:2021)
expect_healthy   "controller: Docker API ok, Caddyfile.autosave present"  "${controller[@]}" "${docker_ok[@]}"   -e XDG_CONFIG_HOME=/tmp/cfg
expect_unhealthy "controller: Caddyfile.autosave missing"                 "${controller[@]}" "${docker_ok[@]}"   -e XDG_CONFIG_HOME=/nonexistent
expect_unhealthy "controller: Caddyfile.autosave empty"                   "${controller[@]}" "${docker_ok[@]}"   -e XDG_CONFIG_HOME=/tmp/empty
expect_unhealthy "controller: Docker API returns 503"                     "${controller[@]}" "${docker_down[@]}" -e XDG_CONFIG_HOME=/tmp/cfg
expect_unhealthy "controller: Docker API redirects elsewhere"             "${controller[@]}" -e DOCKER_HOST=tcp://127.0.0.1:2022 -e XDG_CONFIG_HOME=/tmp/cfg
expect_healthy   "controller: Docker API over unix socket"                "${controller[@]}" -e DOCKER_HOST=unix:///data/api.sock -e XDG_CONFIG_HOME=/tmp/cfg
expect_healthy   "controller: Docker API over http://, trailing slash"    "${controller[@]}" -e DOCKER_HOST=http://127.0.0.1:2020/ -e XDG_CONFIG_HOME=/tmp/cfg
expect_unhealthy "controller: unsupported DOCKER_HOST scheme"             "${controller[@]}" -e DOCKER_HOST=ssh://example.com -e XDG_CONFIG_HOME=/tmp/cfg

standalone=(-e CADDY_DOCKER_MODE=standalone)
expect_healthy   "standalone: Docker API ok, HTTP app loaded"             "${standalone[@]}" "${docker_ok[@]}"
expect_unhealthy "standalone: Docker API returns 503"                     "${standalone[@]}" "${docker_down[@]}"
expect_unhealthy "standalone: autosave.json missing"                      "${standalone[@]}" "${docker_ok[@]}" -e XDG_CONFIG_HOME=/nonexistent
expect_unhealthy "unknown mode is standalone: Docker API checked"         -e CADDY_DOCKER_MODE=Server "${docker_down[@]}"

# ---------------------------------------------------------------------------
section "Files bundled into the scratch image"
# ---------------------------------------------------------------------------

files="$(docker export "$CONTAINER" | tar -tf - | sed 's|^\./||')"
for file in etc/ssl/certs/ca-certificates.crt etc/mime.types usr/share/zoneinfo/UTC; do
  grep -qxF "$file" <<< "$files" || fail "file missing: /$file"
  pass "file present: /$file"
done

# ---------------------------------------------------------------------------
section "Standalone caddy-docker-proxy against the real Docker API"
# ---------------------------------------------------------------------------

# Default command (docker-proxy) without CADDY_DOCKER_MODE, i.e. standalone mode.
# The container serves one site defined by its own labels.
docker run -d --name "$STANDALONE" \
  --read-only \
  --cap-drop=ALL \
  --security-opt=no-new-privileges:true \
  --user 99:100 \
  --group-add "$(stat -c %g "$DOCKER_SOCK")" \
  --tmpfs /config:rw,uid=99,gid=100 \
  --tmpfs /data:rw,uid=99,gid=100 \
  -v "$DOCKER_SOCK:/var/run/docker.sock:ro" \
  --label caddy=http://:8080 \
  --label caddy.respond=ok \
  "$IMAGE" >/dev/null
CONTAINER="$STANDALONE"

wait_until_healthy "standalone (default): Docker API ok, site from labels loaded"
expect_unhealthy "standalone (default): Docker API unreachable"           -e DOCKER_HOST=unix:///nonexistent.sock
expect_healthy   "standalone (default): CADDY_CONTROLLER_NETWORK ignored" "${no_interface[@]}"
expect_healthy   "server: Docker API not checked"                         -e CADDY_DOCKER_MODE=server -e DOCKER_HOST=unix:///nonexistent.sock

printf '\nAll smoke tests passed for %s.\n' "$IMAGE"
