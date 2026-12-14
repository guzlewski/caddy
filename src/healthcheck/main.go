package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	timeout   = 2 * time.Second
	adminPort = "2019"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run() error {
	switch os.Getenv("CADDY_DOCKER_MODE") {
	case "controller":
		return checkController()
	case "server":
		return checkServer(controllerNetworkIP)
	default:
		if err := pingDocker(); err != nil {
			return err
		}
		return checkServer(loopbackIP)
	}
}

func checkController() error {
	if err := pingDocker(); err != nil {
		return err
	}
	path := configPath("Caddyfile.autosave")
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Size() == 0 {
		return fmt.Errorf("%s is empty or not a file", path)
	}
	return nil
}

func checkServer(defaultAdminIP func() (string, error)) error {
	if err := checkAdminAPI(defaultAdminIP); err != nil {
		return err
	}
	return checkHTTPApp()
}

func checkAdminAPI(defaultAdminIP func() (string, error)) error {
	admin := strings.TrimSpace(os.Getenv("CADDY_ADMIN"))
	if strings.EqualFold(admin, "off") {
		return nil
	}
	network, address, err := adminAddress(admin, defaultAdminIP)
	if err != nil {
		return err
	}
	conn, err := net.DialTimeout(network, address, timeout)
	if err != nil {
		return fmt.Errorf("admin API: %w", err)
	}
	_ = conn.Close()
	return nil
}

// adminAddress splits a Caddy listen address such as "host:port", "tcp/host:port" or
// "unix//path|0660" (socket file mode) into what net.Dial takes; empty means port 2019
// on defaultAdminIP.
func adminAddress(admin string, defaultAdminIP func() (string, error)) (network, address string, err error) {
	if admin == "" {
		ip, err := defaultAdminIP()
		if err != nil {
			return "", "", err
		}
		return "tcp", net.JoinHostPort(ip, adminPort), nil
	}
	network, address, ok := strings.Cut(admin, "/")
	if !ok {
		return "tcp", admin, nil
	}
	address, _, _ = strings.Cut(address, "|")
	return strings.ToLower(strings.TrimSpace(network)), address, nil
}

func loopbackIP() (string, error) {
	return "127.0.0.1", nil
}

func controllerNetworkIP() (string, error) {
	network := os.Getenv("CADDY_CONTROLLER_NETWORK")
	if network == "" {
		return loopbackIP()
	}
	prefix, err := netip.ParsePrefix(network)
	if err != nil {
		return "", fmt.Errorf("invalid CADDY_CONTROLLER_NETWORK: %w", err)
	}
	ip, err := interfaceIPIn(prefix)
	if err != nil {
		return "", fmt.Errorf("CADDY_CONTROLLER_NETWORK: %w", err)
	}
	return ip.String(), nil
}

func interfaceIPIn(prefix netip.Prefix) (netip.Addr, error) {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return netip.Addr{}, err
	}
	for _, addr := range addrs {
		ipNet, ok := addr.(*net.IPNet)
		if !ok {
			continue
		}
		ip, ok := netip.AddrFromSlice(ipNet.IP)
		if ok && prefix.Contains(ip.Unmap()) {
			return ip.Unmap(), nil
		}
	}
	return netip.Addr{}, fmt.Errorf("no interface IP in %s", prefix)
}

func checkHTTPApp() error {
	path := configPath("autosave.json")
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	var cfg struct {
		Apps map[string]json.RawMessage `json:"apps"`
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		return fmt.Errorf("invalid %s: %w", path, err)
	}
	if _, ok := cfg.Apps["http"]; !ok {
		return fmt.Errorf("no HTTP app in %s", path)
	}
	return nil
}

func pingDocker() error {
	url, transport, err := dockerPingTarget()
	if err != nil {
		return err
	}
	client := &http.Client{
		Timeout:   timeout,
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	resp, err := client.Head(url)
	if err != nil {
		return fmt.Errorf("ping Docker API: %w", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("ping Docker API %s: %s", url, resp.Status)
	}
	return nil
}

func dockerPingTarget() (string, *http.Transport, error) {
	host := strings.TrimRight(strings.TrimSpace(os.Getenv("DOCKER_HOST")), "/")
	if host == "" {
		host = "unix:///var/run/docker.sock"
	}
	transport := &http.Transport{DisableKeepAlives: true}
	switch {
	case strings.HasPrefix(host, "unix://"):
		transport.DialContext = unixDialer(strings.TrimPrefix(host, "unix://"))
		return "http://localhost/_ping", transport, nil
	case strings.HasPrefix(host, "tcp://"):
		return "http://" + strings.TrimPrefix(host, "tcp://") + "/_ping", transport, nil
	case strings.HasPrefix(host, "http://"):
		return host + "/_ping", transport, nil
	default:
		return "", nil, fmt.Errorf("unsupported DOCKER_HOST: %s", host)
	}
}

func unixDialer(sock string) func(context.Context, string, string) (net.Conn, error) {
	d := &net.Dialer{Timeout: timeout}
	return func(ctx context.Context, _, _ string) (net.Conn, error) {
		return d.DialContext(ctx, "unix", sock)
	}
}

func configPath(name string) string {
	return filepath.Join(os.Getenv("XDG_CONFIG_HOME"), "caddy", name)
}
