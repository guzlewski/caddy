# Instructions for agents

This image faces the internet, holds the keys of every site's certificate, and may reach the Docker socket. It updates
itself on its users' hosts, so a mistake that passes CI takes their sites down.

## Before you change something

Read [ARCHITECTURE.md](ARCHITECTURE.md), above all these sections:

- [What must always hold](ARCHITECTURE.md#what-must-always-hold): each item has a test. Keep it that way. Below
  the list is what the tests don't cover.
- [Deliberate trade-offs](ARCHITECTURE.md#deliberate-trade-offs): these are decisions, not bugs to fix.
- [What the code relies on](ARCHITECTURE.md#what-the-code-relies-on): how Caddy and caddy-docker-proxy behave. Check a
  new assumption in their source, for the versions in the `Dockerfile`, and add it.
- [Conventions](ARCHITECTURE.md#conventions): follow them.

If general rules, such as a plugin's, say something else, this file and ARCHITECTURE.md win.

## Never

- Push, open or merge a pull request, or run the CI workflow on GitHub, unless you were asked to. What reaches `master`
  can replace `latest`, and so can a run by hand. Commit on a branch, and say which commits are ready.
- Try out broken code in the repository. Use a copy outside it.
- Get around the smoke tests' check for another caddy-docker-proxy and other containers with `caddy` labels. A real Caddy
  would take over the test's settings, and stop renewing its certificates.
- Ask a real certificate authority for a certificate, or use a real Cloudflare token, in a test.

## Before you finish

- Run the commands in the README's [Development](README.md#development) section. If a tool is missing,
  [Testing, build, and release](ARCHITECTURE.md#testing-build-and-release) names the images to use instead. Say which
  commands you couldn't run.
- Update the docs in the same change. The [README](README.md) and `docs/` own what operators see: setup, settings, and
  behavior. ARCHITECTURE.md owns the reasons. Don't repeat one in the other.
- `tests/smoke.sh` runs code blocks of `docs/setup.md`, `docs/standalone.md`, `docs/cloudflare.md`, and
  `docs/maintenance.md`, and finds them by their order. If you change one, or add one before it, look at the script and the
  override files in `tests/` too.
- If you add a plugin or an input of the image, follow
  [Testing, build, and release](ARCHITECTURE.md#testing-build-and-release).
