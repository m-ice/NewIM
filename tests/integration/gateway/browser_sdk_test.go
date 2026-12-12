//go:build integration

package gateway_test

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	protocol "github.com/m-ice/NewIM/core/protocol/go"
	"github.com/m-ice/NewIM/server/messagehttp"
	userstore "github.com/m-ice/NewIM/server/storage/user"
	"github.com/m-ice/NewIM/server/user"
)

// TestBrowserSDKFixture serves product API and WSS routes to a real browser.
// Its assets and credentials live only in the loopback integration harness.
func TestBrowserSDKFixture(t *testing.T) {
	origin := os.Getenv("NEWIM_WEB_FIXTURE_ORIGIN")
	if origin == "" {
		t.Skip("run through sdk/web/check.py gateway")
	}
	public, err := url.Parse(origin)
	must(t, err)
	if public.Scheme != "https" || public.Hostname() != "127.0.0.1" || public.Port() == "" || origin != "https://"+public.Host {
		t.Fatal("invalid browser test origin")
	}
	assets := os.Getenv("NEWIM_WEB_FIXTURE_ASSETS")
	if !filepath.IsAbs(assets) {
		t.Fatal("absolute browser fixture asset directory required")
	}
	f := openFixtureWithDSN(t, browserFixtureDSN(t))
	const senderID, room = "web_fixture_sender", "web_fixture_room"
	nativeAccount := os.Getenv("NEWIM_WEB_FIXTURE_NATIVE_ACCOUNT")
	receiverID := "web_fixture_receiver"
	if nativeAccount != "" {
		receiverID = nativeAccount
	}
	users, err := userstore.Open(f.ctx, userstore.Config{
		DSN: f.dsn, AllowLocalSocket: true, ProjectConversations: true, ProjectReadState: true,
	})
	must(t, err)
	t.Cleanup(users.Close)
	for _, account := range []string{senderID, receiverID} {
		_, err := users.Provision(f.ctx, account, user.Patch{})
		must(t, err)
	}
	sender := f.admit(senderID, "browser_sender", 8)
	receiver := f.admit(receiverID, "browser_receiver", 8)
	const nativeRoom, pagingRoom = "web_native_fixture_room", "web_fixture_paging_room"
	var nativeToken string
	var nativeExpires int64
	if nativeAccount != "" {
		native := f.admit(receiverID, "desktop_receiver", 8)
		nativeToken, nativeExpires = native.Token.RawToken(), native.Token.ExpiresAt().UnixMilli()
	}
	settings := f.webSettings()
	settings["NEWIM_GATEWAY_BROWSER_ORIGIN"] = origin
	settings["NEWIM_GROUP_HTTP"] = "1"
	settings["NEWIM_USER_PROFILE"] = "1"
	settings["NEWIM_FRIEND_HTTP"] = "1"
	settings["NEWIM_TLS_PRIVATE_MESSAGES"] = "1"
	settings["NEWIM_PRIVATE_MESSAGE_POLICY"] = "1"
	settings["NEWIM_CONVERSATION_PROJECTION"] = "1"
	settings["NEWIM_CONVERSATION_SYNC"] = "1"
	settings["NEWIM_CONVERSATION_READ_SYNC"] = "1"
	settings["NEWIM_CONVERSATION_ACCOUNT_SETTINGS"] = "1"
	settings["NEWIM_CONVERSATION_SYNC_KEYS_FILE"] = filepath.Join(t.TempDir(), "web-sync-keys.json")
	var key [32]byte
	rand.Read(key[:])
	keys, err := json.Marshal(map[string]any{"activeKeyId": "web", "keys": map[string]string{"web": hex.EncodeToString(key[:])}})
	must(t, err)
	must(t, os.WriteFile(settings["NEWIM_CONVERSATION_SYNC_KEYS_FILE"], keys, 0o600))
	gateway := f.gateway(settings)
	replacement := f.gateway(settings)
	var currentGateway atomic.Pointer[gatewayProcess]
	currentGateway.Store(gateway)
	transport := &http.Transport{TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: f.roots}}
	t.Cleanup(transport.CloseIdleConnections)
	client := &http.Client{Transport: transport, Timeout: ioDeadline,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	rooms := []string{room}
	if nativeToken != "" {
		rooms = append(rooms, nativeRoom)
	} else {
		rooms = append(rooms, pagingRoom)
	}
	for _, id := range rooms {
		group, err := json.Marshal(map[string]any{"groupId": id, "profile": map[string]string{"name": "Web fixture"},
			"joinMode": 2, "historyEnabled": true, "memberIds": []string{receiverID}})
		must(t, err)
		create, err := http.NewRequestWithContext(f.ctx, http.MethodPost, "https://"+gateway.address+"/api/v1/groups/create", bytes.NewReader(group))
		must(t, err)
		create.Header.Set("Authorization", "Bearer "+sender.Token.RawToken())
		create.Header.Set("Content-Type", "application/json")
		response, err := client.Do(create)
		must(t, err)
		response.Body.Close()
		if response.StatusCode != http.StatusOK {
			t.Fatalf("group fixture setup returned %d", response.StatusCode)
		}
	}

	proxy := httputil.NewSingleHostReverseProxy(&url.URL{Scheme: "https", Host: gateway.address})
	direct := proxy.Director
	proxy.Director = func(r *http.Request) {
		direct(r)
		r.URL.Host = currentGateway.Load().address
	}
	proxy.Transport = transport
	proxy.ErrorLog = log.New(io.Discard, "", 0)
	proxy.ModifyResponse = func(reply *http.Response) error {
		path := reply.Request.URL.Path
		if strings.HasPrefix(path, "/api/v1/browser/gateway/") {
			path = "browser socket"
		}
		fmt.Fprintf(os.Stderr, "Web fixture %s %d\n", path, reply.StatusCode)
		return nil
	}
	mux := http.NewServeMux()
	mux.Handle("GET /api/v1/", proxy)
	mux.Handle("POST /api/v1/", proxy)
	mux.Handle("PATCH /api/v1/conversations/{conversation}/settings", proxy)
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		index := filepath.Join(assets, "index.html")
		if info, err := os.Stat(index); err == nil && info.Mode().IsRegular() {
			http.ServeFile(w, r, index)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = io.WriteString(w, "<!doctype html><title>NewIM gateway fixture</title>")
	})
	serveAsset := func(w http.ResponseWriter, r *http.Request, name string) {
		if !fs.ValidPath(name) {
			http.NotFound(w, r)
			return
		}
		switch filepath.Ext(name) {
		case ".wasm":
			w.Header().Set("Content-Type", "application/wasm")
		case ".js", ".mjs":
			w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
		case ".css":
			w.Header().Set("Content-Type", "text/css; charset=utf-8")
		case ".svg":
			w.Header().Set("Content-Type", "image/svg+xml")
		default:
			http.NotFound(w, r)
			return
		}
		http.ServeFile(w, r, filepath.Join(assets, filepath.FromSlash(name)))
	}
	mux.HandleFunc("GET /{asset...}", func(w http.ResponseWriter, r *http.Request) {
		serveAsset(w, r, r.PathValue("asset"))
	})
	mux.HandleFunc("GET /stall/{asset}", func(w http.ResponseWriter, r *http.Request) {
		serveAsset(w, r, r.PathValue("asset"))
	})
	mux.HandleFunc("GET /stall/newim_web.wasm", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/wasm")
		_, _ = io.WriteString(w, "\x00asm\x01\x00\x00\x00")
		_ = http.NewResponseController(w).Flush()
		<-r.Context().Done()
	})
	var restarting atomic.Bool
	mux.HandleFunc("POST /fixture/restart-gateway", func(w http.ResponseWriter, r *http.Request) {
		if r.Host != public.Host || r.Header.Get("Origin") != origin {
			http.NotFound(w, r)
			return
		}
		if !restarting.CompareAndSwap(false, true) {
			http.Error(w, "fixture gateway already replaced", http.StatusConflict)
			return
		}
		gateway.kill()
		select {
		case <-gateway.done:
		default:
			http.Error(w, "fixture gateway still running", http.StatusInternalServerError)
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), ioDeadline)
		defer cancel()
		if err := sendCutoverGap(ctx, client, replacement.address, sender.Token.RawToken(), room); err != nil {
			http.Error(w, "fixture gateway gap write failed", http.StatusInternalServerError)
			return
		}
		currentGateway.Store(replacement)
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("POST /fixture/revoke", func(w http.ResponseWriter, r *http.Request) {
		if r.Host != public.Host || r.Header.Get("Origin") != origin {
			http.NotFound(w, r)
			return
		}
		if _, err := f.auth.RevokeSession(r.Context(), receiver.Binding); err != nil {
			http.Error(w, "fixture revoke failed", http.StatusInternalServerError)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	must(t, err)
	server := http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != public.Host {
			http.NotFound(w, r)
			return
		}
		if r.URL.Path == "/api/v1/browser/gateway-grant" && r.Referer() != "" {
			http.Error(w, "grant request included a referrer", http.StatusBadRequest)
			return
		}
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; worker-src 'self'; connect-src 'self' wss://"+public.Host)
		mux.ServeHTTP(w, r)
	}), TLSConfig: &tls.Config{MinVersion: tls.VersionTLS12}, ErrorLog: log.New(io.Discard, "", 0)}
	done := make(chan error, 1)
	go func() { done <- server.ServeTLS(listener, f.certFile, f.keyFile) }()
	t.Cleanup(func() {
		_ = server.Close()
		if err := <-done; !errors.Is(err, http.ErrServerClosed) {
			t.Errorf("browser fixture server: %v", err)
		}
	})
	cert, err := os.ReadFile(f.certFile)
	must(t, err)
	block, _ := pem.Decode(cert)
	parsed, err := x509.ParseCertificate(block.Bytes)
	must(t, err)
	spki := sha256.Sum256(parsed.RawSubjectPublicKeyInfo)
	credential := func(account, token string, expiry int64) map[string]any {
		return map[string]any{"account": account, "bearer": token, "expiresAtMs": expiry}
	}
	details := map[string]any{
		"port": listener.Addr().(*net.TCPAddr).Port, "spki": base64.StdEncoding.EncodeToString(spki[:]), "room": room,
		"gatewayRestart": true,
		"sender":         credential(senderID, sender.Token.RawToken(), sender.Token.ExpiresAt().UnixMilli()),
		"receiver":       credential(receiverID, receiver.Token.RawToken(), receiver.Token.ExpiresAt().UnixMilli()),
	}
	if nativeToken != "" {
		details["nativeRoom"] = nativeRoom
	} else {
		details["pagingRoom"] = pagingRoom
	}
	must(t, json.NewEncoder(os.Stdout).Encode(details))
	input := bufio.NewScanner(os.Stdin)
	if nativeToken != "" {
		f.serveBrowserNativePeer(input, currentGateway.Load, client, nativeToken, nativeExpires, nativeRoom)
		return
	}
	if !input.Scan() || input.Text() != "QUIT" {
		t.Fatal("browser fixture did not finish")
	}
}

func browserFixtureDSN(t *testing.T) string {
	t.Helper()
	socket := os.Getenv("NEWIM_WEB_FIXTURE_PG_SOCKET")
	if socket == "" {
		return gatewayDSN
	}
	if !filepath.IsAbs(socket) || strings.Contains(socket, ",") {
		t.Fatal("absolute browser fixture PostgreSQL socket directory required")
	}
	dir, err := os.Lstat(socket)
	must(t, err)
	if !dir.IsDir() || dir.Mode().Perm() != 0o700 {
		t.Fatal("private browser fixture PostgreSQL socket directory required")
	}
	file, err := os.Lstat(filepath.Join(socket, ".s.PGSQL.5432"))
	must(t, err)
	if file.Mode()&os.ModeSocket == 0 || file.Mode().Perm() != 0o700 {
		t.Fatal("private browser fixture PostgreSQL socket required")
	}
	dsn := url.URL{
		Scheme: "postgresql", User: url.User("newim_test"), Path: "/newim_test",
		RawQuery: url.Values{"host": {socket}, "port": {"5432"}, "sslmode": {"disable"}}.Encode(),
	}
	return dsn.String()
}

func sendCutoverGap(ctx context.Context, client *http.Client, address, bearer, room string) error {
	const clientID = "browser_gateway_gap"
	wire, err := protocol.EncodeSend(protocol.Send{
		ProtocolVersion: 1, ClientMsgID: clientID, ConversationID: room,
		Version: 1, Type: "text", Payload: json.RawMessage(`{"text":"committed before gateway cutover"}`),
	})
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://"+address+messagehttp.Route, bytes.NewReader(wire))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+bearer)
	req.Header.Set("Content-Type", "application/json")
	response, err := client.Do(req)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return errors.New("fixture gateway gap send did not succeed")
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, 4096))
	if err != nil {
		return err
	}
	frame, err := protocol.DecodeServerFrame(body)
	if err != nil || frame.Ack == nil || frame.Ack.ClientMsgID != clientID ||
		frame.Ack.ConversationID != room || frame.Ack.ConversationSeq != "5" {
		return errors.New("fixture gateway gap send did not return sequence 5")
	}
	return nil
}
