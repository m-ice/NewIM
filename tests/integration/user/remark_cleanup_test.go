//go:build integration

package user_test

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/m-ice/NewIM/server/auth/bearerhttp"
	"github.com/m-ice/NewIM/server/auth/session"
	"github.com/m-ice/NewIM/server/friend"
	"github.com/m-ice/NewIM/server/friendhttp"
	"github.com/m-ice/NewIM/server/gateway"
	friends "github.com/m-ice/NewIM/server/storage/friend"
	store "github.com/m-ice/NewIM/server/storage/user"
	"github.com/m-ice/NewIM/server/user"
)

func testRemarkCleanup(t *testing.T, f *fixture, p *process, accounts *store.Repository) {
	ctx := f.ctx
	token := f.admit("dana", "phone").Token.RawToken()
	dana, err := f.auth.AuthenticateBearer(ctx, token)
	must(t, err)
	erin, err := f.auth.AuthenticateBearer(ctx, f.admit("erin", "phone").Token.RawToken())
	must(t, err)
	repo, err := friends.Open(ctx, friends.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer repo.Close()
	exec := func(sql string) {
		t.Helper()
		_, err := f.db.Exec(ctx, sql)
		must(t, err)
	}
	_, err = repo.Apply(ctx, "dana", friend.ApplyRequest{RequestID: "invite", PeerID: "erin", Message: "delivered"})
	must(t, err)
	_, err = repo.Respond(ctx, "erin", friend.ResponseRequest{ApplicantID: "dana", RequestID: "invite", Decision: "accept"})
	must(t, err)
	_, err = repo.Remark(ctx, erin, "dana", "peer note")
	must(t, err)
	_, err = repo.Remark(ctx, dana, "erin", "first note")
	must(t, err)
	reject := func() {
		t.Helper()
		_, err := repo.Remark(ctx, dana, "erin", "late")
		if status, _ := bearerhttp.MapAuthenticationError(err); status != http.StatusUnauthorized {
			t.Errorf("late remark result: %v", err)
		}
	}
	testDelayedRemark(t, f, repo, token, func() {
		f.cancellation(p, "apply", "dana", "cancel").requireCancellation(t, "pending")
		reject()
		f.cancellation(p, "withdraw", "dana", "cancel").requireCancellation(t, "withdrawn")
	})
	dana, err = f.auth.AuthenticateBearer(ctx, f.admit("dana", "other").Token.RawToken())
	must(t, err)
	_, err = repo.Remark(ctx, dana, "erin", "second note")
	must(t, err)
	before, err := repo.Changes(ctx, "dana", 0, 50)
	must(t, err)
	cancelWhileUpdatingRemark(t, f, p, repo, dana)
	exec(`UPDATE newim.im_account_cancellations SET requested_at=now()-interval '31 days' WHERE user_id='dana' AND request_id='final';
        INSERT INTO newim.im_retention_holds VALUES ('dana','case','all')`)
	run := func(want store.CleanupState) {
		t.Helper()
		got, err := accounts.ClearExpiredPrivateData(ctx, "dana", "final")
		must(t, err)
		if got != want {
			t.Fatalf("remark cleanup state %q want %q", got, want)
		}
	}
	run(store.Held)
	f.requireCount("SELECT count(*) FROM newim.im_friend_edges WHERE owner_id='dana' AND remark='second note'", 1)
	exec("DELETE FROM newim.im_retention_holds WHERE user_id='dana'; ALTER TABLE newim.im_account_private_cleanup RENAME TO pending_receipts")
	if _, err = accounts.ClearExpiredPrivateData(ctx, "dana", "final"); err != user.StorageUnavailable {
		t.Fatalf("receipt failure: %v", err)
	}
	f.requireCount("SELECT count(*) FROM newim.im_friend_edges WHERE owner_id='dana' AND remark='second note'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_friend_sync_changes WHERE owner_id='dana' AND payload->>'remark' IN ('first note','second note')", 2)
	exec("ALTER TABLE newim.pending_receipts RENAME TO im_account_private_cleanup")
	run(store.Cleared)
	reject()
	f.requireCount("SELECT count(*) FROM newim.im_friend_edges WHERE owner_id='dana' AND remark=''", 1)
	f.requireCount("SELECT count(*) FROM newim.im_friend_sync_changes WHERE owner_id='dana' AND payload->>'remark'<>''", 0)
	// Restore a private copy without rewinding the receipt.
	exec(`UPDATE newim.im_friend_edges SET remark='restored' WHERE owner_id='dana';
        UPDATE newim.im_friend_sync_changes SET payload=jsonb_set(payload,'{remark}','"restored"')
        WHERE owner_id='dana' AND kind='friend_upserted'`)
	run(store.Cleared)
	after, err := repo.Changes(ctx, "dana", 0, 50)
	must(t, err)
	if len(after.Items) != len(before.Items) || after.LatestRevision != before.LatestRevision {
		t.Fatal("changed friend revision history")
	}
	for i, change := range after.Items {
		old := before.Items[i]
		if old.Revision != change.Revision || old.Kind != change.Kind || old.PeerID != change.PeerID {
			t.Fatal("friend event changed identity")
		}
		if change.Kind == friend.FriendUpserted && (change.Edge == nil || change.Edge.Remark != "") {
			t.Fatal("private note remains")
		}
	}
	f.requireCount("SELECT count(*) FROM newim.im_friend_edges WHERE owner_id='dana' AND remark=''", 1)
	f.requireCount("SELECT count(*) FROM newim.im_friend_edges WHERE owner_id='erin' AND remark='peer note'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_friend_sync_changes WHERE owner_id='erin' AND payload->>'remark'='peer note'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_friend_applications WHERE applicant_id='dana' AND message='delivered' AND state='accepted'", 1)
}

type delayedRemarkBody struct {
	io.ReadCloser
	beforeRead func()
}

func (b *delayedRemarkBody) Read(buf []byte) (int, error) {
	if b.beforeRead != nil {
		b.beforeRead()
		b.beforeRead = nil
	}
	return b.ReadCloser.Read(buf)
}

// The handler authenticates before reading the request body. Complete both
// account transitions in that interval, before the write can take any locks.
func testDelayedRemark(t *testing.T, f *fixture, repo *friends.Repository, token string, cancelAndWithdraw func()) {
	svc, err := friend.NewService(repo)
	must(t, err)
	h, err := friendhttp.New(svc, f.auth, gateway.NewProfileBudget(10, 10))
	must(t, err)
	req := httptest.NewRequest(http.MethodPost, "https://localhost/api/v1/friends/remark", strings.NewReader(`{"peerId":"erin","remark":"delayed"}`))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	body := &delayedRemarkBody{req.Body, cancelAndWithdraw}
	req.Body = body
	w := httptest.NewRecorder()
	before, err := repo.Changes(f.ctx, "dana", 0, 50)
	must(t, err)
	h.ServeHTTP(w, req)
	if body.beforeRead != nil {
		t.Fatal("remark request failed before reading the body")
	}
	if w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "AUTH_INVALID_TOKEN") {
		t.Errorf("remark after withdrawal returned HTTP %d", w.Code)
	}
	after, err := repo.Changes(f.ctx, "dana", 0, 50)
	must(t, err)
	if after.LatestRevision != before.LatestRevision {
		t.Error("revoked session advanced friend revision")
	}
	f.requireCount("SELECT count(*) FROM newim.im_friend_edges WHERE owner_id='dana' AND remark='first note'", 1)
}

// Stop the application after it locks the account. Observe the two blocked
// transactions before releasing the lock, so the old update must wait.
func cancelWhileUpdatingRemark(t *testing.T, f *fixture, p *process, repo *friends.Repository, dana session.BearerSession) {
	tx, err := f.db.Begin(f.ctx)
	must(t, err)
	defer tx.Rollback(f.ctx)
	_, err = tx.Exec(f.ctx, "LOCK TABLE newim.im_push_tokens IN SHARE MODE")
	must(t, err)
	waiter := func(holder int32) int32 {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			var pid int32
			err := tx.QueryRow(f.ctx, `SELECT coalesce(max(pid),0) FROM pg_locks
                WHERE NOT granted AND $1=ANY(pg_blocking_pids(pid))`, holder).Scan(&pid)
			must(t, err)
			if pid != 0 {
				return pid
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Fatal("expected a blocked transaction")
		return 0
	}
	application := make(chan response, 1)
	go func() { application <- f.cancellation(p, "apply", "dana", "final") }()
	cancelling := waiter(int32(f.db.PgConn().PID()))
	updated := make(chan error, 1)
	go func() {
		_, err := repo.Remark(f.ctx, dana, "erin", "concurrent")
		updated <- err
	}()
	waiter(cancelling)
	must(t, tx.Commit(f.ctx))
	(<-application).requireCancellation(t, "pending")
	err = <-updated
	if status, _ := bearerhttp.MapAuthenticationError(err); status != http.StatusUnauthorized {
		t.Fatalf("concurrent remark: %v", err)
	}
}
