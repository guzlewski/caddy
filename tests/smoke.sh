#!/usr/bin/env bash
set -euo pipefail

IMAGE="${1:-caddy-smoke:test}"
CONTAINER_NAME="caddy-smoke-live-$$"
TMP_DIR="$(mktemp -d)"
chmod 755 "$TMP_DIR"

cleanup() {
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "1. Checking Caddy binary and version..."
CADDY_VERSION="$(docker run --rm --entrypoint /bin/caddy "$IMAGE" version | awk '{print $1}' | sed 's/^v//')"
echo "   Detected Caddy version: ${CADDY_VERSION}"
test -n "$CADDY_VERSION"

echo "2. Checking compiled third-party modules..."
MODULES="$(docker run --rm --entrypoint /bin/caddy "$IMAGE" list-modules)"
echo "$MODULES" | grep -qE '^dns\.providers\.cloudflare([[:space:]]|$)'
echo "$MODULES" | grep -qE '^docker_proxy([[:space:]]|$)'

echo "3. Checking docker-proxy subcommand..."
docker run --rm --entrypoint /bin/caddy "$IMAGE" help docker-proxy >/dev/null

echo "4. Validating Caddyfile with Cloudflare DNS provider..."
cat <<'EOF' > "$TMP_DIR/validate.Caddyfile"
{
  auto_https off
  admin off
}
*.example.com {
  tls {
    dns cloudflare dummy_token_for_caddy_smoke_test_0000000
    resolvers 1.1.1.1
  }
  abort
}
EOF
chmod 644 "$TMP_DIR/validate.Caddyfile"
docker run --rm \
  -v "$TMP_DIR/validate.Caddyfile:/Caddyfile:ro" \
  --entrypoint /bin/caddy \
  "$IMAGE" validate --adapter caddyfile --config /Caddyfile

echo "5. Running live hardened container and healthcheck tests..."
cat <<'EOF' > "$TMP_DIR/live.Caddyfile"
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
EOF
: > "$TMP_DIR/empty.Caddyfile"
chmod 644 "$TMP_DIR/live.Caddyfile" "$TMP_DIR/empty.Caddyfile"

docker run -d --name "$CONTAINER_NAME" \
  --read-only \
  --cap-drop=ALL \
  --security-opt=no-new-privileges:true \
  --user 99:100 \
  --tmpfs /config:rw,uid=99,gid=100 \
  --tmpfs /data:rw,uid=99,gid=100 \
  -v "$TMP_DIR/live.Caddyfile:/Caddyfile:ro" \
  -v "$TMP_DIR/live.Caddyfile:/tmp/cfg/caddy/Caddyfile.autosave:ro" \
  -v "$TMP_DIR/empty.Caddyfile:/tmp/empty/caddy/Caddyfile.autosave:ro" \
  --entrypoint /bin/caddy \
  "$IMAGE" run --adapter caddyfile --config /Caddyfile >/dev/null

# Wait for admin listener + autosave.json to be ready (default/standalone mode)
for i in $(seq 1 10); do
  if docker exec "$CONTAINER_NAME" /bin/healthcheck; then
    break
  fi
  if [ "$i" -eq 10 ]; then
    docker logs "$CONTAINER_NAME"
    exit 1
  fi
  sleep 0.5
done

# Server mode: valid CIDR passes; missing autosave.json or wrong CIDR fails
docker exec -e CADDY_DOCKER_MODE=server -e CADDY_CONTROLLER_NETWORK=127.0.0.0/8 "$CONTAINER_NAME" /bin/healthcheck
! docker exec -e CADDY_DOCKER_MODE=server -e CADDY_CONTROLLER_NETWORK=127.0.0.0/8 -e XDG_CONFIG_HOME=/nonexistent "$CONTAINER_NAME" /bin/healthcheck
! docker exec -e CADDY_DOCKER_MODE=server -e CADDY_CONTROLLER_NETWORK=198.51.100.0/24 "$CONTAINER_NAME" /bin/healthcheck

# Zero-log check: server healthcheck must not trigger admin.api log entries
! docker logs "$CONTAINER_NAME" 2>&1 | grep -q '"logger":"admin.api"'

# Controller mode: HEAD /_ping 200 + non-empty Caddyfile.autosave passes; missing/empty file or 503 fails
docker exec -e CADDY_DOCKER_MODE=controller -e DOCKER_HOST=tcp://127.0.0.1:2020 -e XDG_CONFIG_HOME=/tmp/cfg "$CONTAINER_NAME" /bin/healthcheck
! docker exec -e CADDY_DOCKER_MODE=controller -e DOCKER_HOST=tcp://127.0.0.1:2020 -e XDG_CONFIG_HOME=/nonexistent "$CONTAINER_NAME" /bin/healthcheck
! docker exec -e CADDY_DOCKER_MODE=controller -e DOCKER_HOST=tcp://127.0.0.1:2020 -e XDG_CONFIG_HOME=/tmp/empty "$CONTAINER_NAME" /bin/healthcheck
! docker exec -e CADDY_DOCKER_MODE=controller -e DOCKER_HOST=tcp://127.0.0.1:2021 -e XDG_CONFIG_HOME=/tmp/cfg "$CONTAINER_NAME" /bin/healthcheck

echo "6. Checking CA certificates in scratch image..."
FILES="$(docker export "$CONTAINER_NAME" | tar -tf -)"
grep -qE '^(\./)?etc/ssl/certs/ca-certificates\.crt$' <<< "$FILES"

echo "All smoke tests passed for ${IMAGE}."
