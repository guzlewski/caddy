// Package plugin is this image's own code in Caddy: the health check and the protection of the admin API.
package plugin

import (
	"os"

	"github.com/caddyserver/caddy/v2"

	"github.com/guzlewski/caddy/internal/adminapi"
	// The `caddy healthcheck` command.
	_ "github.com/guzlewski/caddy/internal/healthcheck"
)

// xcaddy generates the main function, so this can't be in there. It's early enough, because caddy-docker-proxy reads the
// variables only when its command runs.
func init() {
	if err := adminapi.Protect(os.Args[1:]); err != nil {
		caddy.Log().Error(err.Error())
		os.Exit(1)
	}
}
