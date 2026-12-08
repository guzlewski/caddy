package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const timeout = 3 * time.Second

func main() {
	if err := run(); err != nil {
		_, _ = os.Stderr.WriteString(err.Error() + "\n")
		os.Exit(1)
	}
}

func run() error {
	switch mode() {
	case "controller":
		return checkController()
	case "standalone":
		if err := headPing(os.Getenv("DOCKER_HOST")); err != nil {
			return err
		}
		return checkServer()
	default:
		return checkServer()
	}
}

func mode() string {
	if m := strings.ToLower(strings.TrimSpace(os.Getenv("CADDY_DOCKER_MODE"))); m != "" {
		return m
	}
	return "standalone"
}

func checkServer() error {
	host := "127.0.0.1"
	if cidrs := strings.TrimSpace(os.Getenv("CADDY_CONTROLLER_NETWORK")); cidrs != "" {
		ip, err := findIPInCIDRs(cidrs)
		if err != nil {
			return err
		}
		host = ip
	}
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(host, "2019"), timeout)
	if err != nil {
		return err
	}
	_ = conn.Close()

	data, err := os.ReadFile(configPath("autosave.json"))
	if err != nil {
		return err
	}
	var cfg struct {
		Apps map[string]json.RawMessage `json:"apps"`
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		return fmt.Errorf("invalid autosave.json: %w", err)
	}
	if _, ok := cfg.Apps["http"]; !ok {
		return errors.New("no HTTP app in autosave.json")
	}
	return nil
}

func checkController() error {
	if err := headPing(os.Getenv("DOCKER_HOST")); err != nil {
		return err
	}
	info, err := os.Stat(configPath("Caddyfile.autosave"))
	if err != nil || info.IsDir() || info.Size() == 0 {
		return errors.New("missing or empty Caddyfile.autosave")
	}
	return nil
}

func headPing(rawHost string) error {
	raw := strings.TrimRight(strings.TrimSpace(rawHost), "/")
	tr := &http.Transport{DisableKeepAlives: true}
	var url string

	switch {
	case raw == "":
		url = "http://localhost/_ping"
		tr.DialContext = unixDialer("/var/run/docker.sock")
	case strings.HasPrefix(raw, "unix://"):
		url = "http://localhost/_ping"
		tr.DialContext = unixDialer(strings.TrimPrefix(raw, "unix://"))
	case strings.HasPrefix(raw, "tcp://"):
		url = "http://" + strings.TrimPrefix(raw, "tcp://") + "/_ping"
	case strings.HasPrefix(raw, "http://"):
		url = raw + "/_ping"
	default:
		return errors.New("unsupported DOCKER_HOST: " + raw)
	}

	client := &http.Client{
		Timeout:   timeout,
		Transport: tr,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	resp, err := client.Head(url)
	if err != nil {
		return err
	}
	_ = resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return errors.New("unexpected status: " + resp.Status)
	}
	return nil
}

func unixDialer(sock string) func(context.Context, string, string) (net.Conn, error) {
	d := &net.Dialer{Timeout: timeout}
	return func(ctx context.Context, _, _ string) (net.Conn, error) {
		return d.DialContext(ctx, "unix", sock)
	}
}

func configPath(name string) string {
	dir := strings.TrimSpace(os.Getenv("XDG_CONFIG_HOME"))
	if dir == "" {
		dir = "/config"
	}
	return filepath.Join(dir, "caddy", name)
}

func findIPInCIDRs(cidrs string) (string, error) {
	var prefixes []netip.Prefix
	for _, part := range strings.Split(cidrs, ",") {
		if part = strings.TrimSpace(part); part == "" {
			continue
		}
		prefix, err := netip.ParsePrefix(part)
		if err != nil {
			return "", fmt.Errorf("invalid CADDY_CONTROLLER_NETWORK entry %q: %w", part, err)
		}
		prefixes = append(prefixes, prefix)
	}

	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return "", err
	}
	var ips []netip.Addr
	for _, a := range addrs {
		if ipNet, ok := a.(*net.IPNet); ok {
			if ip, ok := netip.AddrFromSlice(ipNet.IP); ok {
				ips = append(ips, ip.Unmap())
			}
		}
	}

	for _, prefix := range prefixes {
		for _, ip := range ips {
			if prefix.Contains(ip) {
				return ip.String(), nil
			}
		}
	}
	return "", errors.New("no interface IP in CADDY_CONTROLLER_NETWORK")
}
