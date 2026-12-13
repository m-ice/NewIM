//go:build integration

package user_test

import (
	"testing"
	"time"

	"github.com/m-ice/NewIM/server/friend"
	friends "github.com/m-ice/NewIM/server/storage/friend"
	store "github.com/m-ice/NewIM/server/storage/user"
	"github.com/m-ice/NewIM/server/user"
)

func testRemarkCleanup(t *testing.T, f *fixture, p *process, accounts *store.Repository) {
	ctx := f.ctx
	f.admit("dana", "phone")
	f.admit("erin", "phone")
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
	_, err = repo.Remark(ctx, "erin", "dana", "peer note")
	must(t, err)
	_, err = repo.Remark(ctx, "dana", "erin", "first note")
	must(t, err)
	f.cancellation(p, "apply", "dana", "cancel").requireCancellation(t, "pending")
	reject := func() {
		t.Helper()
		if _, err := repo.Remark(ctx, "dana", "erin", "late"); err != friend.NotFound {
			t.Errorf("late remark result: %v", err)
		}
	}
	reject()
	f.cancellation(p, "withdraw", "dana", "cancel").requireCancellation(t, "withdrawn")
	f.admit("dana", "other")
	_, err = repo.Remark(ctx, "dana", "erin", "second note")
	must(t, err)
	before, err := repo.Changes(ctx, "dana", 0, 50)
	must(t, err)
	cancelWhileUpdatingRemark(t, f, p, repo)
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

// Stop the application after it locks the account. Observe the two blocked
// transactions before releasing the lock, so the old update must wait.
func cancelWhileUpdatingRemark(t *testing.T, f *fixture, p *process, repo *friends.Repository) {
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
		_, err := repo.Remark(f.ctx, "dana", "erin", "concurrent")
		updated <- err
	}()
	waiter(cancelling)
	must(t, tx.Commit(f.ctx))
	(<-application).requireCancellation(t, "pending")
	if err := <-updated; err != friend.NotFound {
		t.Fatalf("concurrent remark: %v", err)
	}
}
