//go:build integration

package conversationsynchttp_test

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

const androidRevocationTrigger = "android_session_rotate"

func TestAndroidGatewayBridge(t *testing.T) {
	if os.Getenv("NEWIM_ANDROID_FIXTURE_CHANNEL") != "stdio" {
		t.Skip("requires the Android emulator fixture's private pipe")
	}
	f, _, pushKeys := pushFixture(t)
	ca := androidFixtureCertificates(t, f)
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Minute)
	defer cancel()
	f.ctx = ctx

	gateway := f.syncGateway(writeKeys(t, "android", "android"), map[string]string{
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
	phone := admitConnectionDevice(t, f, server, bridgeAccount, "android_phone", "android")
	renewal := issueConnectionToken(t, f, server, phone)
	peer := admitConnectionDevice(t, f, server, bridgePeer, "peer_phone", "android")
	createGroup(t, f, gateway, phone.Token, bridgeRoom, []string{bridgePeer}, true)
	seedFlutterFriendApplication(t, f, gateway, peer.Token)
	send(t, f, gateway, peer.Token, bridgeRoom, "android_initial", "persisted before connecting")
	directory := readPage(t, f, gateway, bootstrapPath, phone.Token, map[string]int{"limit": 10})
	if len(directory.Items) != 1 || directory.Items[0].ConversationID != bridgeRoom {
		t.Fatal("fixture directory does not contain the seeded conversation")
	}

	_, value, err := net.SplitHostPort(strings.TrimPrefix(gateway.url, "https://"))
	must(t, err)
	port, err := strconv.Atoi(value)
	must(t, err)
	// This private subprocess pipe supplies ephemeral fixture credentials to the simulator.
	mustBridgeWrite(t, string(encode(t, map[string]any{
		"port": port, "root": ca, "account": bridgeAccount, "room": bridgeRoom,
		"initial": phone.Token, "renewal": renewal.Token, "peer": peer.Token,
		"expires": phone.ExpiresAt.Unix(),
	})))

	done := make(chan error, 1)
	go func() { done <- revokeOnAndroidPeerCommit(ctx, f, server, phone.Token) }()
	scanner := bufio.NewScanner(os.Stdin)
	if !scanner.Scan() || scanner.Text() != "DONE" {
		cancel()
		<-done
		t.Fatal("Android emulator fixture ended before validation")
	}
	must(t, <-done)
	var version int64
	var unregistered bool
	must(t, f.db.QueryRow(ctx, `SELECT registration_version,invalidated_at IS NOT NULL
		FROM newim.im_push_tokens WHERE user_id=$1 AND device_id=$2 AND provider='fcm'`,
		bridgeAccount, phone.DeviceID).Scan(&version, &unregistered))
	if version < 3 || !unregistered {
		t.Fatal("Android did not rotate and revoke the current FCM registration")
	}
	for _, process := range []*process{gateway, server} {
		process.requireRedacted(t, f.issuerKey, phone.Token, renewal.Token, peer.Token, testDSN, "synthetic:android_first", "synthetic:android_rotated",
			"synthetic:android_recovered", "synthetic:android_late")
	}
}

func seedFlutterFriendApplication(t *testing.T, f *fixture, gateway *process, token string) {
	t.Helper()
	if os.Getenv("NEWIM_FLUTTER_FRIEND_FIXTURE") != "1" {
		return
	}
	body := encode(t, map[string]string{"requestId": "flutter_incoming", "peerId": bridgeAccount})
	reply := f.call(gateway, http.MethodPost, "/api/v1/friends/applications", token, body, nil)
	if reply.err != nil || !reply.verified || reply.status != http.StatusOK {
		t.Fatal("could not seed the Flutter friend application")
	}
}

func revokeOnAndroidPeerCommit(ctx context.Context, f *fixture, server *process, token string) error {
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return errors.New("Android peer commit was not observed")
		case <-ticker.C:
			var exists bool
			err := f.db.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM newim.im_messages "+
				"WHERE sender_id=$1 AND client_msg_id=$2)", bridgePeer, androidRevocationTrigger).Scan(&exists)
			if err != nil {
				return errors.New("Android peer commit check failed")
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

func androidFixtureCertificates(t *testing.T, f *fixture) []byte {
	t.Helper()
	now := time.Now()
	rootKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	must(t, err)
	rootPublic, err := x509.MarshalPKIXPublicKey(&rootKey.PublicKey)
	must(t, err)
	rootID := sha256.Sum256(rootPublic)
	root := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "NewIM Android Fixture Root"},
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
		t.Fatal("fixture Android root certificate missing")
	}
	f.client.Transport.(*http.Transport).TLSClientConfig.RootCAs = roots
	return rootDER
}
