//go:build integration

package conversationsynchttp_test

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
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
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"
)

const iosRevocationTrigger = "ios_session_rotate"

func TestIOSGatewayBridge(t *testing.T) {
	if os.Getenv("NEWIM_IOS_FIXTURE_CHANNEL") != "stdio" {
		t.Skip("requires the iOS simulator fixture's private pipe")
	}
	f, _, pushKeys := pushFixture(t)
	ca := iosFixtureCertificates(t, f)
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Minute)
	defer cancel()
	f.ctx = ctx

	gateway := f.syncGateway(writeKeys(t, "ios", "ios"), map[string]string{
		"NEWIM_USER_PROFILE": "1", "NEWIM_CONVERSATION_READ_SYNC": "1",
		"NEWIM_CONVERSATION_ACCOUNT_SETTINGS": "1", "NEWIM_PUSH_REGISTRATION_HTTP": "1",
		"NEWIM_PUSH_KEYS_FILE": pushKeys, "NEWIM_GATEWAY_PUSH_PRESENCE": "1",
		"NEWIM_FRIEND_HTTP": "1",
	})
	server := f.server("1", map[string]string{
		"NEWIM_AUTH_ISSUER_TTL_SECONDS": "600", "NEWIM_CONVERSATION_READ_SYNC": "1",
	})
	provision(t, f, server, bridgeAccount)
	provision(t, f, server, bridgePeer)
	phone := admitConnectionDevice(t, f, server, bridgeAccount, "ios_phone", "ios")
	renewal := issueConnectionToken(t, f, server, phone)
	peer := admitConnectionDevice(t, f, server, bridgePeer, "peer_phone", "ios")
	createGroup(t, f, gateway, phone.Token, bridgeRoom, []string{bridgePeer}, true)
	seedFlutterFriendApplication(t, f, gateway, peer.Token)
	send(t, f, gateway, peer.Token, bridgeRoom, "ios_initial", "persisted before connecting")
	directory := readPage(t, f, gateway, bootstrapPath, phone.Token, map[string]int{"limit": 10})
	if len(directory.Items) != 1 || directory.Items[0].ConversationID != bridgeRoom {
		t.Fatal("fixture directory does not contain the seeded conversation")
	}

	port := iosRotationProxy(t, f, gateway.url)
	// This private subprocess pipe supplies ephemeral fixture credentials to the simulator.
	mustBridgeWrite(t, string(encode(t, map[string]any{
		"port": port, "root": ca, "account": bridgeAccount, "room": bridgeRoom,
		"initial": phone.Token, "renewal": renewal.Token, "peer": peer.Token,
		"expires": phone.ExpiresAt.Unix(),
	})))

	done := make(chan error, 1)
	go func() { done <- revokeOnIOSPeerCommit(ctx, f, server, phone.Token) }()
	scanner := bufio.NewScanner(os.Stdin)
	if !scanner.Scan() || scanner.Text() != "DONE" {
		cancel()
		<-done
		t.Fatal("iOS simulator fixture ended before validation")
	}
	must(t, <-done)
	var hasRevokedRegistration bool
	must(t, f.db.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM newim.im_push_tokens "+
		"WHERE user_id=$1 AND device_id=$2 AND provider='apns' AND invalidated_at IS NOT NULL)",
		bridgeAccount, phone.DeviceID).Scan(&hasRevokedRegistration))
	if !hasRevokedRegistration {
		t.Fatal("the simulator did not revoke its versioned APNs registration")
	}
	for _, process := range []*process{gateway, server} {
		process.requireRedacted(t, f.issuerKey, phone.Token, renewal.Token, peer.Token, testDSN)
	}
}

type omitAPNsReply struct{}

// Pass the registration through to the real gateway, then replace its receipt
// for the designated synthetic token. Only this fixture owns the TLS listener.
func iosRotationProxy(t *testing.T, f *fixture, gateway string) int {
	t.Helper()
	upstream, err := url.Parse(gateway)
	must(t, err)
	proxy := httputil.NewSingleHostReverseProxy(upstream)
	proxy.Transport = f.client.Transport
	proxy.ModifyResponse = func(reply *http.Response) error {
		omit, _ := reply.Request.Context().Value(omitAPNsReply{}).(bool)
		if omit && reply.StatusCode == http.StatusOK {
			_ = reply.Body.Close()
			reply.StatusCode = http.StatusServiceUnavailable
			reply.Status = "503 Service Unavailable"
			reply.Body = http.NoBody
			reply.ContentLength = 0
			reply.Header.Del("Content-Encoding")
			reply.Header.Set("Content-Length", "0")
		}
		return nil
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	must(t, err)
	handler := http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		if request.Method == http.MethodPut && request.URL.Path == "/api/v1/push/registration" {
			body, err := io.ReadAll(http.MaxBytesReader(w, request.Body, 8192))
			if err != nil {
				http.Error(w, "invalid fixture body", http.StatusBadRequest)
				return
			}
			_ = request.Body.Close()
			request.Body = io.NopCloser(bytes.NewReader(body))
			var registration struct{ Token string }
			if json.Unmarshal(body, &registration) == nil && registration.Token == "102f" {
				request = request.WithContext(context.WithValue(request.Context(), omitAPNsReply{}, true))
			}
		}
		proxy.ServeHTTP(w, request)
	})
	protocols := new(http.Protocols)
	protocols.SetHTTP1(true)
	server := &http.Server{Handler: handler, Protocols: protocols,
		TLSConfig: &tls.Config{MinVersion: tls.VersionTLS12}}
	done := make(chan error, 1)
	go func() { done <- server.ServeTLS(listener, f.tlsCert, f.tlsKey) }()
	t.Cleanup(func() {
		_ = server.Close()
		if err := <-done; !errors.Is(err, http.ErrServerClosed) {
			t.Errorf("iOS test proxy: %v", err)
		}
	})
	return listener.Addr().(*net.TCPAddr).Port
}

func revokeOnIOSPeerCommit(ctx context.Context, f *fixture, server *process, token string) error {
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return errors.New("iOS peer commit was not observed")
		case <-ticker.C:
			var exists bool
			err := f.db.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM newim.im_messages "+
				"WHERE sender_id=$1 AND client_msg_id=$2)", bridgePeer, iosRevocationTrigger).Scan(&exists)
			if err != nil {
				return errors.New("iOS peer commit check failed")
			}
			if exists {
				reply := f.call(server, http.MethodDelete, "/api/v1/session/tokens/current", token, nil, nil)
				if reply.err != nil || reply.status != http.StatusNoContent {
					return errors.New("fixture could not retire its initial token")
				}
				return nil
			}
		}
	}
}

func iosFixtureCertificates(t *testing.T, f *fixture) []byte {
	t.Helper()
	now := time.Now()
	rootKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	must(t, err)
	rootPublic, err := x509.MarshalPKIXPublicKey(&rootKey.PublicKey)
	must(t, err)
	rootID := sha256.Sum256(rootPublic)
	root := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "NewIM iOS Fixture Root"},
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign, SubjectKeyId: rootID[:20],
		NotBefore: now.Add(-time.Minute), NotAfter: now.Add(time.Hour),
	}
	rootDER, err := x509.CreateCertificate(rand.Reader, root, root, &rootKey.PublicKey, rootKey)
	must(t, err)

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	must(t, err)
	leaf := &x509.Certificate{
		SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: "127.0.0.1"},
		IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)}, BasicConstraintsValid: true,
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		NotBefore: now.Add(-time.Minute), NotAfter: now.Add(30 * time.Minute),
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leaf, root, &key.PublicKey, rootKey)
	must(t, err)
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	must(t, err)
	rootPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: rootDER})
	chain := append(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}), rootPEM...)
	dir := t.TempDir()
	f.tlsCert, f.tlsKey = filepath.Join(dir, "leaf.pem"), filepath.Join(dir, "key.pem")
	must(t, os.WriteFile(f.tlsCert, chain, 0o600))
	must(t, os.WriteFile(f.tlsKey, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}), 0o600))
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(rootPEM) {
		t.Fatal("fixture iOS root certificate missing")
	}
	f.client.Transport.(*http.Transport).TLSClientConfig.RootCAs = roots
	return rootDER
}
