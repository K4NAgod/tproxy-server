package server

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/telegramdesktop/tproxy-server/internal/config"
)

func TestClientIPHonorsOnlyTrustedForwarding(t *testing.T) {
	application, _ := newConfiguredTestServer(t, "127.0.0.1:1", func(value *config.Config) {
		value.TrustedProxies = []string{"10.0.0.0/8", "2001:db8::1"}
	})
	defer application.Shutdown()

	cases := []struct {
		name      string
		peer      string
		forwarded string
		want      string
		wantError bool
	}{
		{"loopback without header", "127.0.0.1:1234", "", "127.0.0.1", false},
		{"loopback with header", "127.0.0.1:1234", "198.51.100.7", "198.51.100.7", false},
		{"trusted prefix with header", "10.1.2.3:1234", "198.51.100.8", "198.51.100.8", false},
		{"trusted IPv6 with header", "[2001:db8::1]:1234", "2001:db8:ffff::9", "2001:db8:ffff::9", false},
		{"trusted proxy rejects list", "10.1.2.3:1234", "198.51.100.8, 10.1.2.3", "", true},
		{"trusted proxy rejects garbage", "10.1.2.3:1234", "not-an-ip", "", true},
		{"direct client ignores header", "203.0.113.5:1234", "198.51.100.9", "203.0.113.5", false},
		{"direct client ignores list", "203.0.113.5:1234", "1.1.1.1, 2.2.2.2", "203.0.113.5", false},
		{"direct mapped IPv4", "[::ffff:203.0.113.6]:1234", "", "203.0.113.6", false},
		{"untrusted IPv6 neighbour", "[2001:db8::2]:1234", "198.51.100.1", "2001:db8::2", false},
	}
	for _, test := range cases {
		request := httptest.NewRequest(http.MethodGet, "http://"+testHost+"/", nil)
		request.RemoteAddr = test.peer
		if test.forwarded != "" {
			request.Header.Set("X-Forwarded-For", test.forwarded)
		}
		got, err := application.clientIP(request)
		if test.wantError {
			if err == nil {
				t.Fatalf("%s: accepted %q as %q", test.name, test.forwarded, got)
			}
			continue
		}
		if err != nil || got != test.want {
			t.Fatalf("%s: clientIP = %q, %v; want %q", test.name, got, err, test.want)
		}
	}
}

func TestInvalidTrustedProxiesRejectServer(t *testing.T) {
	value := config.Defaults()
	value.TrustedProxies = []string{"not-a-prefix"}
	value.TokenKeyFile = writeListenTestTokenKey(t)
	if _, err := New(value); err == nil {
		t.Fatal("server accepted an invalid trusted_proxies entry")
	}
}

func TestPublicUpstreamForwardingFollowsTrust(t *testing.T) {
	received := make(chan http.Header, 4)
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		received <- r.Header.Clone()
		_, _ = w.Write([]byte("site"))
	}))
	defer site.Close()

	application, _ := newConfiguredTestServer(t, "127.0.0.1:1", func(value *config.Config) {
		value.PublicDir = ""
		value.PublicUpstream = site.URL
	})
	defer application.Shutdown()

	direct := httptest.NewRequest(http.MethodGet, "http://"+testHost+"/", nil)
	direct.RemoteAddr = "203.0.113.5:1234"
	direct.Header.Set("X-Forwarded-For", "198.51.100.9")
	direct.Header.Set("X-Forwarded-Proto", "https")
	application.Handler().ServeHTTP(httptest.NewRecorder(), direct)
	header := <-received
	if got := header.Get("X-Forwarded-For"); got != "203.0.113.5" {
		t.Fatalf("direct client forwarded as %q", got)
	}
	if header.Get("X-Forwarded-Proto") != "" {
		t.Fatal("direct client's X-Forwarded-Proto reached the site")
	}

	proxied := httptest.NewRequest(http.MethodGet, "http://"+testHost+"/", nil)
	proxied.RemoteAddr = "127.0.0.1:1234"
	proxied.Header.Set("X-Forwarded-For", "198.51.100.9")
	proxied.Header.Set("X-Forwarded-Proto", "https")
	application.Handler().ServeHTTP(httptest.NewRecorder(), proxied)
	header = <-received
	if header.Get("X-Forwarded-For") != "198.51.100.9" || header.Get("X-Forwarded-Proto") != "https" {
		t.Fatalf("trusted proxy headers were not passed through: %v", header)
	}
}

func writeListenTestTokenKey(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "token.key")
	if err := os.WriteFile(path, bytes.Repeat([]byte{1}, 32), 0600); err != nil {
		t.Fatal(err)
	}
	return path
}
