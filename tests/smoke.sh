#!/usr/bin/env bash
# Usage: tests/smoke.sh IMAGE [CADDY_VERSION], for example tests/smoke.sh ghcr.io/owner/caddy:latest 2.11.9
# It follows docs/setup.md and docs/standalone.md, with the labels of docs/cloudflare.md and the commands of
# docs/maintenance.md for an update and a new token, and gives Caddy this host's Docker socket.
set -euo pipefail
umask 022

export IMAGE="${1:?usage: tests/smoke.sh IMAGE [CADDY_VERSION]}"
VERSION="${2:-}"
REPO="$(dirname "$(dirname "$(realpath "$0")")")"
export COMPOSE_PROJECT_NAME="caddy-smoke-$$"
LABEL="caddy-smoke=$$"
DOCKER_GID="$(stat -c %g /var/run/docker.sock)"
export DOCKER_GID
WORKDIR="$(mktemp -d)"
chmod 755 "$WORKDIR"  # the containers run as another user and must read mounted files
PAGE=                 # the page in docs/ whose compose.yaml is running
cleanup() {
  docker ps -aq --filter "label=$LABEL" | xargs -r docker rm -f >/dev/null 2>&1 || true
  [ -z "$PAGE" ] || compose down --volumes --timeout 2 >/dev/null 2>&1 || true
  # The documented steps gave some of the files to another user.
  docker run --rm --quiet --volume "$WORKDIR:/work:z" busybox chown -R "$(id -u):$(id -g)" /work || true
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

section() { printf '\n== %s\n' "$*"; }
pass()    { echo "   ok    $*"; }
fail() {
  echo "   FAIL  $*" >&2
  [ -z "$PAGE" ] || compose logs --tail 40 >&2
  exit 1
}

# poll SECONDS COMMAND...: retries the command until it succeeds
poll() {
  local end=$((SECONDS + $1)); shift
  while [ "$SECONDS" -lt "$end" ]; do
    "$@" && return
    sleep 0.5
  done
  return 1
}

# quietly COMMAND...: shows the command's output only if it fails
quietly() {
  local output
  output="$("$@" 2>&1)" || fail "$*: $output"
}

# block PAGE LANGUAGE N: prints the Nth code block in this language from docs/PAGE.md
block() {
  awk -v start="\`\`\`$2" -v n="$3" '
    /^ *```/ { if (found) exit; if (!inside && $1 == start) found = (++count == n); inside = !inside; next }
    found' "$REPO/docs/$1.md"
}

# start_page PAGE N SERVICE: runs the Nth shell block of docs/PAGE.md, which creates the folders, starts the page's first
# compose.yaml with the labels of docs/cloudflare.md on SERVICE, and waits until its containers are healthy
start_page() {
  local steps
  PAGE=$1
  mkdir "$WORKDIR/$PAGE"
  # Changed here and not in the override file, so that a value that doesn't fit the others in the docs still fails.
  block "$PAGE" yaml 1 | sed -E "
    s/172\.31\.255\./172.31.254./
    s/(name|CADDY_INGRESS_NETWORKS): proxy_network/\1: $COMPOSE_PROJECT_NAME/
    /^ *ports:/s/'[0-9]+:/'127.0.0.1::/g" > "$WORKDIR/$PAGE/compose.yaml"
  { printf 'services:\n  %s:\n    labels:\n' "$3"; block cloudflare yaml 1; } > "$WORKDIR/$PAGE/cloudflare.yaml"
  steps="$(block "$PAGE" sh "$2")"
  [[ $steps == *mkdir* ]] || fail "docs/$PAGE.md: shell block $2 doesn't create the folders: $steps"
  quietly run_steps "$WORKDIR/$PAGE" "$steps"
  compose up --detach --wait --wait-timeout 60 > "$WORKDIR/up" 2>&1 || { cat "$WORKDIR/up" >&2; fail "docs/$PAGE.md: containers not healthy"; }
  pass "every container of docs/$PAGE.md is healthy"
}
# run_steps FOLDER COMMANDS [TOKEN]: runs them there and gives them the token, with a container for sudo, which could ask for
# a password
run_steps() {
  # shellcheck disable=SC2329 # the commands call it
  sudo() { docker run --rm --quiet --interactive --volume "$PWD:/work:z" --workdir /work busybox "$@"; }
  export -f sudo
  (cd "$1" && bash -euo pipefail -c "$2" <<< "${3-dummy_token_for_caddy_smoke_test_0000000}")
}
# update CHANGES: runs the update command of docs/maintenance.md, with CHANGES to the compose.yaml instead of new images
update() {
  cat > "$WORKDIR/$PAGE/update.yaml" <<< "$1"
  # It only says that it pulled, because the tested image isn't in a registry.
  COMPOSE_FILE="$WORKDIR/$PAGE/compose.yaml:$WORKDIR/$PAGE/cloudflare.yaml:$REPO/tests/$PAGE.override.yaml:$WORKDIR/$PAGE/update.yaml" \
    LC_ALL=C timeout 120 bash -euo pipefail -c "docker() { if [ \"\$*\" = 'compose pull' ]; then echo pulled; else command docker \"\$@\"; fi; }
      $(block maintenance sh 1)" > "$WORKDIR/update" 2>&1
}
# expect_token TOKEN OUTPUT: runs the command of docs/maintenance.md that stores a new Cloudflare token, and then prints the
# stored one
expect_token() {
  local output
  output="$(run_steps "$WORKDIR/$PAGE" "$(block maintenance sh 4)
    sudo cat secrets/cloudflare_api_token" "$1" 2>&1)" || fail "the new token \"$1\": $output"
  [ "$output" = "$2" ] || fail "the new token \"$1\": got: $output, want: $2"
}
stop_page() { quietly compose down --volumes --timeout 2; PAGE=; }
compose() {
  docker compose -f "$WORKDIR/$PAGE/compose.yaml" -f "$WORKDIR/$PAGE/cloudflare.yaml" -f "$REPO/tests/$PAGE.override.yaml" "$@"
}

# get SERVICE HOST [curl flags...]: asks the site at https://HOST. The app answers with the request that it got.
get() {
  local service=$1 host=$2 port; shift 2
  port="$(compose port "$service" 443)" && port="${port##*:}"
  curl -ksS --noproxy '*' --max-time 5 --resolve "$host:$port:127.0.0.1" "$@" "https://$host:$port/" 2>&1
}
answers() { [[ "$(get "$1" "$2")" == Hostname:* ]]; }

# start_app HOST TLS [docker run flags...]: starts an app after Caddy, as someone does who adds a site, with the labels from
# docs/cloudflare.md
start_app() {
  block cloudflare yaml 2 | sed -E "s/^ *([^:]+): '?([^']*)'?$/\1=\2/; s/upstreams 8080/upstreams 80/" > "$WORKDIR/labels"
  docker run --detach --label "$LABEL" --network "$COMPOSE_PROJECT_NAME" \
    --label "caddy=$1" --label "caddy.tls=$2" --label-file "$WORKDIR/labels" "${@:3}" traefik/whoami >/dev/null
}

# expect_client_ip SERVICE IP: names another client and another site in the headers of a request, and checks what the app gets
expect_client_ip() {
  local request
  request="$(get "$1" late.test -H 'Host: late.test' -H 'CF-Connecting-IP: 203.0.113.7' -H 'X-Forwarded-For: 198.51.100.1' \
    -H 'X-Real-IP: 198.51.100.2' -H 'True-Client-IP: 198.51.100.3' -H 'X-Client-IP: 198.51.100.4' \
    -H 'Forwarded: for=198.51.100.5;host=other.test' -H 'X-Forwarded-Host: other.test')" || fail "late.test doesn't answer: $request"
  [ "$(grep -iE '^(cf-connecting-ip|forwarded|true-client-ip|x-client-ip|x-forwarded-(for|host)|x-real-ip):' <<< "$request" | tr -d '\r' | sort)" = "Cf-Connecting-Ip: $2
X-Forwarded-For: $2
X-Forwarded-Host: late.test
X-Real-Ip: $2" ] || fail "the app gets another client IP than $2, or another site than late.test: $request"
}

# server_ip NETWORK: the server's IP address in it
server_ip() { docker inspect --format "{{(index .NetworkSettings.Networks \"$1\").IPAddress}}" "$(compose ps --quiet server)"; }

# expect_unhealthy SERVICE REASON [docker compose exec flags...]
expect_unhealthy() {
  local service=$1 reason=$2 output; shift 2
  if output="$(compose exec -T "$@" "$service" caddy healthcheck 2>&1)"; then fail "$service: healthy, want: $reason"; fi
  [[ $output == *"unhealthy: $reason"* ]] || fail "$service: got: $output, want: $reason"
  pass "unhealthy  $service: $reason"
}

# expect_refused REASON [docker run flags...] IMAGE [arguments...]: checks that the container stops and says why
expect_refused() {
  local reason=$1 output code=0; shift
  output="$(timeout 20 docker run --rm --label "$LABEL" "$@" 2>&1)" || code=$?
  [ "$code" = 1 ] || fail "exit code $code, want 1 and: $reason, got: $output"  # 124: it was still running
  [[ $output == *"$reason"* ]] || fail "got: $output, want: $reason"
  pass "refuses to start: $reason"
}

# logged SERVICE REGEX
logged() { grep -qE "$2" <<< "$(compose logs --no-log-prefix "$1" 2>&1)"; }

# expect_not_logged SERVICE WHAT REGEX [EXCEPT_REGEX]
expect_not_logged() {
  local logs
  logs="$(compose logs --no-log-prefix "$1" 2>&1)" || fail "$1: can't read the logs"
  if grep -E "$3" <<< "$logs" | grep -vE "${4:-^$}"; then fail "$1: $2 in the log"; fi
  pass "$1: no $2 in the log"
}
ERRORS='"level":"(error|fatal|panic)"'
SERVER_NOT_READY='"msg":"Failed to (send configuration to|check configuration of)".*connect: connection refused"'
HEALTH_CHECKS='"msg":"received request","method":"GET"'
CONTROLLER_CHECKS='"uri":"/id/'
SERVER_TEST_ERRORS='"logger":"(http\.log\.error|pki\.ca\.local|tls|tls\.obtain)"|"error":"unknown object ID .*"status_code":404'

# Each caddy-docker-proxy reads the labels of all containers, so a real one would take over the test's settings.
# It may have no labels itself.
containers="$(docker ps --quiet | xargs -r docker inspect --format '{{.Name}} {{json .Config.Labels}} {{json .Args}}')"
if real="$(grep -E '"caddy([._][^"]*)?":| \["(.*[ "])?docker-proxy[ "\]' <<< "$containers" | cut -d' ' -f1)"; then
  fail "run this on a host without another caddy-docker-proxy or other containers that have caddy labels: $real"
fi

section "Image"

config="$(docker image inspect --format '{{.Config.User}} {{json .Config.Entrypoint}} {{json .Config.Cmd}} {{with .Config.Healthcheck}}{{json .Test}} {{.Interval}} {{.Timeout}} {{.StartPeriod}} {{.StartInterval}}{{end}}' "$IMAGE")"
[ "$config" = '65534:65534 ["/bin/caddy"] ["docker-proxy"] ["CMD","/bin/caddy","healthcheck"] 30s 5s 30s 2s' ] || fail "image config: $config"
pass "runs caddy docker-proxy as 65534:65534, with a health check"

version="$(docker run --rm "$IMAGE" version | cut -d' ' -f1)"
[[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Caddy version: $version"
[ -z "$VERSION" ] || [ "$version" = "v$VERSION" ] || fail "Caddy version: $version, want v$VERSION"
pass "has Caddy $version"

modules="$(docker run --rm "$IMAGE" list-modules)"
for module in dns.providers.cloudflare docker_proxy http.ip_sources.cloudflare; do
  grep -qxF "$module" <<< "$modules" || fail "plugin missing: $module"
done
pass "has the three plugins"

container="$(docker create --label "$LABEL" "$IMAGE")"
docker export --output "$WORKDIR/image.tar" "$container"
docker rm "$container" >/dev/null
# Docker adds files of its own (/.dockerenv, /dev/console, /etc/hosts, ...); only the image's are compared.
files="$(tar -tvf "$WORKDIR/image.tar" | awk '{print $1, $2, $6}' | grep -vE ' (\.dockerenv|(dev|proc|sys)/.*|etc/(hosts|hostname|resolv\.conf|mtab)?|bin/)$' |
  grep -vE '^([-h]r[w-]-r--r--|drwxr-xr-x) 0/0 usr/share/zoneinfo/.')"
[ "$files" = "-rwxr-xr-x 0/0 bin/caddy
drwxr-xr-x 65534/65534 config/
drwxr-xr-x 65534/65534 data/
-rw-r--r-- 0/0 etc/mime.types
drwxr-xr-x 0/0 etc/ssl/
drwxr-xr-x 0/0 etc/ssl/certs/
-rw-r--r-- 0/0 etc/ssl/certs/ca-certificates.crt
drwxr-xr-x 0/0 usr/
drwxr-xr-x 0/0 usr/share/
drwxr-xr-x 0/0 usr/share/zoneinfo/" ] || fail "files in the image:"$'\n'"$files"
pass "contains only the binary, the MIME types, the CA certificates, the time zones, and two empty folders"

# Nothing else notices if the public CA certificates are missing, because the tests ask no public server.
cas="$(tar -xOf "$WORKDIR/image.tar" etc/ssl/certs/ca-certificates.crt | grep -c '^-----BEGIN CERTIFICATE-----$')" || true
[ "$cas" -ge 100 ] || fail "CA certificates in the image: $cas, want at least 100"
pass "has the public CA certificates"

# Otherwise, the server's admin API could be open to apps without a sign.
expect_refused "--mode isn't supported" "$IMAGE" docker-proxy --mode=server
expect_refused "CADDY_DOCKER_MODE is" --env CADDY_DOCKER_MODE=Server "$IMAGE"
expect_refused "CADDY_DOCKER_MODE must be" --env CADDY_CONTROLLER_NETWORK=172.31.254.0/24 "$IMAGE"

section "Caddyfile"

cat > "$WORKDIR/Caddyfile" <<'CADDYFILE'
{
	auto_https off
	servers {
		trusted_proxies cloudflare 192.168.1.10
		client_ip_headers CF-Connecting-IP
	}
}
http://:8080 {
	respond /time {time.now}
	root /srv
	file_server
}
https://*.example.com {
	tls {
		dns cloudflare dummy_token_for_caddy_smoke_test_0000000
		resolvers 1.1.1.1
	}
	abort
}
CADDYFILE
mkdir "$WORKDIR/srv"
echo font > "$WORKDIR/srv/font.woff2"
docker run --detach --name "$COMPOSE_PROJECT_NAME-caddyfile" --label "$LABEL" \
  --read-only --cap-drop=ALL --security-opt=no-new-privileges:true --tmpfs /config:uid=65534 --tmpfs /data:uid=65534 \
  --publish 127.0.0.1::8080 --env CADDY_DOCKER_MODE=server --env CADDY_ADMIN= --env TZ=Asia/Tokyo \
  --volume "$WORKDIR/Caddyfile:/etc/caddy/Caddyfile:ro,z" --volume "$WORKDIR/srv:/srv:ro,z" \
  "$IMAGE" run --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null
caddyfile_healthy() { docker exec "$COMPOSE_PROJECT_NAME-caddyfile" caddy healthcheck >/dev/null 2>&1; }
poll 10 caddyfile_healthy || { docker logs "$COMPOSE_PROJECT_NAME-caddyfile" >&2; fail "Caddyfile: not healthy"; }
pass "runs a Caddyfile that uses both Cloudflare plugins"
address="$(docker port "$COMPOSE_PROJECT_NAME-caddyfile" 8080)"
type="$(curl -fsS --noproxy '*' --max-time 5 -o /dev/null -w '%{content_type}' "http://$address/font.woff2")" || fail "file server: no answer"
[ "$type" = font/woff2 ] || fail "file server: content type \"$type\", want font/woff2"
pass "knows the MIME types"
time="$(curl -fsS --noproxy '*' --max-time 5 "http://$address/time")" || fail "{time.now}: no answer"
[[ $time == *" +0900 JST"* ]] || fail "{time.now} with TZ=Asia/Tokyo: $time"
pass "uses the time zone in TZ"
docker rm -f "$COMPOSE_PROJECT_NAME-caddyfile" >/dev/null

section "The setup with a socket proxy, a controller, and a server"

start_page setup 2 controller
poll 45 answers server whoami.test || fail "whoami.test doesn't answer"
pass "serves the example app"
start_app late.test internal
poll 15 answers server late.test || fail "late.test doesn't answer, so the controller misses Docker's events"
pass "serves an app that starts later, without waiting for the next poll"
expect_client_ip server 203.0.113.7
pass "gives the app the client's IP from a trusted proxy"
expect_not_logged controller errors "$ERRORS" "$SERVER_NOT_READY"
expect_not_logged server errors "$ERRORS" "$SERVER_TEST_ERRORS"
# Only the server notices that the certificate is missing, and then refuses the whole configuration.
start_app broken.test "/missing.crt /missing.key"
poll 15 logged controller '"error":"unexpected status 400: ' || fail "controller: doesn't log that the server refused a configuration"
for service in controller server; do
  logged "$service" "$ERRORS.*/missing\.crt" || fail "$service: the search for errors doesn't find the one about /missing.crt"
done
logged server "${HEALTH_CHECKS/GET/POST}" || fail "server: the search for health checks doesn't even find the controller's requests"
pass "the searches for errors and health checks in the logs work"
quietly compose exec -T server caddy healthcheck
for host in whoami.test late.test; do
  answers server "$host" || fail "$host doesn't answer, so the server doesn't go on with its last good configuration"
done
pass "goes on with the last good configuration if it can't load a new one"
admin="$(server_ip "${COMPOSE_PROJECT_NAME}_caddy_network")"
[[ $admin =~ ^172\.31\.254\.[0-9]+$ ]] || fail "server: unexpected IP in caddy_network: $admin"
if curl -s --noproxy '*' --max-time 3 "http://$admin:2019/config/" >/dev/null; then fail "the host reaches the server's admin API"; fi
pass "the host can't reach the server's admin API"
# An app can send packets for caddy_network straight to the server, because both are in proxy_network. This one does it with
# a route, and first asks port 80, to show that the route works.
answer="$(docker run --rm --quiet --label "$LABEL" --network "$COMPOSE_PROJECT_NAME" --cap-add=NET_ADMIN busybox sh -c "
  ip route add $admin via $(server_ip "$COMPOSE_PROJECT_NAME")
  for port in 80 2019; do
    printf 'GET /config/ HTTP/1.1\r\nHost: $admin:2019\r\nConnection: close\r\n\r\n' | nc -w 3 $admin \$port | sed \"s/^/\$port: /\"
  done" 2>&1)"
[[ $answer == "80: HTTP/1.1 "* ]] || fail "the app can't send packets straight to the server: $answer"
[[ $answer != *"2019: "* ]] || fail "an app reaches the server's admin API: $answer"
logged server '"msg":"refused a connection from outside CADDY_CONTROLLER_NETWORK"' || fail "server: the refused connection isn't in the log"
pass "an app can't reach the server's admin API"
docker ps --quiet --filter label=caddy=broken.test | xargs docker rm --force >/dev/null
start_app persist.test internal --label caddy_1.persist_config=off
poll 15 answers server persist.test || fail "persist.test doesn't answer"
start_app next.test internal
poll 15 answers server next.test || fail "next.test doesn't answer, so the server's admin API moved"
pass "the server's admin API stays where it is with persist_config off"
caddyfile="$(compose exec -T controller caddy fmt /config/caddy/Caddyfile.autosave 2>&1)" || true  # it also fails if it had to format it
[[ $caddyfile == *whoami.test* ]] || fail "the generated Caddyfile lacks whoami.test: $caddyfile"
pass "shows the generated Caddyfile"
expect_not_logged server "health checks" "$HEALTH_CHECKS" "$CONTROLLER_CHECKS"
expect_unhealthy server     "asking the admin API: "    --env CADDY_ADMIN=127.0.0.1:2999
expect_unhealthy server     "no interface has an IP in" --env CADDY_CONTROLLER_NETWORK=198.51.100.0/24
expect_unhealthy server     "CADDY_CONTROLLER_NETWORK 0.0.0.0/0 covers more than one" --env CADDY_CONTROLLER_NETWORK=0.0.0.0/0
if update "services: {socket-proxy: {entrypoint: /missing}, controller: {environment: {NEW: 1}}, server: {environment: {NEW: 1}}}"; then
  fail "the update command doesn't notice that the socket proxy can't start"
fi
answers server whoami.test || fail "whoami.test is down after an update with a broken socket proxy: $(cat "$WORKDIR/update")"
pass "serves the example app after an update with a broken socket proxy"
update "services: {socket-proxy: {environment: {NEW: 2}}, controller: {environment: {NEW: 2}}, server: {environment: {NEW: 2}}}" ||
  fail "the update command fails: $(cat "$WORKDIR/update")"
[ "$(head -n 1 "$WORKDIR/update")" = pulled ] || fail "the update command doesn't pull first: $(cat "$WORKDIR/update")"
[ "$(compose exec -T server caddy environ | grep ^NEW=)" = NEW=2 ] || fail "the update command doesn't replace the server"
poll 45 answers server whoami.test || fail "whoami.test is down after an update: $(cat "$WORKDIR/update")"
pass "serves the example app after an update"
if update "services: {job: {image: busybox, command: 'true', network_mode: none, labels: [$LABEL]}, controller: {environment: {NEW: 3}}, server: {environment: {NEW: 3}}}"; then
  fail "the update command doesn't notice that an app isn't healthy"
fi
[ "$(compose exec -T server caddy environ | grep ^NEW=)" = NEW=3 ] || fail "the update command doesn't replace the server: $(cat "$WORKDIR/update")"
poll 15 answers server whoami.test || fail "whoami.test is down after an update with an app that isn't healthy: $(cat "$WORKDIR/update")"
pass "serves the example app after an update with another app that isn't healthy"
for token in '' dummy_token_for_caddy_smoke_test_1; do
  expect_token "$token" "The token wasn't changed."$'\n'dummy_token_for_caddy_smoke_test_0000000
done
pass "keeps the old Cloudflare token, and says so, if the new one is empty or cut off"
expect_token dummy_token_for_caddy_smoke_test_11 dummy_token_for_caddy_smoke_test_11
pass "stores a new Cloudflare token"
quietly compose stop --timeout 2 socket-proxy
expect_unhealthy controller "asking the Docker API: "
answers server whoami.test || fail "whoami.test needs the socket proxy"
pass "serves the example app without the Docker API"
docker ps -aq --filter "label=$LABEL" | xargs -r docker rm -f >/dev/null
stop_page

section "The standalone setup"

quietly openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=pebble -addext subjectAltName=DNS:pebble \
  -keyout "$WORKDIR/pebble.key" -out "$WORKDIR/pebble.crt"
start_page standalone 1 caddy
poll 30 answers caddy whoami.test || fail "whoami.test doesn't answer. Maybe Caddy got no certificate"
pass "serves the example app"
connection="$(get caddy whoami.test --verbose)"
[[ $connection == *"issuer: CN=Pebble "* ]] || fail "whoami.test has a certificate from another CA than Pebble: $connection"
pass "gets a certificate from a CA that SSL_CERT_FILE makes it trust"
start_app late.test internal
poll 15 answers caddy late.test || fail "late.test doesn't answer"
# This request doesn't come from Cloudflare, but from Docker's gateway.
expect_client_ip caddy "$(docker network inspect --format '{{(index .IPAM.Config 0).Gateway}}' "$COMPOSE_PROJECT_NAME")"
pass "gives the app the visitor's own IP, whatever the headers say"
expect_not_logged caddy errors "$ERRORS"
expect_not_logged caddy "health checks" "$HEALTH_CHECKS"
expect_unhealthy caddy "asking the Docker API: " --env DOCKER_HOST=unix:///nonexistent.sock
expect_unhealthy caddy "asking the admin API: "  --env CADDY_ADMIN=127.0.0.1:2999
docker ps -aq --filter "label=$LABEL" | xargs -r docker rm -f >/dev/null
stop_page

printf '\nAll smoke tests passed for %s.\n' "$IMAGE"
