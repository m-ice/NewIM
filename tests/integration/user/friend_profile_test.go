//go:build integration

package user_test

import (
	"testing"

	"github.com/m-ice/NewIM/server/friend"
	friends "github.com/m-ice/NewIM/server/storage/friend"
	store "github.com/m-ice/NewIM/server/storage/user"
	"github.com/m-ice/NewIM/server/user"
)

func testFriendProfileCleanup(t *testing.T, f *fixture, p *process, accounts *store.Repository) {
	ctx := f.ctx
	repo, err := friends.Open(ctx, friends.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer repo.Close()
	exec := func(sql string) {
		t.Helper()
		_, err := f.db.Exec(ctx, sql)
		must(t, err)
	}
	changes := func(owner string, after int64) friend.ChangePage {
		t.Helper()
		page, err := repo.Changes(ctx, owner, after, 50)
		must(t, err)
		return page
	}
	token := f.admit("jo", "mobile").Token.RawToken()
	jo, err := f.auth.AuthenticateBearer(ctx, token)
	must(t, err)
	addFriend := func(owner string) {
		t.Helper()
		peer, err := f.auth.AuthenticateBearer(ctx, f.admit(owner, "mobile").Token.RawToken())
		must(t, err)
		_, err = repo.Apply(ctx, "jo", friend.ApplyRequest{RequestID: owner, PeerID: owner, Message: "hello"})
		must(t, err)
		_, err = repo.Respond(ctx, owner, friend.ResponseRequest{ApplicantID: "jo", RequestID: owner, Decision: "accept"})
		must(t, err)
		_, err = repo.Remark(ctx, peer, "jo", "keep")
		must(t, err)
	}
	// This peer sees the profile through a full list, never through a snapshot.
	addFriend("kai")
	name, face, extra := "old name", "https://example.invalid/face", "private"
	_, err = accounts.Update(ctx, jo, user.Patch{Nickname: &name, FaceURL: &face, Ex: &extra})
	must(t, err)
	kai, err := repo.List(ctx, "kai", friend.ListRequest{})
	must(t, err)
	if len(kai.Items) != 1 || kai.Items[0].Profile.Nickname != name {
		t.Fatal("full list did not contain the updated profile")
	}
	addFriend("lee")
	addFriend("kim")
	removed, err := repo.Remove(ctx, "kim", "jo")
	must(t, err)
	if !removed {
		t.Fatal("expected an existing edge")
	}
	lee := changes("lee", 0).LatestRevision
	kim := changes("kim", 0).LatestRevision
	f.cancellation(p, "apply", "jo", "last").requireCancellation(t, "pending")
	exec("UPDATE newim.im_account_cancellations SET requested_at=now()-interval '31 days' WHERE user_id='jo'")
	// Even a removed relationship can have a protected historical copy.
	exec("INSERT INTO newim.im_retention_holds VALUES ('kim','history','all')")
	state, err := accounts.ClearExpiredPrivateData(ctx, "jo", "last")
	must(t, err)
	if state != store.Held {
		t.Fatalf("held snapshot cleanup state %q", state)
	}
	exec("DELETE FROM newim.im_retention_holds WHERE user_id='kim'")
	exec("ALTER TABLE newim.im_account_private_cleanup RENAME TO pending_receipts")
	if _, err = accounts.ClearExpiredPrivateData(ctx, "jo", "last"); err != user.StorageUnavailable {
		t.Fatalf("receipt failure: %v", err)
	}
	exec("ALTER TABLE newim.pending_receipts RENAME TO im_account_private_cleanup")
	f.requireCount("SELECT count(*) FROM newim.im_user_profiles WHERE user_id='jo'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_friend_sync_changes WHERE peer_id='jo' AND payload #>> '{profile,nickname}'='old name'", 4)
	if changes("lee", lee).LatestRevision != lee {
		t.Fatal("failed cleanup advanced the revision")
	}

	cleanup := func() {
		t.Helper()
		state, err := accounts.ClearExpiredPrivateData(ctx, "jo", "last")
		must(t, err)
		if state != store.Cleared {
			t.Fatalf("profile cleanup state %q", state)
		}
	}
	cleanup()
	cleanup()
	blank := user.Profile{UserID: "jo"}
	for _, owner := range []string{"lee", "kim"} {
		for _, change := range changes(owner, 0).Items {
			if change.Edge != nil && change.Edge.Profile != blank {
				t.Errorf("profile visible in %s history at revision %d", owner, change.Revision)
			}
			if change.Application != nil && change.Application.Message != "hello" {
				t.Fatal("changed shared application")
			}
		}
	}
	if page := changes("kim", kim); page.LatestRevision != kim || len(page.Items) != 0 {
		t.Fatal("removed friend received a new update")
	}
	page := changes("lee", lee)
	if page.LatestRevision != lee+1 || len(page.Items) != 1 {
		t.Fatalf("profile cleanup sent %d updates, want one", len(page.Items))
	}
	want := friend.Edge{Profile: blank, Remark: "keep"}
	delta := changes("kai", kai.LatestRevision)
	if len(delta.Items) != 1 || delta.Items[0].Edge == nil || *delta.Items[0].Edge != want {
		t.Fatal("profile from the full list was not cleared")
	}
	if edge := page.Items[0].Edge; edge == nil || *edge != want {
		t.Fatal("incremental profile does not preserve the peer remark")
	}
	list, err := repo.List(ctx, "lee", friend.ListRequest{})
	must(t, err)
	if len(list.Items) != 1 || list.Items[0] != want || list.LatestRevision != page.LatestRevision {
		t.Fatal("full and incremental profiles disagree")
	}

	// Restore only the projections. No profile row remains to drive a retry.
	exec(`UPDATE newim.im_friend_sync_changes SET payload=jsonb_set(payload,'{profile,ex}','"restored"')
		WHERE peer_id='jo' AND owner_id IN ('kim','lee') AND kind='friend_upserted'`)
	cleanup()
	cleanup()
	f.requireCount("SELECT count(*) FROM newim.im_friend_sync_changes WHERE peer_id='jo' AND payload #>> '{profile,ex}'<>''", 0)
	if changes("kai", delta.LatestRevision).LatestRevision != delta.LatestRevision {
		t.Fatal("retry advanced an unaffected revision")
	}
	retry := changes("lee", page.LatestRevision)
	if len(retry.Items) != 1 || retry.Items[0].Edge == nil || *retry.Items[0].Edge != want || changes("kim", kim).LatestRevision != kim {
		t.Fatal("restored snapshots were not reconciled once per live edge")
	}
	f.requireCount("SELECT count(*) FROM newim.im_account_private_cleanup WHERE user_id='jo'", 1)
}

// A remark can predate the first non-empty profile. Such an edge requires a
// fresh event even though there is no historical profile to redact.
func testConcurrentFriendCleanup(t *testing.T, f *fixture, p *process, accounts *store.Repository) {
	ctx := f.ctx
	repo, err := friends.Open(ctx, friends.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer repo.Close()
	neo, err := f.auth.AuthenticateBearer(ctx, f.admit("neo", "mobile").Token.RawToken())
	must(t, err)
	pat, err := f.auth.AuthenticateBearer(ctx, f.admit("pat", "mobile").Token.RawToken())
	must(t, err)
	_, err = repo.Apply(ctx, "neo", friend.ApplyRequest{RequestID: "invite", PeerID: "pat"})
	must(t, err)
	_, err = repo.Respond(ctx, "pat", friend.ResponseRequest{ApplicantID: "neo", RequestID: "invite", Decision: "accept"})
	must(t, err)
	_, err = repo.Remark(ctx, neo, "pat", "private")
	must(t, err)
	name := "new"
	_, err = accounts.Update(ctx, pat, user.Patch{Nickname: &name})
	must(t, err)
	for _, id := range []string{"neo", "pat"} {
		f.cancellation(p, "apply", id, "last").requireCancellation(t, "pending")
	}
	_, err = f.db.Exec(ctx, "UPDATE newim.im_account_cancellations SET requested_at=now()-interval '31 days' WHERE user_id IN ('neo','pat')")
	must(t, err)

	// Pause the remark owner after clearing the note, before the receipt.
	// The profile owner must wait for that transaction before reading the edge.
	concurrentCleanup(t, f, accounts, "neo", "pat", "LOCK TABLE newim.im_account_private_cleanup IN SHARE MODE")
	f.requireCount("SELECT count(*) FROM newim.im_account_private_cleanup WHERE user_id IN ('neo','pat')", 2)
	page, err := repo.Changes(ctx, "neo", 0, 50)
	must(t, err)
	for _, change := range page.Items {
		if change.Edge != nil && change.Edge.Remark != "" {
			t.Fatalf("concurrent profile cleanup restored a private remark at revision %d", change.Revision)
		}
	}
}

func concurrentCleanup(t *testing.T, f *fixture, accounts *store.Repository, first, second, barrier string) {
	t.Helper()
	ctx := f.ctx
	tx, err := f.db.Begin(ctx)
	must(t, err)
	defer tx.Rollback(ctx)
	_, err = tx.Exec(ctx, barrier)
	must(t, err)
	type result struct {
		state store.CleanupState
		err   error
	}
	done := make(chan result, 2)
	clearAccount := func(id string) {
		state, err := accounts.ClearExpiredPrivateData(ctx, id, "last")
		done <- result{state, err}
	}
	holder := int32(f.db.PgConn().PID())
	go clearAccount(first)
	owner := waitForBlocked(t, f, tx, holder)
	go clearAccount(second)
	waitForBlocked(t, f, tx, holder, owner)
	must(t, tx.Commit(ctx))
	for range 2 {
		got := <-done
		must(t, got.err)
		if got.state != store.Cleared {
			t.Fatalf("concurrent cleanup state %q", got.state)
		}
	}
}

func testFormerFriendCleanup(t *testing.T, f *fixture, p *process, accounts *store.Repository) {
	ctx := f.ctx
	repo, err := friends.Open(ctx, friends.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer repo.Close()
	left, err := f.auth.AuthenticateBearer(ctx, f.admit("left", "mobile").Token.RawToken())
	must(t, err)
	right, err := f.auth.AuthenticateBearer(ctx, f.admit("right", "mobile").Token.RawToken())
	must(t, err)
	name := "former"
	_, err = accounts.Update(ctx, left, user.Patch{Nickname: &name})
	must(t, err)
	_, err = accounts.Update(ctx, right, user.Patch{Nickname: &name})
	must(t, err)
	_, err = repo.Apply(ctx, "left", friend.ApplyRequest{RequestID: "invite", PeerID: "right"})
	must(t, err)
	_, err = repo.Respond(ctx, "right", friend.ResponseRequest{ApplicantID: "left", RequestID: "invite", Decision: "accept"})
	must(t, err)
	_, err = repo.Remark(ctx, left, "right", "first")
	must(t, err)
	_, err = repo.Remark(ctx, right, "left", "second")
	must(t, err)
	heads := make(map[string]int64)
	for id, peer := range map[string]string{"left": "right", "right": "left"} {
		removed, err := repo.Remove(ctx, id, peer)
		must(t, err)
		if !removed {
			t.Fatal("missing edge")
		}
		page, err := repo.Changes(ctx, id, 0, 50)
		must(t, err)
		heads[id] = page.LatestRevision
		f.cancellation(p, "apply", id, "last").requireCancellation(t, "pending")
	}
	_, err = f.db.Exec(ctx, "UPDATE newim.im_account_cancellations SET requested_at=now()-interval '31 days' WHERE user_id IN ('left','right')")
	must(t, err)
	// Pause after clearing the profile snapshots but before clearing remarks.
	// The second cleanup must wait before rewriting the first owner's history.
	concurrentCleanup(t, f, accounts, "left", "right", "LOCK TABLE newim.im_friend_edges IN SHARE MODE")
	f.requireCount("SELECT count(*) FROM newim.im_account_private_cleanup WHERE user_id IN ('left','right')", 2)
	for id, head := range heads {
		page, err := repo.Changes(ctx, id, 0, 50)
		must(t, err)
		if page.LatestRevision != head || len(page.Items) == 0 || page.Items[len(page.Items)-1].Kind != friend.FriendRemoved {
			t.Fatal("unexpected revision for a former friend")
		}
		for _, change := range page.Items {
			if change.Edge != nil && (change.Edge.Remark != "" || change.Edge.Profile.Nickname != "") {
				t.Fatal("former friend retained a profile or remark")
			}
		}
	}
}
