//go:build integration

package conversationsynchttp_test

import (
	"bufio"
	"context"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"testing"
	"time"

	app "github.com/m-ice/NewIM/server/sync/conversation"
)

func TestFlutterSettingsGateway(t *testing.T) {
	const pinRoom = "sdk_bridge_group"
	const sentEdit = "edited before autosave"
	if os.Getenv("NEWIM_FLUTTER_SETTINGS_FIXTURE_CHANNEL") != "stdio" {
		t.Skip("requires the paired Flutter device fixture's private pipe")
	}
	phase := "startup"
	defer func() {
		if t.Failed() {
			_, _ = fmt.Fprintln(os.Stdout, "FAILED\t"+phase)
		}
	}()
	f := openFixture(t)
	ctx, cancel := context.WithTimeout(t.Context(), 8*time.Minute)
	defer cancel()
	f.ctx = ctx
	f.requireMigration(22)
	root := androidFixtureCertificates(t, f)
	gateway := f.syncGateway(writeKeys(t, "flutter_settings", "flutter_settings"), map[string]string{
		"NEWIM_USER_PROFILE": "1", "NEWIM_CONVERSATION_READ_SYNC": "1",
		"NEWIM_CONVERSATION_ACCOUNT_SETTINGS": "1",
	})
	server := f.server("1", map[string]string{
		"NEWIM_AUTH_ISSUER_TTL_SECONDS": "600", "NEWIM_CONVERSATION_READ_SYNC": "1",
	})
	provision(t, f, server, bridgeAccount)
	provision(t, f, server, bridgePeer)
	android := admitConnectionDevice(t, f, server, bridgeAccount, "flutter_android", "android")
	ios := admitConnectionDevice(t, f, server, bridgeAccount, "flutter_ios", "ios")
	peer := admitConnectionDevice(t, f, server, bridgePeer, "flutter_peer", "android")
	iosForegroundDraft := "安卓在苹果应用后台期间保存的草稿"
	androidForegroundDraft := "苹果在安卓应用后台期间保存的草稿"
	createGroup(t, f, gateway, android.Token, bridgeRoom, []string{bridgePeer}, true)
	createGroup(t, f, gateway, android.Token, pinRoom, []string{bridgePeer}, true)
	send(t, f, gateway, peer.Token, bridgeRoom, "flutter_settings_seed", "seeded before connecting")
	for _, token := range []string{android.Token, ios.Token} {
		reply := f.call(gateway, http.MethodGet, "/api/v1/users/me", token, nil, nil)
		must(t, reply.err)
		if reply.status != http.StatusOK || !reply.verified {
			t.Fatalf("device profile preflight: status=%d verified=%t", reply.status, reply.verified)
		}
	}

	address, err := url.Parse(gateway.url)
	must(t, err)
	_, portText, err := net.SplitHostPort(address.Host)
	must(t, err)
	port, err := strconv.Atoi(portText)
	must(t, err)
	mustBridgeWrite(t, string(encode(t, map[string]any{
		"port": port, "root": root, "account": bridgeAccount, "room": bridgeRoom, "pinRoom": pinRoom,
		"android": android.Token, "ios": ios.Token, "expires": android.ExpiresAt.Unix(),
		"iosForegroundDraft": iosForegroundDraft, "androidForegroundDraft": androidForegroundDraft, "sentEdit": sentEdit,
	})))

	phase = "devices"
	scanner := bufio.NewScanner(os.Stdin)
	if !scanner.Scan() || scanner.Text() != "DONE" {
		t.Fatal("paired Flutter tests ended before validation")
	}
	want := app.AccountSettings{Version: 6, Pinned: true}
	phase = "draft"
	for _, token := range []string{android.Token, ios.Token} {
		requireAccountState(t, accountState(t, f, gateway, http.MethodGet, token, bridgeRoom, "settings", nil), want)
	}
	phase = "message"
	var committed int
	must(t, f.db.QueryRow(ctx, `SELECT count(*) FROM newim.im_messages
		WHERE conversation_id=$1 AND sender_id=$2 AND conversation_seq=2
		AND convert_from(payload_bytes,'UTF8')::jsonb->>'text'=$3`, bridgeRoom, bridgeAccount, sentEdit).Scan(&committed))
	if committed != 1 {
		t.Fatal("edited draft was not committed as the second message")
	}
	phase = "pin"
	for _, token := range []string{android.Token, ios.Token} {
		requireAccountState(t, accountState(t, f, gateway, http.MethodGet, token, pinRoom, "settings", nil),
			app.AccountSettings{Version: 1, Pinned: true})
	}
	phase = "isolation"
	requireAccountState(t, accountState(t, f, gateway, http.MethodGet, peer.Token, bridgeRoom, "settings", nil), app.AccountSettings{})
	requireAccountState(t, accountState(t, f, gateway, http.MethodGet, peer.Token, pinRoom, "settings", nil), app.AccountSettings{})
	phase = "redaction"
	for _, process := range []*process{gateway, server} {
		process.requireRedacted(t, f.issuerKey, android.Token, ios.Token, peer.Token, testDSN)
	}
}
