package healthcheck

import (
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	caddycmd "github.com/caddyserver/caddy/v2/cmd"
)

const caddyMetrics = "# TYPE caddy_config_last_reload_successful gauge\ncaddy_config_last_reload_successful 1\n"

func setEnv(t *testing.T, env map[string]string) {
	t.Helper()
	for _, name := range []string{
		"CADDY_DOCKER_MODE", "CADDY_ADMIN", "CADDY_CONTROLLER_NETWORK",
		"DOCKER_HOST", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH", "DOCKER_API_VERSION",
	} {
		t.Setenv(name, env[name])
	}
}

func serve(t *testing.T, path string, status int, body string) (addr string, requests *int) {
	t.Helper()
	requests = new(int)
	server := httptest.NewServer(answer(path, status, body, requests))
	t.Cleanup(server.Close)
	return server.Listener.Addr().String(), requests
}

func serveUnix(t *testing.T, path string, status int, body string) (socket string) {
	t.Helper()
	socket = filepath.Join(t.TempDir(), "api.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewUnstartedServer(answer(path, status, body, new(int)))
	server.Listener = listener
	server.Start()
	t.Cleanup(server.Close)
	return socket
}

func answer(path string, status int, body string, requests *int) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		*requests++
		if r.URL.Path != path {
			http.NotFound(w, r)
			return
		}
		w.WriteHeader(status)
		_, _ = io.WriteString(w, body)
	})
}

func unusedAddr(t *testing.T) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = listener.Close() }()
	return listener.Addr().String()
}

func expectError(t *testing.T, err error, want string) {
	t.Helper()
	if err == nil {
		t.Fatalf("got no error, want one with %q", want)
	}
	if !strings.Contains(err.Error(), want) {
		t.Fatalf("got error %q, want one with %q", err, want)
	}
}

func TestEachModeChecksWhatItUses(t *testing.T) {
	const up, down = true, false
	tests := []struct {
		name, mode    string
		docker, admin bool
		wantErr       string
	}{
		{"controller needs Docker", "controller", down, up, "Docker API"},
		{"controller has no admin API", "controller", up, down, ""},
		{"server needs the admin API", "server", up, down, "admin API"},
		{"server has no Docker", "server", down, up, ""},
		{"standalone needs Docker", "standalone", down, up, "Docker API"},
		{"standalone needs the admin API", "standalone", up, down, "admin API"},
		{"standalone is healthy with both", "standalone", up, up, ""},
		{"no mode is standalone, which needs Docker", "", down, up, "Docker API"},
		{"no mode is standalone, which needs the admin API", "", up, down, "admin API"},
		{"an unknown mode is standalone, which needs Docker", "Server", down, up, "Docker API"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			dockerStatus, adminStatus := http.StatusOK, http.StatusOK
			if !tt.docker {
				dockerStatus = http.StatusServiceUnavailable
			}
			if !tt.admin {
				adminStatus = http.StatusServiceUnavailable
			}
			docker, _ := serve(t, "/_ping", dockerStatus, "OK")
			admin, _ := serve(t, "/metrics", adminStatus, caddyMetrics)
			setEnv(t, map[string]string{"CADDY_DOCKER_MODE": tt.mode, "DOCKER_HOST": "tcp://" + docker, "CADDY_ADMIN": admin})

			err := check()

			if tt.wantErr != "" {
				expectError(t, err, tt.wantErr)
			} else if err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestAskingForNothingThatTheModeDoesNotUse(t *testing.T) {
	docker, dockerRequests := serve(t, "/_ping", http.StatusOK, "OK")
	admin, adminRequests := serve(t, "/metrics", http.StatusOK, caddyMetrics)
	env := map[string]string{"DOCKER_HOST": "tcp://" + docker, "CADDY_ADMIN": admin}

	env["CADDY_DOCKER_MODE"] = "controller"
	setEnv(t, env)
	if err := check(); err != nil {
		t.Fatal(err)
	}
	if *adminRequests != 0 {
		t.Errorf("a controller asked the admin API %d times", *adminRequests)
	}

	*dockerRequests = 0
	env["CADDY_DOCKER_MODE"] = "server"
	setEnv(t, env)
	if err := check(); err != nil {
		t.Fatal(err)
	}
	if *dockerRequests != 0 {
		t.Errorf("a server asked Docker %d times", *dockerRequests)
	}
}

func TestDockerOverUnixSocket(t *testing.T) {
	setEnv(t, map[string]string{"DOCKER_HOST": "unix://" + serveUnix(t, "/_ping", http.StatusOK, "OK")})

	if err := checkDocker(); err != nil {
		t.Fatal(err)
	}
}

func TestDockerFailures(t *testing.T) {
	silent := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		select {
		case <-r.Context().Done():
		case <-time.After(5 * time.Second): // when the HEALTHCHECK would end without a reason
		}
	}))
	t.Cleanup(silent.Close)
	tests := []struct{ name, host, wantErr string }{
		{"nothing listens", "tcp://" + unusedAddr(t), "connect"},
		{"no answer", "tcp://" + silent.Listener.Addr().String(), "deadline exceeded"},
		{"no socket", "unix://" + filepath.Join(t.TempDir(), "missing.sock"), "missing.sock"},
		{"an address without a scheme", "127.0.0.1:2375", "unable to parse docker host"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			setEnv(t, map[string]string{"DOCKER_HOST": tt.host})

			expectError(t, checkDocker(), tt.wantErr)
		})
	}
}

func TestAdminAPIAddresses(t *testing.T) {
	addr, _ := serve(t, "/metrics", http.StatusOK, caddyMetrics)
	socket := serveUnix(t, "/metrics", http.StatusOK, caddyMetrics)
	for _, admin := range []string{addr, "tcp/" + addr, "TCP/" + addr, "unix/" + socket, "unix/" + socket + "|0222"} {
		t.Run(admin, func(t *testing.T) {
			if err := checkAdminAPI(admin); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestAdminAPIFailures(t *testing.T) {
	notCaddy, _ := serve(t, "/metrics", http.StatusOK, "# TYPE caddy_config_last_reload_successful gauge\ngo_goroutines 1\n")
	broken, _ := serve(t, "/metrics", http.StatusInternalServerError, "")
	tooLong, _ := serve(t, "/metrics", http.StatusOK, strings.Repeat("x", 1<<20))
	tests := []struct{ name, addr, wantErr string }{
		{"nothing listens", unusedAddr(t), "connect"},
		{"another service", notCaddy, "aren't Caddy's"},
		{"an error status", broken, "HTTP 500"},
		{"an endless line", tooLong, "token too long"},
		{"a port range", "127.0.0.1:2019-2020", "invalid admin address"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			expectError(t, checkAdminAPI(tt.addr), tt.wantErr)
		})
	}
}

func TestAdminAddr(t *testing.T) {
	const loopback, noInterface = "127.0.0.0/8", "198.51.100.0/24"
	tests := []struct{ name, mode, admin, network, want, wantErr string }{
		{name: "standalone default", want: "127.0.0.1:2019"},
		{name: "standalone ignores the controller network", network: noInterface, want: "127.0.0.1:2019"},
		{name: "server default", mode: "server", want: "127.0.0.1:2019"},
		{name: "server in the controller network", mode: "server", network: loopback, want: "127.0.0.1:2019"},
		{name: "server outside the controller network", mode: "server", network: noInterface, wantErr: "no interface has an IP in CADDY_CONTROLLER_NETWORK"},
		{name: "server with two networks", mode: "server", network: loopback + ",10.0.0.0/8", wantErr: "CADDY_CONTROLLER_NETWORK: invalid CIDR"},
		{name: "CADDY_ADMIN comes first", mode: "server", admin: "localhost:2999", network: noInterface, want: "localhost:2999"},
		{name: "CADDY_ADMIN with spaces", admin: " localhost:2999 ", want: "localhost:2999"},
		{name: "CADDY_ADMIN of only spaces", admin: " ", want: "127.0.0.1:2019"},
		{name: "admin API off", mode: "server", admin: "Off", network: noInterface, want: ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			setEnv(t, map[string]string{"CADDY_ADMIN": tt.admin, "CADDY_CONTROLLER_NETWORK": tt.network})

			got, err := adminAddr(tt.mode)

			if tt.wantErr != "" {
				expectError(t, err, tt.wantErr)
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if got != tt.want {
				t.Errorf("got %q, want %q", got, tt.want)
			}
		})
	}
}

func TestAdminAPIOffIsNotChecked(t *testing.T) {
	setEnv(t, map[string]string{"CADDY_DOCKER_MODE": "server", "CADDY_ADMIN": "off"})

	if err := check(); err != nil {
		t.Fatal(err)
	}
}

func TestCommandReportsTheReason(t *testing.T) {
	command, ok := caddycmd.Commands()["healthcheck"]
	if !ok {
		t.Fatal("the command isn't registered")
	}
	admin, _ := serve(t, "/metrics", http.StatusOK, caddyMetrics)

	setEnv(t, map[string]string{"CADDY_DOCKER_MODE": "server", "CADDY_ADMIN": admin})
	if code, err := command.Func(caddycmd.Flags{}); code != 0 || err != nil {
		t.Errorf("healthy: got exit code %d and error %v", code, err)
	}

	setEnv(t, map[string]string{"CADDY_DOCKER_MODE": "server", "CADDY_ADMIN": unusedAddr(t)})
	code, err := command.Func(caddycmd.Flags{})
	if code != 1 {
		t.Errorf("unhealthy: got exit code %d, want 1", code)
	}
	expectError(t, err, "unhealthy: asking the admin API: ")
}
