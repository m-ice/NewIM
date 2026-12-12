//go:build integration

package gateway_test

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/json"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/jackc/pgx/v5"
	auth "github.com/m-ice/NewIM/server/auth/session"
	gatewayapi "github.com/m-ice/NewIM/server/gateway"
)

const webOrigin = "https://chat.newim.test"

type webGrant struct {
	path   string
	cookie *http.Cookie
}

func (f *fixture) webSettings() map[string]string {
	f.t.Helper()
	path := filepath.Join(f.t.TempDir(), "browser.key")
	var key [32]byte
	rand.Read(key[:])
	must(f.t, os.WriteFile(path, key[:], 0o600))
	return map[string]string{
		"NEWIM_GATEWAY_BROWSER":                    "1",
		"NEWIM_GATEWAY_BROWSER_ORIGIN":             webOrigin,
		"NEWIM_GATEWAY_BROWSER_KEY_FILE":           path,
		"NEWIM_GATEWAY_DEVICE_ATTEMPTS_PER_MINUTE": "32",
	}
}

func (f *fixture) webClient(server *gatewayProcess) *http.Client {
	// Both local gateways serve the same public Host. The test dials the
	// selected loopback TLS listener without changing the request origin.
	transport := &http.Transport{
		TLSClientConfig: &tls.Config{
			RootCAs: f.roots, MinVersion: tls.VersionTLS12,
			ServerName: "127.0.0.1", NextProtos: []string{"http/1.1"},
		},
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, server.address)
		},
	}
	f.t.Cleanup(transport.CloseIdleConnections)
	return &http.Client{Transport: transport, Timeout: ioDeadline}
}

func (f *fixture) requestGrant(client *http.Client, method, origin, raw string, status int) webGrant {
	f.t.Helper()
	request, err := http.NewRequestWithContext(f.ctx, method, webOrigin+gatewayapi.BrowserGrantRoute, nil)
	must(f.t, err)
	if origin != "" {
		request.Header.Set("Origin", origin)
	}
	if raw != "" {
		request.Header.Set("Authorization", "Bearer "+raw)
	}
	response, err := client.Do(request)
	must(f.t, err)
	defer response.Body.Close()
	if response.StatusCode != status {
		f.t.Fatalf("browser grant status %d, want %d", response.StatusCode, status)
	}
	if response.Header.Get("Cache-Control") != "no-store" {
		f.t.Fatal("grant response cacheable")
	}
	if status != http.StatusCreated {
		if len(response.Cookies()) != 0 {
			f.t.Fatal("rejected grant request set a cookie")
		}
		return webGrant{}
	}
	if response.TLS == nil || len(response.TLS.VerifiedChains) == 0 {
		f.t.Fatal("browser grant was not served over verified TLS")
	}
	var body struct {
		Path string `json:"path"`
	}
	must(f.t, json.NewDecoder(response.Body).Decode(&body))
	cookies := response.Cookies()
	if len(cookies) != 1 {
		f.t.Fatal("expected one browser grant cookie")
	}
	cookie := cookies[0]
	if !strings.HasPrefix(body.Path, "/api/v1/browser/gateway/") ||
		cookie.Name != "__Secure-newim-ws" || cookie.Path != body.Path || cookie.Domain != "" ||
		!cookie.HttpOnly || !cookie.Secure || cookie.SameSite != http.SameSiteStrictMode ||
		cookie.MaxAge < 1 || cookie.MaxAge > 30 || cookie.Value == "" || strings.Contains(cookie.Value, raw) {
		f.t.Fatal("browser grant cookie scope or lifetime is invalid")
	}
	return webGrant{path: body.Path, cookie: cookie}
}

func dialBrowser(ctx context.Context, client *http.Client, grant webGrant, origin string) dialResult {
	headers := make(http.Header)
	if origin != "" {
		headers.Set("Origin", origin)
	}
	if grant.cookie != nil {
		headers.Set("Cookie", grant.cookie.Name+"="+grant.cookie.Value)
	}
	ctx, cancel := context.WithTimeout(ctx, ioDeadline)
	defer cancel()
	target := "wss://" + strings.TrimPrefix(webOrigin, "https://") + grant.path
	conn, response, err := websocket.Dial(ctx, target, &websocket.DialOptions{
		HTTPClient: client, HTTPHeader: headers, Subprotocols: []string{gatewaySubprotocol},
	})
	if response != nil && response.Body != nil && err != nil {
		_ = response.Body.Close()
	}
	return dialResult{conn: conn, response: response, err: err}
}

func testBrowserGrant(t *testing.T) {
	f := openFixture(t)
	const (
		receiver = "browser_gateway_receiver"
		sender   = "browser_gateway_sender"
		room     = "browser_gateway_room"
	)
	browser := f.admit(receiver, "browser_device", 8)
	senderSession := f.admit(sender, "sender_device", 8)
	f.conversation(room, receiver, sender)
	f.persist(nil, room, sender, "browser_gateway_first", "browser gateway first")
	raw := browser.Token.RawToken()

	native := f.gateway(nil)
	settings := f.webSettings()
	one, two := f.gateway(settings), f.gateway(settings)
	first, second := f.webClient(one), f.webClient(two)
	f.requestGrant(f.webClient(native), http.MethodPost, webOrigin, raw, http.StatusNotFound)
	f.requestGrant(first, http.MethodGet, webOrigin, raw, http.StatusMethodNotAllowed)
	f.requestGrant(first, http.MethodPost, "", raw, http.StatusBadRequest)
	f.requestGrant(first, http.MethodPost, "https://other.newim.test", raw, http.StatusBadRequest)
	f.requestGrant(first, http.MethodPost, webOrigin, "", http.StatusUnauthorized)

	grant := f.requestGrant(first, http.MethodPost, webOrigin, raw, http.StatusCreated)
	dialBrowser(f.ctx, first, webGrant{path: grant.path}, webOrigin).rejected(t, http.StatusUnauthorized)
	dialBrowser(f.ctx, first, grant, "https://other.newim.test").rejected(t, http.StatusBadRequest)
	dialBrowser(f.ctx, first, webGrant{path: gatewayRoute}, webOrigin).rejected(t, http.StatusBadRequest)

	start := make(chan struct{})
	replies := make(chan dialResult, 2)
	for _, client := range []*http.Client{first, second} {
		go func() {
			<-start
			replies <- dialBrowser(f.ctx, client, grant, webOrigin)
		}()
	}
	close(start)
	var winner *websocket.Conn
	var duplicates int
	for range 2 {
		outcome := <-replies
		if outcome.conn != nil {
			t.Cleanup(func() { _ = outcome.conn.CloseNow() })
			if winner != nil {
				t.Fatal("browser grant admitted two connections")
			}
			winner = outcome.connected(t)
		} else {
			outcome.rejected(t, http.StatusConflict)
			duplicates++
		}
	}
	if winner == nil || duplicates != 1 {
		t.Fatal("expected one successful upgrade and one duplicate")
	}
	var count int
	must(t, f.db.QueryRow(f.ctx, "SELECT count(*) FROM newim.im_gateway_handshakes WHERE token_id=$1",
		browser.Token.TokenID()).Scan(&count))
	if count != 1 {
		t.Fatalf("expected one browser reservation, got %d", count)
	}
	writeSubscription(t, winner, room, 0)
	expectMessage(t, readFrame(winner), room, "browser_gateway_first", sender, "browser gateway first", 1)
	must(t, winner.CloseNow())

	nativeConn := f.dial(one, gatewayRoute, senderSession.Token.RawToken(), nil, "").connected(t)
	writeSubscription(t, nativeConn, room, 1)
	f.persist(nil, room, sender, "browser_gateway_second", "browser gateway second")
	fresh := f.requestGrant(second, http.MethodPost, webOrigin, raw, http.StatusCreated)
	reopened := dialBrowser(f.ctx, first, fresh, webOrigin).connected(t)
	t.Cleanup(func() { _ = reopened.CloseNow() })
	writeSubscription(t, reopened, room, 1)
	expectMessage(t, readFrame(reopened), room, "browser_gateway_second", sender, "browser gateway second", 2)
	expectMessage(t, readFrame(nativeConn), room, "browser_gateway_second", sender, "browser gateway second", 2)
	pending := f.requestGrant(second, http.MethodPost, webOrigin, raw, http.StatusCreated)
	_, err := f.auth.RevokeSession(f.ctx, browser.Binding)
	must(t, err)
	dialBrowser(f.ctx, second, pending, webOrigin).rejected(t, http.StatusUnauthorized)
	f.requestGrant(second, http.MethodPost, webOrigin, raw, http.StatusUnauthorized)
	expectClose(t, reopened, websocket.StatusPolicyViolation, "session_revoked")
	f.persist(nil, room, sender, "browser_gateway_native", "native gateway after browser logout")
	expectMessage(t, readFrame(nativeConn), room, "browser_gateway_native", sender, "native gateway after browser logout", 3)

	one.requireRedacted(t, raw, grant.cookie.Value, fresh.cookie.Value, pending.cookie.Value, grant.path, fresh.path, pending.path)
	two.requireRedacted(t, raw, grant.cookie.Value, fresh.cookie.Value, pending.cookie.Value, grant.path, fresh.path, pending.path)
}

func testBrowserGrantAtMinimumLimit(t *testing.T) {
	f := openFixture(t)
	receiver := f.admit("browser_gateway_limited", "browser_device", 8)
	settings := f.webSettings()
	settings["NEWIM_GATEWAY_IP_ATTEMPTS_PER_MINUTE"] = "1"
	settings["NEWIM_GATEWAY_DEVICE_ATTEMPTS_PER_MINUTE"] = "1"
	server := f.gateway(settings)
	client := f.webClient(server)

	var before, after time.Time
	must(t, f.db.QueryRow(f.ctx, "SELECT clock_timestamp()").Scan(&before))
	grant := f.requestGrant(client, http.MethodPost, webOrigin, receiver.Token.RawToken(), http.StatusCreated)
	must(t, f.db.QueryRow(f.ctx, "SELECT clock_timestamp()").Scan(&after))
	if grant.cookie.Expires.Before(before.Add(29*time.Second)) ||
		grant.cookie.Expires.After(after.Add(30*time.Second)) {
		t.Fatal("browser grant expiry is outside the PostgreSQL issuance window")
	}
	conn := dialBrowser(f.ctx, client, grant, webOrigin).connected(t)
	must(t, conn.CloseNow())
}

func testBrowserGrantExpiryWhileWaiting(t *testing.T) {
	f := openFixture(t)
	admitted := f.admit("browser_grant_expiry", "browser_device", 8)
	bearer, err := f.auth.AuthenticateBearer(f.ctx, admitted.Token.RawToken())
	must(t, err)
	locked, err := f.db.Begin(f.ctx)
	must(t, err)
	defer func() { _ = locked.Rollback(f.ctx) }()
	var fixtureID [16]byte
	rand.Read(fixtureID[:])
	hash := sha256.Sum256(fixtureID[:])
	// The production transaction uses a one-second lock timeout.
	expiry := time.Now().Add(700 * time.Millisecond).Truncate(time.Millisecond)
	_, err = locked.Exec(f.ctx, `INSERT INTO newim.im_gateway_handshakes(token_id, nonce_hash, expires_at)
		VALUES($1, $2, $3)`, bearer.TokenID(), hash[:], expiry)
	must(t, err)
	type result struct {
		reserved bool
		code     auth.Code
	}
	finished := make(chan result, 1)
	go func() {
		reserved, err := f.repo.ReserveBrowserGatewayGrant(f.ctx, bearer, hash, expiry)
		finished <- result{reserved: reserved, code: auth.ErrorCode(err)}
	}()
	waitForBrowserReservation(t, f, locked, expiry)
	time.Sleep(time.Until(expiry) + 25*time.Millisecond)
	must(t, locked.Rollback(f.ctx))
	select {
	case outcome := <-finished:
		if outcome.reserved || outcome.code != auth.AuthTokenExpired {
			t.Fatalf("expected expired reservation, got %v", outcome.code)
		}
	case <-time.After(ioDeadline):
		t.Fatal("browser grant reservation did not finish")
	}
	var rows int
	must(t, f.db.QueryRow(f.ctx, "SELECT count(*) FROM newim.im_gateway_handshakes WHERE token_id=$1 AND nonce_hash=$2",
		bearer.TokenID(), hash[:]).Scan(&rows))
	if rows != 0 {
		t.Fatal("expired browser grant consumed a durable reservation")
	}
}

func waitForBrowserReservation(t *testing.T, f *fixture, blocker pgx.Tx, expiry time.Time) {
	t.Helper()
	for time.Now().Before(expiry) {
		var waiting bool
		must(t, blocker.QueryRow(f.ctx, `SELECT EXISTS (
			SELECT 1 FROM pg_stat_activity
			WHERE application_name='newim-gateway-fixture'
			  AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
		)`).Scan(&waiting))
		if waiting {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("browser grant reservation did not wait behind the held unique key")
}
