#!/usr/bin/env bash
# Usage: tests/smoke.sh IMAGE, for example tests/smoke.sh ghcr.io/owner/caddy:latest
# Set EXPECTED_VERSION to also check the Caddy version, for example EXPECTED_VERSION=2.11.9.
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

section() { printf '\n== %s\n' "$*"; }
pass()    { echo "   ok    $*"; }
fail()    { echo "   FAIL  $*" >&2; exit 1; }

caddy() { docker run --rm "$IMAGE" "$@"; }

# Arguments are extra `docker exec` flags, such as -e.
healthcheck() { docker exec "$@" "$CONTAINER" /bin/caddy healthcheck 2>&1; }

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

section "Caddy binary"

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

healthcheck_test="$(docker image inspect --format '{{json .Config.Healthcheck.Test}}' "$IMAGE")"
[ "$healthcheck_test" = '["CMD","/bin/caddy","healthcheck"]' ] \
  || fail "image HEALTHCHECK runs $healthcheck_test"
pass "image HEALTHCHECK runs caddy healthcheck"

section "Config validation (Cloudflare DNS provider and IP ranges)"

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

section "Healthcheck in a hardened container (fake Docker APIs)"

# Fake Docker APIs: /_ping answers 200 on port 2020 and the unix socket, 503 on port 2021.
# The unix socket also forwards /metrics to the admin API, which is on 127.0.0.1:2019.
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
http:// {
  bind unix//data/api.sock
  respond /_ping 200
  reverse_proxy /metrics 127.0.0.1:2019 {
    header_up Host 127.0.0.1:2019
  }
}
EOF
# Valid JSON whose handler module does not exist, so loading it fails.
echo '{"apps":{"http":{"servers":{"broken":{"listen":[":2030"],"routes":[{"handle":[{"handler":"nonexistent"}]}]}}}}}' > "$WORKDIR/broken.json"

# Runs plain `caddy run` with CADDY_DOCKER_MODE=server, so the image's healthcheck has no
# Docker to check; each test overrides the mode and other settings with `docker exec -e`.
docker run -d --name "$CONTAINER" \
  --read-only \
  --cap-drop=ALL \
  --security-opt=no-new-privileges:true \
  --user 99:100 \
  --tmpfs /config:rw,uid=99,gid=100 \
  --tmpfs /data:rw,uid=99,gid=100 \
  -e CADDY_DOCKER_MODE=server \
  -v "$WORKDIR/live.Caddyfile:/Caddyfile:ro" \
  -v "$WORKDIR/broken.json:/broken.json:ro" \
  "$IMAGE" run --adapter caddyfile --config /Caddyfile >/dev/null

wait_until_healthy "server: admin API answers"

server=(-e CADDY_DOCKER_MODE=server)
on_loopback=(-e CADDY_CONTROLLER_NETWORK=127.0.0.0/8)
no_interface=(-e CADDY_CONTROLLER_NETWORK=198.51.100.0/24)
expect_healthy   "server: admin API found via CADDY_CONTROLLER_NETWORK"   "${server[@]}" "${on_loopback[@]}"
expect_unhealthy "server: no interface in CADDY_CONTROLLER_NETWORK"       "${server[@]}" "${no_interface[@]}"
expect_unhealthy "server: invalid CADDY_CONTROLLER_NETWORK"               "${server[@]}" -e CADDY_CONTROLLER_NETWORK=127.0.0.0/8,10.0.0.0/8
expect_healthy   "server: CADDY_ADMIN overrides CADDY_CONTROLLER_NETWORK" "${server[@]}" "${no_interface[@]}" -e CADDY_ADMIN=localhost:2019
expect_healthy   "server: CADDY_ADMIN with a TCP/ prefix"                 "${server[@]}" -e CADDY_ADMIN=TCP/127.0.0.1:2019
expect_healthy   "server: CADDY_ADMIN on a unix socket with file mode"    "${server[@]}" -e 'CADDY_ADMIN=unix//data/api.sock|0222'
expect_unhealthy "server: nothing listening at CADDY_ADMIN"               "${server[@]}" -e CADDY_ADMIN=127.0.0.1:2999
expect_unhealthy "server: CADDY_ADMIN is not an admin API"                "${server[@]}" -e CADDY_ADMIN=127.0.0.1:2020
expect_unhealthy "server: CADDY_ADMIN with a port range"                  "${server[@]}" -e CADDY_ADMIN=127.0.0.1:2019-2020
expect_healthy   "server: CADDY_ADMIN=Off skips the admin API"            "${server[@]}" "${no_interface[@]}" -e CADDY_ADMIN=Off

if grep -q '"logger":"admin.api"' <<< "$(docker logs "$CONTAINER" 2>&1)"; then
  fail "server: healthcheck caused admin API log entries"
fi
pass "server: healthcheck leaves no admin API log entries"

docker exec "$CONTAINER" /bin/caddy reload --config /broken.json >/dev/null 2>&1 \
  && fail "server: loading /broken.json should have failed"
expect_healthy   "server: failed config load keeps the previous config"   "${server[@]}"

controller=(-e CADDY_DOCKER_MODE=controller)
docker_ok=(-e DOCKER_HOST=tcp://127.0.0.1:2020)
docker_down=(-e DOCKER_HOST=tcp://127.0.0.1:2021)
expect_healthy   "controller: Docker API ok"                              "${controller[@]}" "${docker_ok[@]}"
expect_unhealthy "controller: Docker API returns 503"                     "${controller[@]}" "${docker_down[@]}"
expect_healthy   "controller: Docker API over unix socket"                "${controller[@]}" -e DOCKER_HOST=unix:///data/api.sock
expect_healthy   "controller: Docker API over http://"                    "${controller[@]}" -e DOCKER_HOST=http://127.0.0.1:2020
expect_unhealthy "controller: DOCKER_HOST without a scheme"               "${controller[@]}" -e DOCKER_HOST=127.0.0.1:2020
expect_healthy   "controller: admin API not checked"                      "${controller[@]}" "${docker_ok[@]}" -e CADDY_ADMIN=127.0.0.1:2999

standalone=(-e CADDY_DOCKER_MODE=standalone)
expect_healthy   "standalone: Docker and admin API answer"                "${standalone[@]}" "${docker_ok[@]}"
expect_unhealthy "standalone: Docker API returns 503"                     "${standalone[@]}" "${docker_down[@]}"
expect_unhealthy "standalone: nothing listening at CADDY_ADMIN"           "${standalone[@]}" "${docker_ok[@]}" -e CADDY_ADMIN=127.0.0.1:2999
expect_unhealthy "unknown mode is standalone: Docker API checked"         -e CADDY_DOCKER_MODE=Server "${docker_down[@]}"
expect_healthy   "server: still healthy after the failure checks"         "${server[@]}"

section "Files bundled into the scratch image"

files="$(docker export "$CONTAINER" | tar -tf - | sed 's|^\./||')"
for file in etc/ssl/certs/ca-certificates.crt etc/mime.types usr/share/zoneinfo/UTC; do
  grep -qxF "$file" <<< "$files" || fail "file missing: /$file"
  pass "file present: /$file"
done

section "Standalone caddy-docker-proxy against the real Docker API"

# Default command (docker-proxy) without CADDY_DOCKER_MODE, which is standalone mode.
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

wait_until_healthy "standalone (default): Docker and admin API answer"
expect_unhealthy "standalone (default): Docker API unreachable"           -e DOCKER_HOST=unix:///nonexistent.sock
expect_healthy   "standalone (default): CADDY_CONTROLLER_NETWORK ignored" "${no_interface[@]}"
expect_healthy   "server: Docker API not checked"                         -e CADDY_DOCKER_MODE=server -e DOCKER_HOST=unix:///nonexistent.sock

printf '\nAll smoke tests passed for %s.\n' "$IMAGE"
