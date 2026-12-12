//go:build integration

package conversationsynchttp_test

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"testing"
	"time"

	"github.com/m-ice/NewIM/server/friend"
)

func TestFlutterFriendsGateway(t *testing.T) {
	if os.Getenv("NEWIM_FLUTTER_FRIENDS_FIXTURE_CHANNEL") != "stdio" {
		t.Skip("requires the paired Flutter friend fixture's private pipe")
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
	gateway := f.syncGateway(writeKeys(t, "flutter_friends", "flutter_friends"), map[string]string{
		"NEWIM_USER_PROFILE": "1", "NEWIM_CONVERSATION_READ_SYNC": "1", "NEWIM_FRIEND_HTTP": "1",
	})
	server := f.server("1", map[string]string{
		"NEWIM_AUTH_ISSUER_TTL_SECONDS": "600", "NEWIM_CONVERSATION_READ_SYNC": "1",
	})

	const (
		removePeer     = "flutter_friend_a_remove"
		addedPeer      = "flutter_friend_b_added"
		remarkPeer     = "flutter_friend_c_remark"
		retainedPeer   = "flutter_friend_d_retained"
		pendingPeer    = "flutter_friend_e_pending"
		seedRemove     = "flutter_friend_remove"
		seedRemark     = "flutter_friend_remark"
		seedRetained   = "flutter_friend_retained"
		addRequest     = "flutter_friend_add"
		pendingRequest = "flutter_friend_pending"
	)
	for _, user := range []string{bridgeAccount, bridgePeer, removePeer, addedPeer, remarkPeer, retainedPeer, pendingPeer} {
		provision(t, f, server, user)
	}
	android := admitConnectionDevice(t, f, server, bridgeAccount, "flutter_android", "android")
	ios := admitConnectionDevice(t, f, server, bridgeAccount, "flutter_ios", "ios")
	peer := admitConnectionDevice(t, f, server, bridgePeer, "flutter_peer", "android")
	if android.SessionID == ios.SessionID || android.Token == ios.Token {
		t.Fatal("paired devices must have separate authenticated sessions")
	}
	secrets := []string{f.issuerKey, android.Token, ios.Token, peer.Token, testDSN}
	defer func() {
		for _, process := range []*process{gateway, server} {
			process.requireRedacted(t, secrets...)
		}
	}()

	createGroup(t, f, gateway, android.Token, bridgeRoom, []string{bridgePeer}, true)
	send(t, f, gateway, peer.Token, bridgeRoom, "flutter_friends_seed", "seeded before connecting")
	applicationIDs := map[string]string{
		removePeer: seedRemove, addedPeer: addRequest, remarkPeer: seedRemark, retainedPeer: seedRetained, pendingPeer: pendingRequest,
	}
	for _, user := range []string{removePeer, addedPeer, remarkPeer, retainedPeer, pendingPeer} {
		requestID := applicationIDs[user]
		applicant := admitConnectionDevice(t, f, server, user, "flutter_applicant", "android")
		secrets = append(secrets, applicant.Token)
		application := flutterFriendResult[friend.Application](t, f, gateway, applicant.Token,
			"/api/v1/friends/applications", "application", friend.ApplyRequest{RequestID: requestID, PeerID: bridgeAccount})
		want := friend.Application{
			RequestID: requestID, ApplicantID: user, RecipientID: bridgeAccount, State: friend.StatePending,
		}
		if application != want {
			t.Fatal("fixture did not seed the pending friend application")
		}
		if user == removePeer || user == remarkPeer || user == retainedPeer {
			application = flutterFriendResult[friend.Application](t, f, gateway, android.Token,
				"/api/v1/friends/applications/respond", "application",
				friend.ResponseRequest{ApplicantID: user, RequestID: requestID, Decision: "accept"})
			want.State = friend.StateAccepted
			if application != want {
				t.Fatal("fixture did not accept the seeded friend application")
			}
		}
	}
	for _, token := range []string{android.Token, ios.Token} {
		reply := f.call(gateway, http.MethodGet, "/api/v1/users/me", token, nil, nil)
		if reply.err != nil || reply.status != http.StatusOK || !reply.verified {
			t.Fatalf("device profile preflight: status=%d verified=%t", reply.status, reply.verified)
		}
	}

	address, err := url.Parse(gateway.url)
	must(t, err)
	_, portText, err := net.SplitHostPort(address.Host)
	must(t, err)
	port, err := strconv.Atoi(portText)
	must(t, err)
	// The private subprocess pipe supplies ephemeral fixture credentials to the devices.
	mustBridgeWrite(t, string(encode(t, map[string]any{
		"port": port, "root": root, "account": bridgeAccount, "room": bridgeRoom,
		"android": android.Token, "ios": ios.Token, "peer": peer.Token, "expires": min(android.ExpiresAt.Unix(), ios.ExpiresAt.Unix()),
		"removePeer": removePeer, "remarkPeer": remarkPeer, "addedPeer": addedPeer, "pendingPeer": pendingPeer,
		"addRequest": addRequest, "pendingRequest": pendingRequest,
	})))
	phase = "devices"
	scanner := bufio.NewScanner(os.Stdin)
	if !scanner.Scan() || scanner.Text() != "DONE" {
		t.Fatal("paired Flutter friend tests ended before validation")
	}

	var revision int64
	for _, token := range []string{android.Token, ios.Token} {
		phase = "friends"
		edges := flutterFriendResult[friend.EdgePage](t, f, gateway, token, "/api/v1/friends/list", "page", friend.ListRequest{})
		remarks := make(map[string]string, len(edges.Items))
		for _, edge := range edges.Items {
			remarks[edge.Profile.UserID] = edge.Remark
		}
		want := map[string]string{addedPeer: "", remarkPeer: "ios remark", retainedPeer: "", pendingPeer: ""}
		if edges.HasMore || len(edges.Items) != len(want) || !maps.Equal(remarks, want) || edges.LatestRevision <= 0 {
			t.Fatal("paired device did not see the final friend list")
		}
		if revision != 0 && edges.LatestRevision != revision {
			t.Fatal("paired devices did not read the same final friend revision")
		}
		revision = edges.LatestRevision

		phase = "applications"
		page := flutterFriendResult[friend.ApplicationPage](t, f, gateway, token,
			"/api/v1/friends/applications/list", "page", friend.ApplicationListRequest{Direction: "incoming"})
		if page.HasMore || len(page.Items) != len(applicationIDs) || page.LatestRevision != revision {
			t.Fatal("paired device did not see the final application revision")
		}
		accepted := make(map[string]string, len(page.Items))
		for _, application := range page.Items {
			if application.RecipientID != bridgeAccount || application.State != friend.StateAccepted {
				t.Fatal("paired device saw an application outside the final accepted set")
			}
			accepted[application.ApplicantID] = application.RequestID
		}
		if !maps.Equal(accepted, applicationIDs) {
			t.Fatal("paired device did not see every accepted application")
		}
	}
	phase = "isolation"
	outsiderEdges := flutterFriendResult[friend.EdgePage](t, f, gateway, peer.Token, "/api/v1/friends/list", "page", friend.ListRequest{})
	outsiderApplications := flutterFriendResult[friend.ApplicationPage](t, f, gateway, peer.Token,
		"/api/v1/friends/applications/list", "page", friend.ApplicationListRequest{Direction: "incoming"})
	if len(outsiderEdges.Items) != 0 || len(outsiderApplications.Items) != 0 {
		t.Fatal("room membership exposed the owner's friends or applications")
	}
	phase = "redaction"
}

func flutterFriendResult[T any](t *testing.T, f *fixture, gateway *process, token, path, field string, body any) T {
	t.Helper()
	reply := f.call(gateway, http.MethodPost, path, token, encode(t, body), nil)
	if reply.err != nil || reply.status != http.StatusOK || !reply.verified || reply.headers.Get("Cache-Control") != "no-store" {
		t.Fatalf("friend API %s status=%d TLS=%t err=%v", path, reply.status, reply.verified, reply.err)
	}
	var envelope map[string]json.RawMessage
	must(t, json.Unmarshal(reply.body, &envelope))
	if string(envelope["version"]) != "1" || len(envelope) != 2 || len(envelope[field]) == 0 || string(envelope[field]) == "null" {
		t.Fatal("friend API did not return its versioned result")
	}
	var result T
	must(t, json.Unmarshal(envelope[field], &result))
	return result
}
