package adminapi

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/caddyserver/caddy/v2"
)

// setEnv also has the test's end undo what Protect sets.
func setEnv(t *testing.T, mode, network, admin string) {
	t.Helper()
	previous := caddy.DefaultAdminListen
	t.Cleanup(func() { caddy.DefaultAdminListen = previous })
	caddy.DefaultAdminListen = admin
	t.Setenv("CADDY_DOCKER_MODE", mode)
	t.Setenv("CADDY_CONTROLLER_NETWORK", network)
	t.Setenv("CADDY_ADMIN", admin)
	t.Setenv(ipVariable, "")
}

func expectError(t *testing.T, err error, want string) {
	t.Helper()
	if err == nil || !strings.Contains(err.Error(), want) {
		t.Fatalf("got error %v, want one with %q", err, want)
	}
}

func getFrom(source, url string) (string, error) {
	dialer := net.Dialer{LocalAddr: &net.TCPAddr{IP: net.ParseIP(source)}}
	client := http.Client{Transport: &http.Transport{DialContext: dialer.DialContext}, Timeout: 5 * time.Second}
	defer client.CloseIdleConnections()
	resp, err := client.Get(url)
	if err != nil {
		return "", err
	}
	defer func() { _ = resp.Body.Close() }()
	body, err := io.ReadAll(resp.Body)
	return string(body), err
}

func TestOnlyTheControllerNetworkGetsAnAnswer(t *testing.T) {
	setEnv(t, "server", "127.0.1.0/24", "")
	addr, err := caddy.ParseNetworkAddress("controller/127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	listener, err := addr.Listen(t.Context(), 0, net.ListenConfig{})
	if err != nil {
		t.Fatal(err)
	}
	requests := 0
	server := &http.Server{ReadHeaderTimeout: time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests++
		_, _ = io.WriteString(w, "config")
	})}
	go func() { _ = server.Serve(listener.(net.Listener)) }()
	t.Cleanup(func() { _ = server.Close() })
	address := listener.(net.Listener).Addr().String()
	url := "http://" + address

	if host, _, _ := net.SplitHostPort(address); host != "127.0.0.1" {
		t.Errorf("listens on %q, want only 127.0.0.1", host)
	}
	body, err := getFrom("127.0.2.1", url)
	if err == nil {
		t.Errorf("another network got the answer %q", body)
	}
	if errors.Is(err, context.DeadlineExceeded) {
		t.Error("the connection from another network stays open")
	}
	if requests != 0 {
		t.Error("a request from another network was handled")
	}
	if body, err := getFrom("127.0.1.1", url); err != nil || body != "config" {
		t.Errorf("the controller network got the answer %q and error %v", body, err)
	}
}

type failingListener struct {
	net.Listener
	err error
}

func (l failingListener) Accept() (net.Conn, error) { return nil, l.err }

func TestAcceptDoesNotWrapAnError(t *testing.T) {
	temporary := &net.OpError{Op: "accept", Err: syscall.EMFILE}

	_, err := listener{failingListener{err: temporary}, nil}.Accept()

	if err != error(temporary) { //nolint:errorlint // http.Server doesn't recognize a wrapped one either
		t.Errorf("got error %#v, want the listener's own", err)
	}
}

func TestNoListenerWithoutAControllerNetwork(t *testing.T) {
	for _, network := range []string{"", "127.0.0.1"} {
		t.Run(network, func(t *testing.T) {
			setEnv(t, "server", network, "")

			_, err := caddy.NetworkAddress{Network: "controller", Host: "127.0.0.1"}.Listen(t.Context(), 0, net.ListenConfig{})

			expectError(t, err, "CADDY_CONTROLLER_NETWORK: invalid CIDR")
		})
	}
}

func TestProtect(t *testing.T) {
	const loopback, protected = "127.0.0.0/8", "controller/{env.CADDY_CONTROLLER_NETWORK_IP}:2019"
	const resolved, local = "controller/127.0.0.1:2019", "localhost:2019"
	tests := []struct{ name, command, mode, network, admin, wantAdmin, wantDefault, wantIP string }{
		{name: "server", command: "docker-proxy", mode: "server", network: loopback, wantAdmin: protected, wantDefault: resolved, wantIP: "127.0.0.1"},
		{name: "controller", command: "docker-proxy", mode: "controller", network: "198.51.100.0/24", wantAdmin: protected, wantDefault: protected},
		{name: "controller without a controller network", command: "docker-proxy", mode: "controller", wantAdmin: protected, wantDefault: protected},
		{name: "standalone", command: "docker-proxy", mode: "standalone", wantDefault: local},
		{name: "no mode is standalone", command: "docker-proxy", wantDefault: local},
		{name: "CADDY_ADMIN is set without a controller network", command: "docker-proxy", mode: "server", admin: "localhost:2020", wantAdmin: "localhost:2020", wantDefault: "localhost:2020"},
		{name: "CADDY_ADMIN is set", command: "docker-proxy", mode: "server", network: loopback, admin: "localhost:2020", wantAdmin: "localhost:2020", wantDefault: "localhost:2020", wantIP: "127.0.0.1"},
		{name: "standalone without an admin API", command: "docker-proxy", mode: "standalone", admin: "off", wantAdmin: "off", wantDefault: "off"},
		{name: "CADDY_ADMIN of only spaces", command: "docker-proxy", mode: "server", network: loopback, admin: " ", wantAdmin: protected, wantDefault: resolved, wantIP: "127.0.0.1"},
		{name: "another command", command: "run", mode: "server", network: loopback, wantDefault: local},
		{name: "another command with CADDY_ADMIN", command: "run", mode: "server", admin: "off", wantAdmin: "off", wantDefault: "off"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			setEnv(t, tt.mode, tt.network, tt.admin)

			if err := Protect([]string{tt.command}); err != nil {
				t.Fatal(err)
			}

			if got := os.Getenv("CADDY_ADMIN"); got != tt.wantAdmin {
				t.Errorf("CADDY_ADMIN is %q, want %q", got, tt.wantAdmin)
			}
			if got := caddy.DefaultAdminListen; got != tt.wantDefault {
				t.Errorf("Caddy's default is %q, want %q", got, tt.wantDefault)
			}
			if got := os.Getenv(ipVariable); got != tt.wantIP {
				t.Errorf("%s is %q, want %q", ipVariable, got, tt.wantIP)
			}
		})
	}
}

func TestProtectRefusesFlagsThatItCannotFollow(t *testing.T) {
	for _, flag := range []string{"--mode", "--mode=server", "--controller-network", "--controller-network=127.0.0.0/8"} {
		t.Run(flag, func(t *testing.T) {
			setEnv(t, "", "", "")

			name, _, _ := strings.Cut(flag, "=")
			expectError(t, Protect([]string{"docker-proxy", "--polling-interval", "5s", flag}), name+" isn't supported")
			expectError(t, Protect([]string{flag, "docker-proxy"}), name+" isn't supported")
		})
	}
}

func TestProtectRefusesAnUnknownMode(t *testing.T) {
	for _, mode := range []string{"Controller", "sever", " server"} {
		t.Run(mode, func(t *testing.T) {
			setEnv(t, mode, "127.0.0.0/8", "")

			expectError(t, Protect([]string{"docker-proxy"}), "CADDY_DOCKER_MODE is")
		})
	}
}

func TestProtectRefusesAControllerNetworkInStandaloneMode(t *testing.T) {
	for _, mode := range []string{"", "standalone"} {
		t.Run(mode, func(t *testing.T) {
			setEnv(t, mode, "127.0.0.0/8", "")

			expectError(t, Protect([]string{"docker-proxy"}), "CADDY_DOCKER_MODE must be controller or server")
		})
	}
}

func TestProtectWithAFlagBeforeTheCommand(t *testing.T) {
	setEnv(t, "server", "127.0.0.0/8", "")

	if err := Protect([]string{"--polling-interval", "5s", "docker-proxy"}); err != nil {
		t.Fatal(err)
	}

	if os.Getenv("CADDY_ADMIN") == "" {
		t.Error("the admin API isn't protected")
	}
}

func TestProtectWithoutACommand(t *testing.T) {
	setEnv(t, "server", "127.0.0.0/8", "")

	if err := Protect(nil); err != nil {
		t.Fatal(err)
	}
}

func TestProtectFailsOnAServerOutsideTheControllerNetwork(t *testing.T) {
	setEnv(t, "server", "198.51.100.0/24", "")

	expectError(t, Protect([]string{"docker-proxy"}), "no interface has an IP in CADDY_CONTROLLER_NETWORK 198.51.100.0/24")
}

func TestAControllerNetworkThatCoversTwoOfTheServersNetworksIsRefused(t *testing.T) {
	_, network, err := net.ParseCIDR("172.16.0.0/12")
	if err != nil {
		t.Fatal(err)
	}
	mask := net.CIDRMask(16, 32)
	addrs := []net.Addr{
		&net.IPNet{IP: net.IPv4(127, 0, 0, 1), Mask: net.CIDRMask(8, 32)},
		&net.IPNet{IP: net.IPv4(172, 18, 0, 2), Mask: mask},
		&net.IPNet{IP: net.IPv4(172, 19, 0, 3), Mask: mask},
	}

	_, err = onlyIP(addrs, network)

	expectError(t, err, "172.18.0.2, 172.19.0.3")
}

func TestProtectRefusesAnInvalidControllerNetwork(t *testing.T) {
	tests := []struct{ network, want string }{
		{"172.31.255.0", "CADDY_CONTROLLER_NETWORK: invalid CIDR"},
		{"fd00:dead:beef::/64", "CADDY_CONTROLLER_NETWORK fd00:dead:beef::/64 isn't an IPv4 network"},
	}
	for _, mode := range []string{"controller", "server"} {
		for _, tt := range tests {
			t.Run(mode+" "+tt.network, func(t *testing.T) {
				setEnv(t, mode, tt.network, "")

				expectError(t, Protect([]string{"docker-proxy"}), tt.want)
			})
		}
	}
}

func TestProtectRefusesToTurnTheAdminAPIOff(t *testing.T) {
	for _, mode := range []string{"controller", "server"} {
		for _, network := range []string{"", "127.0.0.0/8"} {
			for _, admin := range []string{"off", " OFF "} {
				t.Run(mode+" "+network+" "+admin, func(t *testing.T) {
					setEnv(t, mode, network, admin)

					expectError(t, Protect([]string{"docker-proxy"}), "CADDY_ADMIN is off")
				})
			}
		}
	}
}

func TestProtectFailsOnAServerWithoutAControllerNetwork(t *testing.T) {
	setEnv(t, "server", "", " ")

	expectError(t, Protect([]string{"docker-proxy"}), "CADDY_CONTROLLER_NETWORK isn't set")
}
