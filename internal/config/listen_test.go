package config

import (
	"os"
	"path/filepath"
	"testing"
)

func listenTestConfig(t *testing.T) Config {
	t.Helper()
	directory := t.TempDir()
	if err := os.WriteFile(filepath.Join(directory, "index.html"), []byte("site"), 0600); err != nil {
		t.Fatal(err)
	}
	value := Defaults()
	value.PublicHostname = "proxy.example.com"
	value.ProfilesFile = "profiles.json"
	value.PublicDir = directory
	return value
}

func TestListenAcceptsAnyAddress(t *testing.T) {
	value := listenTestConfig(t)
	for _, listen := range []string{
		"127.0.0.1:8080",
		"0.0.0.0:8080",
		":8080",
		"192.0.2.10:443",
		"[::]:8443",
		"[2001:db8::1]:80",
		"[::1]:8080",
	} {
		value.Listen = listen
		if err := value.validate(); err != nil {
			t.Fatalf("listen %q was rejected: %v", listen, err)
		}
	}
	for _, listen := range []string{
		"localhost:8080",
		"example.com:443",
		"0.0.0.0",
		"0.0.0.0:0",
		"0.0.0.0:65536",
		"0.0.0.0:http",
	} {
		value.Listen = listen
		if err := value.validate(); err == nil {
			t.Fatalf("invalid listen %q was accepted", listen)
		}
	}
}

func TestAdminListenStaysLoopback(t *testing.T) {
	value := listenTestConfig(t)
	value.Listen = "0.0.0.0:8080"
	for _, admin := range []string{"0.0.0.0:8081", ":8081", "192.0.2.10:8081"} {
		value.AdminListen = admin
		if err := value.validate(); err == nil {
			t.Fatalf("non-loopback admin_listen %q was accepted", admin)
		}
	}
	value.AdminListen = "127.0.0.1:9000"
	if err := value.validate(); err != nil {
		t.Fatalf("loopback admin_listen on a custom port was rejected: %v", err)
	}
}

func TestListenersMustNotOverlap(t *testing.T) {
	value := listenTestConfig(t)
	for _, pair := range [][2]string{
		{"127.0.0.1:8080", "127.0.0.1:8080"},
		{"0.0.0.0:8081", "127.0.0.1:8081"},
		{":8081", "127.0.0.1:8081"},
		{"[::]:8081", "[::1]:8081"},
	} {
		value.Listen, value.AdminListen = pair[0], pair[1]
		if err := value.validate(); err == nil {
			t.Fatalf("overlapping listeners %q and %q were accepted", pair[0], pair[1])
		}
	}
	for _, pair := range [][2]string{
		{"0.0.0.0:8080", "127.0.0.1:8081"},
		{"192.0.2.10:8081", "127.0.0.1:8081"},
	} {
		value.Listen, value.AdminListen = pair[0], pair[1]
		if err := value.validate(); err != nil {
			t.Fatalf("distinct listeners %q and %q were rejected: %v", pair[0], pair[1], err)
		}
	}
}

func TestTrustedProxiesParsing(t *testing.T) {
	prefixes, err := ParseTrustedProxies([]string{"10.0.0.0/8", "192.0.2.7", "2001:db8::/32", "::ffff:198.51.100.1"})
	if err != nil {
		t.Fatal(err)
	}
	expected := []string{"10.0.0.0/8", "192.0.2.7/32", "2001:db8::/32", "198.51.100.1/32"}
	if len(prefixes) != len(expected) {
		t.Fatalf("unexpected prefixes: %v", prefixes)
	}
	for i, prefix := range prefixes {
		if prefix.String() != expected[i] {
			t.Fatalf("prefix %d = %s, want %s", i, prefix, expected[i])
		}
	}
	value := listenTestConfig(t)
	for _, invalid := range []string{"example.com", "10.0.0.0/33", ""} {
		value.TrustedProxies = []string{invalid}
		if err := value.validate(); err == nil {
			t.Fatalf("invalid trusted proxy %q was accepted", invalid)
		}
	}
}
