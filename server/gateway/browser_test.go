package gateway

import (
	"bytes"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/m-ice/NewIM/server/auth/session"
)

func browserKeyFile(t *testing.T, name string, value byte) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(path, bytes.Repeat([]byte{value}, 32), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestBrowserGatewayOrigin(t *testing.T) {
	for _, origin := range []string{"https://chat.example", "https://127.0.0.1:8443", "https://[::1]:8443"} {
		t.Run(origin, func(t *testing.T) {
			host, ok := originHost(origin)
			if !ok {
				t.Fatal("configured browser origin rejected")
			}
			browser := &BrowserConfig{host: host, origin: origin}
			req := httptest.NewRequest(http.MethodPost, origin+BrowserGrantRoute, nil)
			req.Header.Set("Origin", origin)
			if !browser.accepts(req) {
				t.Fatal("expected a single exact Origin over HTTPS")
			}
			req.Header.Add("Origin", origin)
			if browser.accepts(req) {
				t.Fatal("duplicate Origin accepted")
			}
			req.Header.Set("Origin", origin)
			req.Host = "other.example"
			if browser.accepts(req) {
				t.Fatal("different Host accepted")
			}
		})
	}
	for _, origin := range []string{
		"http://chat.example", "https://chat.example:443", "https://chat.example:0",
		"https://chat.example:08443", "https://chat.example:", "https://Chat.example",
		"https://user@chat.example", "https://chat.example/", "https://chat.example?",
		"https://chat.example#frag", "https://*.example", "https://[example]",
	} {
		if _, ok := originHost(origin); ok {
			t.Errorf("invalid origin accepted: %s", origin)
		}
	}
}

func TestBrowserGrantBoundToOriginAndPath(t *testing.T) {
	current := browserKeyFile(t, "gateway.key", 1)
	next := browserKeyFile(t, "gateway-next.key", 2)
	const origin = "https://chat.example"
	load := func(origin, active, previous string) *BrowserConfig {
		t.Helper()
		cfg, err := LoadBrowserConfig(origin, active, previous)
		if err != nil {
			t.Fatal(err)
		}
		return cfg
	}
	first := load(origin, current, "")
	rotated := load(origin, next, current)
	removed := load(origin, next, "")
	other := load("https://other.example", next, current)
	now := time.Now().Truncate(time.Millisecond)
	expiry := now.Add(15 * time.Second)
	pathID := strings.Repeat("a", 32)
	token := strings.Repeat("t", session.RawTokenLen)
	grant := first.seal(pathID, token, expiry)
	for _, variant := range []struct {
		config *BrowserConfig
		id     string
		ok     bool
	}{
		{first, pathID, true},
		{rotated, pathID, true},
		{removed, pathID, false},
		{other, pathID, false},
		{rotated, strings.Repeat("b", 32), false},
	} {
		raw, deadline, ok := variant.config.open(variant.id, grant)
		if ok != variant.ok || (ok && (raw != token || !expiry.Equal(deadline))) {
			t.Fatal("browser grant validation failed")
		}
	}
	if _, _, ok := rotated.open(pathID, grant[:len(grant)-1]); ok {
		t.Fatal("truncated browser grant accepted")
	}
	if got := fmt.Sprintf("%#v", rotated); got != "BROWSER_GATEWAY_CONFIG_REDACTED" {
		t.Fatal("browser gateway configuration formatting was not redacted")
	}
	if err := os.Chmod(current, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadBrowserConfig(origin, current, ""); err == nil {
		t.Fatal("nonprivate browser key file accepted")
	}
}
