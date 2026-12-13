//go:build integration

package user_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"syscall"
	"testing"
	"time"

	"github.com/m-ice/NewIM/server/group"
	groupstore "github.com/m-ice/NewIM/server/storage/group"
	"github.com/m-ice/NewIM/server/user"
)

const cancellationPath = "/api/v1/internal/users/cancellation"

func (f *fixture) cancellation(p *process, action, id, request string) response {
	body := fmt.Sprintf(`{"action":%q,"userId":%q,"requestId":%q}`, action, id, request)
	return f.call(p, http.MethodPost, cancellationPath, f.appKey, []byte(body), nil)
}

func (r response) requireCancellation(t *testing.T, state string) user.Cancellation {
	t.Helper()
	r.requireOK(t, false)
	var receipt struct {
		Version int `json:"version"`
		user.Cancellation
	}
	decoder := json.NewDecoder(bytes.NewReader(r.body))
	decoder.DisallowUnknownFields()
	must(t, decoder.Decode(&receipt))
	if receipt.Version != 1 || receipt.State != state || receipt.RequestedAt.IsZero() ||
		receipt.Deadline.Sub(receipt.RequestedAt) != 720*time.Hour {
		t.Fatalf("unexpected cancellation receipt for state %s", state)
	}
	return receipt.Cancellation
}

func (f *fixture) requireCount(query string, want int) {
	f.t.Helper()
	var got int
	must(f.t, f.db.QueryRow(f.ctx, query).Scan(&got))
	if got != want {
		f.t.Fatalf("row count %d want %d for %s", got, want, query)
	}
}

func (f *fixture) login(p *process) response {
	return f.call(p, http.MethodPost, "/api/v1/internal/session/admit", f.appKey,
		[]byte(`{"userId":"alice","deviceId":"new_device","platform":"fixture"}`), nil)
}

func TestUserCancellation(t *testing.T) {
	f := openFixture(t)
	phone := f.admit("alice", "phone")
	tablet := f.admit("alice", "tablet")
	peer := f.admit("bob", "laptop")
	p := f.serverWithCancellation("1", "1")
	g, err := groupstore.Open(f.ctx, groupstore.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	t.Cleanup(g.Close)
	create := group.CreateRequest{GroupID: "room", Profile: group.Profile{Name: "room"}, MemberIDs: []string{"bob"}}
	_, err = g.Create(f.ctx, "alice", create)
	must(t, err)
	_, err = f.db.Exec(f.ctx, `INSERT INTO newim.im_push_tokens
		(user_id,device_id,provider,token_ciphertext,session_id,registration_version,key_id,token_nonce,registered_at)
		SELECT user_id,device_id,'apns',decode(repeat('01',32),'hex'),session_id,
		nextval('newim.im_push_registration_version'),'key',decode(repeat('02',12),'hex'),clock_timestamp()
		FROM newim.im_sessions;
		SELECT newim.persist_message('bob','client','room','server_msg','text',1,123,convert_to('{}','UTF8'),'event');
		INSERT INTO newim.im_push_deliveries(event_id,user_id,device_id,session_id,provider,registration_version)
		SELECT 'event',user_id,device_id,session_id,provider,registration_version
		FROM newim.im_push_tokens WHERE user_id='alice';
		UPDATE newim.im_push_deliveries SET status='leased',attempts=1,lease_id='active',lease_until=now()+interval '1 minute'
		WHERE device_id='phone'`)
	must(t, err)
	f.cancellation(p, "apply", "alice", "first").requireError(t, 409, "USER_GROUP_OWNER")
	f.requireCount("SELECT count(*) FROM newim.im_push_tokens", 3)
	f.call(p, http.MethodGet, sessionPath, phone.Token.RawToken(), nil, nil).requireOK(t, false)
	_, err = g.ChangeMember(f.ctx, "alice", group.MemberRequest{GroupID: "room", UserID: "bob", Action: group.TransferOwner})
	must(t, err)
	receipt := f.cancellation(p, "apply", "alice", "first").requireCancellation(t, "pending")
	if replay := f.cancellation(p, "apply", "alice", "first").requireCancellation(t, "pending"); replay != receipt {
		t.Fatal("application replay changed the original deadline")
	}
	f.cancellation(p, "apply", "alice", "second").requireError(t, 409, "USER_CANCELLATION_PENDING")
	f.requireCount("SELECT count(*) FROM newim.im_push_tokens WHERE user_id='alice'", 0)
	f.requireCount("SELECT count(*) FROM newim.im_push_tokens WHERE user_id='bob'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_push_deliveries WHERE user_id='alice' AND status='cancelled' AND lease_id IS NULL AND lease_until IS NULL", 2)
	f.requireCount("SELECT count(*) FROM newim.im_messages WHERE server_msg_id='server_msg'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_auth_tokens t JOIN newim.im_sessions s USING (session_id) WHERE s.user_id='alice' AND t.revoked_at IS NULL", 0)
	f.requireCount("SELECT count(*) FROM newim.im_session_revocation_events WHERE user_id='alice' AND reason='account_cancellation'", 2)
	for _, token := range []string{phone.Token.RawToken(), tablet.Token.RawToken()} {
		f.call(p, http.MethodGet, sessionPath, token, nil, nil).requireError(t, 401, "AUTH_INVALID_TOKEN")
	}
	f.call(p, http.MethodGet, sessionPath, peer.Token.RawToken(), nil, nil).requireOK(t, false)
	f.login(p).requireError(t, 403, "AUTH_SESSION_NOT_ELIGIBLE")
	_, err = g.ChangeMember(f.ctx, "bob", group.MemberRequest{GroupID: "room", UserID: "alice", Action: group.TransferOwner})
	if err != group.Forbidden {
		t.Fatalf("transfer to pending account: %v", err)
	}
	create.GroupID = "other"
	if _, err = g.Create(f.ctx, "alice", create); err != group.Forbidden {
		t.Fatalf("create while pending: %v", err)
	}
	_, err = g.Dissolve(f.ctx, "bob", "room")
	must(t, err)
	f.cancellation(p, "apply", "bob", "first").requireCancellation(t, "pending")
	f.cancellation(p, "withdraw", "alice", "first").requireCancellation(t, "withdrawn")
	f.login(p).requireOK(t, false)
	f.call(p, http.MethodGet, sessionPath, phone.Token.RawToken(), nil, nil).requireError(t, 401, "AUTH_INVALID_TOKEN")
	f.requireCount("SELECT count(*) FROM newim.im_push_tokens", 0)
	// Whichever acquires the account lock first, no live session may remain.
	admission := make(chan response, 1)
	go func() { admission <- f.login(p) }()
	f.cancellation(p, "apply", "alice", "second").requireCancellation(t, "pending")
	if concurrent := <-admission; concurrent.status == http.StatusOK {
		concurrent.requireOK(t, false)
	} else {
		concurrent.requireError(t, 403, "AUTH_SESSION_NOT_ELIGIBLE")
	}
	f.requireCount("SELECT count(*) FROM newim.im_sessions WHERE user_id='alice' AND revoked_at IS NULL", 0)
	f.cancellation(p, "withdraw", "alice", "first").requireCancellation(t, "withdrawn")
	f.cancellation(p, "apply", "alice", "first").requireCancellation(t, "withdrawn")
	f.login(p).requireError(t, 403, "AUTH_SESSION_NOT_ELIGIBLE")
}

func TestUserCancellationSecurity(t *testing.T) {
	f := openFixture(t)
	session := f.admit("alice", "phone")
	f.admit("bob", "tablet")
	off := f.server("1")
	p := f.serverWithCancellation("1", "1")
	raw := session.Token.RawToken()
	body := []byte(`{"action":"apply","userId":"alice","requestId":"sensitive_request"}`)
	f.call(off, http.MethodPost, cancellationPath, f.appKey, body, nil).requireError(t, 404, "HTTP_ROUTE_NOT_FOUND")
	for _, key := range []string{"", raw} {
		f.call(p, http.MethodPost, cancellationPath, key, body, nil).requireError(t, 401, "AUTH_INVALID_TOKEN")
	}
	for _, invalid := range []string{
		`{"action":"apply","userId":"alice","requestId":"a","deadline":"now"}`,
		`{"action":"apply","userId":"alice","userId":"bob","requestId":"a"}`,
		`{"action":"apply","userId":"alice","requestId":"bad/id"}`,
		`{"action":"delete","userId":"alice","requestId":"a"}`,
	} {
		f.call(p, http.MethodPost, cancellationPath, f.appKey, []byte(invalid), nil).requireError(t, 400, "USER_INVALID_INPUT")
	}
	f.requireCount("SELECT count(*) FROM newim.im_account_cancellations", 0)
	f.cancellation(p, "apply", "missing", "first").requireError(t, 404, "USER_NOT_FOUND")
	f.call(p, http.MethodPost, cancellationPath, f.appKey, body, nil).requireCancellation(t, "pending")
	for _, action := range []string{"withdraw", "status"} {
		f.cancellation(p, action, "bob", "sensitive_request").requireError(t, 404, "USER_NOT_FOUND")
	}
	f.cancellation(p, "status", "alice", "sensitive_request").requireCancellation(t, "pending")
	_, err := f.db.Exec(f.ctx, "ALTER TABLE newim.im_account_cancellations RENAME TO unavailable_cancellations")
	must(t, err)
	f.login(p).requireError(t, 503, "AUTH_UNAVAILABLE")
	p.requireRedacted(t, raw, f.appKey, testDSN, "sensitive_request")
}

func TestUserCancellationRecovery(t *testing.T) {
	f := openFixture(t)
	session := f.admit("alice", "phone")
	p := f.serverWithCancellation("1", "1")
	// Fail the last write after the session and push registration have changed.
	_, err := f.db.Exec(f.ctx, `INSERT INTO newim.im_push_tokens(user_id,device_id,provider,token_ciphertext)
		VALUES ('alice','phone','apns',decode('01','hex'));
		ALTER TABLE newim.im_push_deliveries RENAME TO unavailable_deliveries`)
	must(t, err)
	f.cancellation(p, "apply", "alice", "first").requireError(t, 503, "USER_STORAGE_UNAVAILABLE")
	f.requireCount("SELECT count(*) FROM newim.im_account_cancellations", 0)
	f.requireCount("SELECT count(*) FROM newim.im_session_revocation_events", 0)
	f.requireCount("SELECT count(*) FROM newim.im_push_tokens", 1)
	f.call(p, http.MethodGet, sessionPath, session.Token.RawToken(), nil, nil).requireOK(t, false)
	_, err = f.db.Exec(f.ctx, "ALTER TABLE newim.unavailable_deliveries RENAME TO im_push_deliveries")
	must(t, err)
	original, err := f.auth.AuthenticateBearer(f.ctx, session.Token.RawToken())
	must(t, err)
	receipt := f.cancellation(p, "apply", "alice", "first").requireCancellation(t, "pending")
	must(t, p.cmd.Process.Signal(syscall.SIGTERM))
	select {
	case <-p.done:
	case <-time.After(5 * time.Second):
		t.Fatal("server did not stop")
	}
	restarted := f.serverWithCancellation("1", "1")
	if status := f.cancellation(restarted, "status", "alice", "first").requireCancellation(t, "pending"); status != receipt {
		t.Fatal("restart changed request timestamps")
	}
	f.login(f.server("1")).requireError(t, 403, "AUTH_SESSION_NOT_ELIGIBLE")
	_, err = f.db.Exec(f.ctx, `UPDATE newim.im_account_cancellations SET requested_at=clock_timestamp()-interval '720 hours'
		WHERE user_id='alice'`)
	must(t, err)
	f.cancellation(restarted, "withdraw", "alice", "first").requireError(t, 409, "USER_CANCELLATION_EXPIRED")
	f.cancellation(restarted, "apply", "alice", "first").requireCancellation(t, "expired")
	f.login(restarted).requireError(t, 403, "AUTH_SESSION_NOT_ELIGIBLE")
	testPrivateCleanup(t, f, restarted, original)
}
