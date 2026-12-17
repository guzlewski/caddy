// Package healthcheck adds the "caddy healthcheck" command used by the image's HEALTHCHECK.
package healthcheck

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"time"

	caddycmd "github.com/caddyserver/caddy/v2/cmd"
	"github.com/moby/moby/client"
)

const (
	timeout   = 2 * time.Second
	adminPort = "2019"
	// caddyMetric is always in the admin API's /metrics; finding it proves the address is Caddy's.
	caddyMetric = "caddy_config_last_reload_successful"
)

func init() {
	caddycmd.RegisterCommand(caddycmd.Command{
		Name:  "healthcheck",
		Short: "Checks this container the way CADDY_DOCKER_MODE runs it",
		Func: func(caddycmd.Flags) (int, error) {
			if err := run(); err != nil {
				return 1, err
			}
			return 0, nil
		},
	})
}

func run() error {
	switch os.Getenv("CADDY_DOCKER_MODE") {
	case "controller":
		return pingDocker()
	case "server":
		return checkAdminAPI(controllerNetworkIP)
	default:
		if err := pingDocker(); err != nil {
			return err
		}
		return checkAdminAPI(loopbackIP)
	}
}

// pingDocker connects like caddy-docker-proxy: Docker's client configured from DOCKER_HOST,
// DOCKER_TLS_VERIFY and DOCKER_CERT_PATH.
func pingDocker() error {
	docker, err := client.New(client.FromEnv)
	if err != nil {
		return fmt.Errorf("creating Docker client: %w", err)
	}
	defer func() { _ = docker.Close() }()
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	if _, err := docker.Ping(ctx, client.PingOptions{}); err != nil {
		return fmt.Errorf("ping Docker API: %w", err)
	}
	return nil
}

// checkAdminAPI reads the admin API's /metrics, the one admin request Caddy logs only at
// debug level.
func checkAdminAPI(defaultAdminIP func() (string, error)) error {
	adminAddr := strings.TrimSpace(os.Getenv("CADDY_ADMIN"))
	if strings.EqualFold(adminAddr, "off") {
		return nil
	}
	if adminAddr == "" {
		ip, err := defaultAdminIP()
		if err != nil {
			return err
		}
		adminAddr = net.JoinHostPort(ip, adminPort)
	}
	resp, err := caddycmd.AdminAPIRequest(adminAddr, http.MethodGet, "/metrics", nil, nil)
	if err != nil {
		return fmt.Errorf("admin API: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()
	return findCaddyMetric(resp.Body)
}

func findCaddyMetric(metrics io.Reader) error {
	scanner := bufio.NewScanner(metrics)
	for scanner.Scan() {
		if strings.HasPrefix(scanner.Text(), caddyMetric+" ") {
			return nil
		}
	}
	if err := scanner.Err(); err != nil {
		return fmt.Errorf("reading admin API metrics: %w", err)
	}
	return fmt.Errorf("admin API reported no %s", caddyMetric)
}

func loopbackIP() (string, error) {
	return "127.0.0.1", nil
}

func controllerNetworkIP() (string, error) {
	cidr := os.Getenv("CADDY_CONTROLLER_NETWORK")
	if cidr == "" {
		return loopbackIP()
	}
	_, network, err := net.ParseCIDR(cidr)
	if err != nil {
		return "", fmt.Errorf("invalid CADDY_CONTROLLER_NETWORK: %w", err)
	}
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return "", fmt.Errorf("listing interface addresses: %w", err)
	}
	for _, addr := range addrs {
		if ipNet, ok := addr.(*net.IPNet); ok && network.Contains(ipNet.IP) {
			return ipNet.IP.String(), nil
		}
	}
	return "", fmt.Errorf("no interface IP in CADDY_CONTROLLER_NETWORK %s", network)
}
