// Command sessionfixture exposes a loopback TLS fixture for the ArkTS host check.
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"time"

	"github.com/coder/websocket"
	protocol "github.com/m-ice/NewIM/core/protocol/go"
	"github.com/m-ice/NewIM/server/push"
)

const (
	account = "fixture_account"
	room    = "fixture_room"
	bearer  = "Bearer synthetic-session-fixture"
)

var inbound = protocol.Message{
	ProtocolVersion: 1, Version: 1, ClientMsgID: "incoming", ServerMsgID: "fixture_1",
	ConversationID: room, ConversationSeq: "1", SenderID: "fixture_peer", Type: "text",
	ServerTime: "1700000000001", Payload: json.RawMessage(`{"text":"测试消息"}`),
}

func main() {
	if len(os.Args) == 3 {
		if err := deviceHelper(os.Args[1], os.Args[2]); err != nil {
			os.Exit(1)
		}
		return
	}
	if len(os.Args) != 1 {
		os.Exit(2)
	}

	frame, err := protocol.EncodeServerFrame(protocol.ServerFrame{Message: &inbound})
	if err != nil {
		panic(err)
	}
	var registration registrationFixture
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS == nil || r.Header.Get("Authorization") != bearer {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		switch r.URL.Path {
		case "/api/v1/users/me":
			_, _ = io.WriteString(w, `{"version":1,"profile":{"userId":"`+account+`"}}`)
		case "/api/v1/sync/bootstrap":
			_, _ = io.WriteString(w, `{"items":[{"kind":"upsert","conversationId":"`+room+
				`","revision":"1","latestConversationSeq":"0"},
				{"kind":"upsert","conversationId":"fixture_room_pinned","revision":"2","latestConversationSeq":"0",
				"settings":{"settingsVersion":"1","pinned":true,"muted":false,"draft":"","clearThroughSeq":"0","deleted":false}}],
				"nextCursor":"fixture_bootstrap","hasMore":false}`)
		case "/api/v1/sync/delta":
			_, _ = io.WriteString(w, `{"items":[],"nextCursor":"fixture_delta","hasMore":false}`)
		case "/api/v1/gateway":
			gateway(w, r, frame)
		case "/api/v1/sync/messages":
			history(w, r, frame)
		case "/api/v1/messages":
			send(w, r)
		case push.RegistrationRoute:
			registration.handle(w, r)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	certificates, root := testCertificates()
	server.TLS = &tls.Config{MinVersion: tls.VersionTLS12, Certificates: []tls.Certificate{certificates}}
	server.StartTLS()
	defer server.Close()
	settings := struct {
		Origin string `json:"origin"`
		PEM    string `json:"pem"`
	}{server.URL, string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: root}))}
	if err := json.NewEncoder(os.Stdout).Encode(settings); err != nil {
		panic(err)
	}
	_, _ = io.Copy(io.Discard, os.Stdin)
}

func deviceHelper(action, argument string) error {
	switch action {
	case "certificates":
		chain, root := testCertificates()
		cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: chain.Certificate[0]})
		key, err := x509.MarshalPKCS8PrivateKey(chain.PrivateKey)
		if err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(argument, "tls.key"), pem.EncodeToMemory(&pem.Block{
			Type: "PRIVATE KEY", Bytes: key,
		}), 0o600); err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(argument, "tls.pem"), cert, 0o600); err != nil {
			return err
		}
		return pem.Encode(os.Stdout, &pem.Block{Type: "CERTIFICATE", Bytes: root})
	case "relay":
		port, err := strconv.Atoi(argument)
		if err != nil || port < 1 || port > 65535 {
			return errors.New("invalid relay port")
		}
		conn, err := net.DialTimeout("tcp4", net.JoinHostPort("127.0.0.1", argument), 3*time.Second)
		if err != nil {
			return err
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(120 * time.Second))
		go func() {
			_, _ = io.Copy(conn, os.Stdin)
			_ = conn.(*net.TCPConn).CloseWrite()
		}()
		_, err = io.Copy(os.Stdout, conn)
		return err
	default:
		return errors.New("unknown test helper action")
	}
}

type registrationFixture struct {
	mu      sync.Mutex
	token   string
	version int64
}

func (f *registrationFixture) handle(w http.ResponseWriter, r *http.Request) {
	var input struct {
		Provider push.Channel `json:"provider"`
		Token    string       `json:"token"`
		Version  string       `json:"version"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&input) != nil || input.Provider != push.PushKit {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	switch r.Method {
	case http.MethodPut:
		if input.Version != "" || !push.ValidToken(input.Provider, []byte(input.Token)) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if f.token != input.Token {
			f.token = input.Token
			f.version++
			if input.Token == "fixture_rotated_token" && f.version == 2 {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
		}
		_ = json.NewEncoder(w).Encode(struct {
			Version int64 `json:"version,string"`
		}{f.version})
	case http.MethodDelete:
		if input.Token != "" || input.Version != strconv.FormatInt(f.version, 10) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		f.token = ""
		w.WriteHeader(http.StatusNoContent)
	default:
		w.WriteHeader(http.StatusMethodNotAllowed)
	}
}

func testCertificates() (tls.Certificate, []byte) {
	rootKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		panic(err)
	}
	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		panic(err)
	}
	now := time.Now()
	root := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "NewIM session fixture"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), IsCA: true,
		BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	leaf := &x509.Certificate{
		SerialNumber: big.NewInt(2), NotBefore: root.NotBefore, NotAfter: root.NotAfter,
		IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)}, KeyUsage: x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	rootDER, err := x509.CreateCertificate(rand.Reader, root, root, &rootKey.PublicKey, rootKey)
	if err != nil {
		panic(err)
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leaf, root, &leafKey.PublicKey, rootKey)
	if err != nil {
		panic(err)
	}
	return tls.Certificate{Certificate: [][]byte{leafDER, rootDER}, PrivateKey: leafKey}, rootDER
}

func gateway(w http.ResponseWriter, r *http.Request, frame []byte) {
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{"newim.v1"}})
	if err != nil {
		return
	}
	defer conn.CloseNow()
	kind, data, err := conn.Read(r.Context())
	var subscription struct {
		ConversationID string `json:"conversationId"`
		After          string `json:"afterSeq"`
	}
	if err != nil || kind != websocket.MessageText || json.Unmarshal(data, &subscription) != nil ||
		subscription.ConversationID != room || conn.Subprotocol() != "newim.v1" {
		_ = conn.Close(websocket.StatusPolicyViolation, "invalid subscription")
		return
	}
	if subscription.After == "0" {
		if err := conn.Write(r.Context(), websocket.MessageText, frame); err != nil {
			return
		}
	}
	<-conn.CloseRead(r.Context()).Done()
}

func history(w http.ResponseWriter, r *http.Request, frame []byte) {
	var request struct {
		After string `json:"afterSeq"`
	}
	if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	after, err := strconv.ParseUint(request.After, 10, 64)
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	if after == 0 {
		_, _ = io.WriteString(w, `{"historyAfterSeq":"0","latestSeq":"1","nextAfterSeq":"1","hasNext":false,"items":[`+string(frame)+`]}`)
		return
	}
	_, _ = io.WriteString(w, `{"historyAfterSeq":"0","latestSeq":"`+request.After+`","nextAfterSeq":null,"hasNext":false,"items":[]}`)
}

func send(w http.ResponseWriter, r *http.Request) {
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, protocol.MaxFrameBytes))
	request, decodeErr := protocol.DecodeSend(data)
	if errors.Join(err, decodeErr) != nil || request.ConversationID != room {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	body, err := protocol.EncodeServerFrame(protocol.ServerFrame{Ack: &protocol.Ack{
		ClientMsgID: request.ClientMsgID, ConversationID: room, SenderID: account,
		ServerMsgID: "fixture_2", ConversationSeq: "2", ServerTime: "1700000000002",
	}})
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		return
	}
	_, _ = w.Write(body)
}
