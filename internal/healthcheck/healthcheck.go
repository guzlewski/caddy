// Package healthcheck adds the "caddy healthcheck" command, which the image's HEALTHCHECK runs.
package healthcheck

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"strings"
	"time"

	caddycmd "github.com/caddyserver/caddy/v2/cmd"
	"github.com/moby/moby/client"

	"github.com/guzlewski/caddy/internal/adminapi"
)

// The values of CADDY_DOCKER_MODE. caddy-docker-proxy takes any other one for standalone.
const (
	modeController = "controller"
	modeServer     = "server"
)

const (
	// caddyMetric is always in the metrics of Caddy's admin API, so it tells Caddy from another service.
	caddyMetric   = "caddy_config_last_reload_successful"
	dockerTimeout = 2 * time.Second
)

func init() {
	caddycmd.RegisterCommand(caddycmd.Command{
		Name:  "healthcheck",
		Short: "Checks what this container needs in its CADDY_DOCKER_MODE",
		Func: func(caddycmd.Flags) (int, error) {
			if err := check(); err != nil {
				return 1, fmt.Errorf("unhealthy: %w", err)
			}
			return 0, nil
		},
	})
}

func check() error {
	mode := os.Getenv("CADDY_DOCKER_MODE")
	if mode != modeServer {
		if err := checkDocker(); err != nil {
			return fmt.Errorf("asking the Docker API: %w", err)
		}
	}
	if mode == modeController { // caddy-docker-proxy turns its admin API off
		return nil
	}
	addr, err := adminAddr(mode)
	if err != nil || addr == "" {
		return err
	}
	if err := checkAdminAPI(addr); err != nil {
		return fmt.Errorf("asking the admin API: %w", err)
	}
	return nil
}

// checkDocker connects with the same client and the same variables as caddy-docker-proxy.
func checkDocker() error {
	docker, err := client.New(client.FromEnv)
	if err != nil {
		return err
	}
	defer func() { _ = docker.Close() }()
	ctx, cancel := context.WithTimeout(context.Background(), dockerTimeout)
	defer cancel()
	_, err = docker.Ping(ctx, client.PingOptions{})
	return err
}

// checkAdminAPI asks for the metrics, because Caddy logs any other admin request at info level.
func checkAdminAPI(addr string) error {
	resp, err := caddycmd.AdminAPIRequest(addr, http.MethodGet, "/metrics", nil, nil)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	metrics := bufio.NewScanner(resp.Body)
	for metrics.Scan() {
		if strings.HasPrefix(metrics.Text(), caddyMetric+" ") {
			return nil
		}
	}
	if err := metrics.Err(); err != nil {
		return fmt.Errorf("reading the metrics: %w", err)
	}
	return errors.New("the metrics aren't Caddy's")
}

// adminAddr returns where caddy-docker-proxy opens the admin API, or "" if it's off.
func adminAddr(mode string) (string, error) {
	addr := strings.TrimSpace(os.Getenv("CADDY_ADMIN"))
	switch {
	case strings.EqualFold(addr, "off"):
		return "", nil
	case addr != "":
		return addr, nil
	case mode == modeServer && os.Getenv("CADDY_CONTROLLER_NETWORK") != "":
		ip, err := adminapi.ServerIP()
		if err != nil {
			return "", err
		}
		return net.JoinHostPort(ip, adminapi.Port), nil
	}
	return net.JoinHostPort("127.0.0.1", adminapi.Port), nil
}
