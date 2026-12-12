//go:build integration

package gateway_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/coder/websocket"
)

// Serve the desktop SDK reference host through the same gateway as the browser.
// Only the local test runner can issue commands on stdin.
func (f *fixture) serveBrowserNativePeer(input *bufio.Scanner, gateway func() *gatewayProcess, client *http.Client, token string, expiry int64, room string) {
	t := f.t
	settingsPath := "/api/v1/conversations/" + room + "/settings"
	input.Buffer(make([]byte, 4096), 2*1024*1024+4096)
	var socket *websocket.Conn
	defer func() {
		if socket != nil {
			_ = socket.CloseNow()
		}
	}()
	reply := func(line string) {
		_, err := fmt.Fprintln(os.Stdout, line)
		must(t, err)
	}
	request := func(method, path string, body []byte) (int, []byte) {
		route, err := url.ParseRequestURI(path)
		if err != nil || !strings.HasPrefix(path, "/api/v1/") || route.Path != path || route.RawQuery != "" {
			t.Fatal("invalid desktop fixture API path")
		}
		req, err := http.NewRequestWithContext(f.ctx, method, "https://"+gateway().address+path, bytes.NewReader(body))
		must(t, err)
		req.Header.Set("Authorization", "Bearer "+token)
		if method == http.MethodPost || method == http.MethodPatch {
			req.Header.Set("Content-Type", "application/json")
		}
		response, err := client.Do(req)
		must(t, err)
		defer response.Body.Close()
		if response.TLS == nil || len(response.TLS.VerifiedChains) == 0 {
			t.Fatal("desktop fixture API did not use verified TLS")
		}
		const limit = 1 << 20
		data, err := io.ReadAll(io.LimitReader(response.Body, limit+1))
		must(t, err)
		if len(data) > limit {
			t.Fatal("oversized desktop fixture API response")
		}
		return response.StatusCode, data
	}
	for input.Scan() {
		fields := strings.Split(input.Text(), "\t")
		switch {
		case len(fields) == 2 && fields[0] == "NATIVE_CREDENTIAL" && fields[1] == "phone":
			status, body := request(http.MethodGet, "/api/v1/users/me", nil)
			var account struct {
				Version int
				Profile struct{ UserID string }
			}
			must(t, json.Unmarshal(body, &account))
			ttl := expiry - time.Now().UnixMilli()
			if status != http.StatusOK || account.Version != 1 || account.Profile.UserID == "" || ttl <= 0 {
				t.Fatal("desktop fixture account confirmation failed")
			}
			reply(fmt.Sprintf("CREDENTIAL\t%s\t%d", account.Profile.UserID, ttl))
		case len(fields) == 5 && fields[0] == "HTTP" && fields[1] == "phone":
			method, path := fields[2], fields[3]
			if method != http.MethodPost && (path != settingsPath || (method != http.MethodGet && method != http.MethodPatch)) {
				t.Fatal("invalid desktop fixture API method")
			}
			body, err := hex.DecodeString(fields[4])
			must(t, err)
			if method == http.MethodGet && len(body) != 0 {
				t.Fatal("desktop fixture GET carried a request body")
			}
			status, data := request(method, path, body)
			reply(fmt.Sprintf("HTTP\t%d\t%s", status, hex.EncodeToString(data)))
		case len(fields) == 2 && fields[0] == "SOCKET" && fields[1] == "phone" && socket == nil:
			socket = f.dial(gateway(), gatewayRoute, token, nil, "").connected(t)
			reply("SOCKET\t101\t" + socket.Subprotocol())
		case fields[0] == "SUBSCRIBE" && len(fields) == 2 && socket != nil:
			payload, err := hex.DecodeString(fields[1])
			must(t, err)
			ctx, cancel := context.WithTimeout(f.ctx, ioDeadline)
			err = socket.Write(ctx, websocket.MessageText, payload)
			cancel()
			must(t, err)
			reply("SUBSCRIBED")
		case fields[0] == "CLOSE" && len(fields) == 1 && socket != nil:
			must(t, socket.CloseNow())
			socket = nil
			reply("CLOSE_OK")
		case fields[0] == "QUIT" && len(fields) == 1:
			return
		default:
			t.Fatal("invalid desktop fixture command")
		}
	}
	t.Fatal("desktop fixture input closed before shutdown")
}
