// Package adminapi closes the server's admin API to everyone outside CADDY_CONTROLLER_NETWORK.
//
// The server opens it on its IP address in that network, and it has no password. But Linux also accepts packets for that
// address from the server's other networks, so an app there could reach it.
package adminapi

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"slices"
	"strings"

	"github.com/caddyserver/caddy/v2"
)

// Port is where caddy-docker-proxy's controller sends the configuration.
const Port = "2019"

const (
	listenerType = "controller"
	ipVariable   = "CADDY_CONTROLLER_NETWORK_IP"
)

func init() {
	caddy.RegisterNetwork(listenerType, listen)
}

// Protect makes caddy-docker-proxy open the admin API with this package's listener, unless CADDY_ADMIN is set. That takes
// the controller too, even without CADDY_CONTROLLER_NETWORK, because each configuration that it sends says where the
// server's admin API moves. Only the server knows its IP address, so Caddy fills it in there.
func Protect(args []string) error {
	admin := strings.TrimSpace(os.Getenv("CADDY_ADMIN"))
	hasAdmin := admin != ""
	if !hasAdmin {
		caddy.DefaultAdminListen = "localhost:" + Port
	}
	if !slices.Contains(args, "docker-proxy") { // flags can come before it
		return nil
	}
	for _, arg := range args {
		// They would change what this function goes by, and leave the admin API open without a sign.
		if flag, _, _ := strings.Cut(arg, "="); flag == "--mode" || flag == "--controller-network" {
			return fmt.Errorf("%s isn't supported: set CADDY_DOCKER_MODE and CADDY_CONTROLLER_NETWORK instead", flag)
		}
	}
	mode := os.Getenv("CADDY_DOCKER_MODE")
	hasNetwork := os.Getenv("CADDY_CONTROLLER_NETWORK") != ""
	switch mode {
	case "controller", "server":
	case "", "standalone":
		if hasNetwork {
			return errors.New("CADDY_CONTROLLER_NETWORK is set, so CADDY_DOCKER_MODE must be controller or server")
		}
		return nil
	default:
		// caddy-docker-proxy would take it for standalone. A mistyped controller would then open the server's admin API.
		return fmt.Errorf("CADDY_DOCKER_MODE is %q, but must be controller, server, or standalone", mode)
	}
	if hasNetwork {
		if _, err := controllerNetwork(); err != nil {
			return err
		}
	}
	if mode == "server" && !hasNetwork && !hasAdmin {
		return errors.New("CADDY_CONTROLLER_NETWORK isn't set, so no controller could reach this server")
	}
	if strings.EqualFold(admin, "off") {
		return errors.New("CADDY_ADMIN is off, which only works in standalone mode")
	}
	placeholder := "{env." + ipVariable + "}"
	defaultHost := placeholder
	if mode == "server" && hasNetwork {
		ip, err := ServerIP()
		if err != nil {
			return err
		}
		if err := os.Setenv(ipVariable, ip); err != nil {
			return err
		}
		defaultHost = ip
	}
	if hasAdmin {
		return nil
	}
	caddy.DefaultAdminListen = protectedAddress(defaultHost)
	return os.Setenv("CADDY_ADMIN", protectedAddress(placeholder))
}

func protectedAddress(host string) string {
	return listenerType + "/" + host + ":" + Port
}

func ServerIP() (string, error) {
	network, err := controllerNetwork()
	if err != nil {
		return "", err
	}
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return "", fmt.Errorf("listing the interfaces: %w", err)
	}
	return onlyIP(addrs, network)
}

func onlyIP(addrs []net.Addr, network *net.IPNet) (string, error) {
	var ips []string
	for _, addr := range addrs {
		if ipNet, ok := addr.(*net.IPNet); ok && network.Contains(ipNet.IP) {
			ips = append(ips, ipNet.IP.String())
		}
	}
	switch len(ips) {
	case 0:
		return "", fmt.Errorf("no interface has an IP in CADDY_CONTROLLER_NETWORK %s", network)
	case 1:
		return ips[0], nil
	}
	return "", fmt.Errorf("CADDY_CONTROLLER_NETWORK %s covers more than one of this container's IPs: %s", network, strings.Join(ips, ", "))
}

func controllerNetwork() (*net.IPNet, error) {
	_, network, err := net.ParseCIDR(os.Getenv("CADDY_CONTROLLER_NETWORK"))
	if err != nil {
		return nil, fmt.Errorf("CADDY_CONTROLLER_NETWORK: %w", err)
	}
	if network.IP.To4() == nil {
		return nil, fmt.Errorf("CADDY_CONTROLLER_NETWORK %s isn't an IPv4 network", network)
	}
	return network, nil
}

// listen opens Caddy's own TCP listener, which can overlap with the previous configuration's.
func listen(ctx context.Context, _, host, port string, portOffset uint, config net.ListenConfig) (any, error) {
	network, err := controllerNetwork()
	if err != nil {
		return nil, err
	}
	addr, err := caddy.ParseNetworkAddress(net.JoinHostPort(host, port))
	if err != nil {
		return nil, err
	}
	opened, err := addr.Listen(ctx, portOffset, config)
	if err != nil {
		return nil, err
	}
	tcp, ok := opened.(net.Listener)
	if !ok {
		return nil, fmt.Errorf("unexpected listener type %T", opened)
	}
	return listener{tcp, network}, nil
}

type listener struct {
	net.Listener
	network *net.IPNet
}

// Accept goes by the source address. An app can fake it, but then the answers go to the controller network.
func (l listener) Accept() (net.Conn, error) {
	for {
		conn, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		if source, ok := conn.RemoteAddr().(*net.TCPAddr); ok && l.network.Contains(source.IP) {
			return conn, nil
		}
		caddy.Log().Named("admin").Sugar().Warnw("refused a connection from outside CADDY_CONTROLLER_NETWORK",
			"remote_addr", conn.RemoteAddr().String())
		_ = conn.Close()
	}
}
