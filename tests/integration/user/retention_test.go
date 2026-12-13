//go:build integration

package user_test

import (
	"errors"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/m-ice/NewIM/server/auth/session"
	"github.com/m-ice/NewIM/server/storage/conversationsync"
	store "github.com/m-ice/NewIM/server/storage/user"
	"github.com/m-ice/NewIM/server/storage/user/cancellation"
	"github.com/m-ice/NewIM/server/user"
)

func testPrivateCleanup(t *testing.T, f *fixture, server *process, original session.BearerSession) {
	f.admit("bob", "laptop")
	repo, err := store.Open(f.ctx, store.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer repo.Close()
	exec := func(sql string) {
		t.Helper()
		_, err := f.db.Exec(f.ctx, sql)
		must(t, err)
	}
	check := func(id, request string, want store.CleanupState) {
		t.Helper()
		state, err := repo.ClearExpiredPrivateData(f.ctx, id, request)
		must(t, err)
		if state != want {
			t.Fatalf("cleanup state %q want %q", state, want)
		}
	}
	exec(`INSERT INTO newim.im_user_profiles(user_id,nickname) VALUES ('alice','private'),('bob','other');
		INSERT INTO newim.im_conversations(conversation_id) VALUES ('chat');
		INSERT INTO newim.im_conversation_members(conversation_id,user_id) VALUES ('chat','alice'),('chat','bob');
		SELECT newim.persist_message('alice','delivered','chat','shared','text',1,123,convert_to('{}','UTF8'),'event');
		INSERT INTO newim.im_conversation_account_settings(conversation_id,user_id,version,draft)
			SELECT 'chat',user_id,1,convert_to('private draft','UTF8') FROM newim.im_users;
		INSERT INTO newim.im_conversation_sync_accounts(user_id,last_change_seq) VALUES ('alice',1);
		INSERT INTO newim.im_conversation_sync_keys(user_id,conversation_id,first_change_seq) VALUES ('alice','chat',1);
		INSERT INTO newim.im_conversation_sync_changes(user_id,change_seq,conversation_id,kind,latest_seq,
			settings_version,settings_pinned,settings_muted,settings_draft,settings_clear_through_seq)
			VALUES ('alice',1,'chat','upsert',1,1,false,false,convert_to('prior draft','UTF8'),0);
		INSERT INTO newim.im_gateway_handshakes(token_id,nonce_hash,expires_at)
			SELECT token_id,decode(repeat('01',32),'hex'),now() FROM newim.im_auth_tokens;
		INSERT INTO newim.im_gateway_subscriptions(connection_id,user_id,device_id,session_id,token_id,conversation_id,refreshed_at,expires_at)
			SELECT 'conn',s.user_id,s.device_id,t.session_id,t.token_id,'chat',now(),now()+interval '1 minute'
			FROM newim.im_auth_tokens t JOIN newim.im_sessions s USING (session_id) WHERE s.user_id='alice'`)
	if _, err := repo.ClearExpiredPrivateData(f.ctx, "bob", "first"); err != user.NotFound {
		t.Fatalf("incorrect account: %v", err)
	}
	f.cancellation(server, "apply", "bob", "other").requireCancellation(t, "pending")
	check("bob", "other", store.NotDue)
	f.cancellation(server, "withdraw", "bob", "other").requireCancellation(t, "withdrawn")
	check("bob", "other", store.NotDue)

	f.requireCount("SELECT count(*) FROM newim.im_retention_rules", 0)
	exec(`INSERT INTO newim.im_retention_rules VALUES ('media',86400),('message',604800),('recall_audit',30);
		INSERT INTO newim.im_retention_holds VALUES ('alice','case_one','all'),('alice','case_two','message')`)
	check("alice", "first", store.Held)
	exec("DELETE FROM newim.im_retention_holds WHERE hold_id='case_one'")
	check("alice", "first", store.Held)
	checkLockedRetention(t, f)
	exec("DELETE FROM newim.im_retention_holds WHERE hold_id='case_two'")
	exec("ALTER TABLE newim.im_retention_holds RENAME TO unavailable_holds")
	if _, err := repo.ClearExpiredPrivateData(f.ctx, "alice", "first"); err != user.StorageUnavailable {
		t.Fatalf("unavailable holds: %v", err)
	}
	exec("ALTER TABLE newim.unavailable_holds RENAME TO im_retention_holds")
	// The last write fails. User data and credentials must roll back together.
	exec("ALTER TABLE newim.im_account_private_cleanup RENAME TO unavailable_receipts")
	if _, err := repo.ClearExpiredPrivateData(f.ctx, "alice", "first"); err != user.StorageUnavailable {
		t.Fatalf("receipt write: %v", err)
	}
	f.requireCount("SELECT count(*) FROM newim.im_user_profiles", 2)
	f.requireCount("SELECT count(*) FROM newim.im_auth_tokens", 2)
	f.requireCount("SELECT count(*) FROM newim.im_conversation_sync_changes WHERE settings_draft IS NOT NULL", 1)
	exec("ALTER TABLE newim.unavailable_receipts RENAME TO im_account_private_cleanup")
	testUncommittedDraft(t, f, repo)
	check("alice", "first", store.Cleared)
	check("alice", "first", store.Cleared)
	nickname := "late write"
	if _, err := repo.Update(f.ctx, original, user.Patch{Nickname: &nickname}); session.ErrorCode(err) != session.AuthTokenUnknown {
		t.Fatalf("late profile update: %v", err)
	}
	f.requireCount("SELECT count(*) FROM newim.im_account_private_cleanup WHERE user_id='alice' AND request_id='first'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_user_profiles WHERE user_id='alice'", 0)
	f.requireCount("SELECT count(*) FROM newim.im_conversation_account_settings WHERE user_id='alice'", 0)
	f.requireCount("SELECT count(*) FROM newim.im_conversation_sync_changes WHERE user_id='alice' AND settings_draft IS NOT NULL", 0)
	f.requireCount("SELECT count(*) FROM newim.im_gateway_subscriptions", 0)
	f.requireCount("SELECT count(*) FROM newim.im_gateway_handshakes", 1)
	f.requireCount("SELECT count(*) FROM newim.im_auth_tokens t JOIN newim.im_sessions s USING(session_id) WHERE s.user_id='alice'", 0)
	f.requireCount("SELECT count(*) FROM newim.im_messages WHERE server_msg_id='shared'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_user_profiles WHERE user_id='bob' AND nickname='other'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_conversation_account_settings WHERE user_id='bob' AND octet_length(draft)>0", 1)

	// A restored private copy must be reconciled even with an existing receipt.
	exec(`INSERT INTO newim.im_user_profiles(user_id,nickname) VALUES ('alice','restored');
		INSERT INTO newim.im_push_tokens(user_id,device_id,provider,token_ciphertext)
			VALUES ('alice','phone','apns',decode('01','hex')),('bob','laptop','apns',decode('02','hex'));
		INSERT INTO newim.im_push_deliveries(event_id,user_id,device_id,session_id,provider,registration_version)
			SELECT 'peer_event',user_id,device_id,session_id,'apns',1 FROM newim.im_sessions`)
	check("alice", "first", store.Cleared)
	f.requireCount("SELECT count(*) FROM newim.im_push_tokens WHERE user_id='alice'", 0)
	f.requireCount("SELECT count(*) FROM newim.im_push_tokens WHERE user_id='bob'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_push_deliveries WHERE user_id='alice' AND status='cancelled'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_push_deliveries WHERE user_id='bob' AND status='pending'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_user_profiles WHERE user_id='alice'", 0)
	f.requireCount("SELECT count(*) FROM newim.im_account_private_cleanup", 1)
	testMediaDependency(t, f, repo, server)
	testMediaDisposal(t, f, repo, server)
	testRemarkCleanup(t, f, server, repo)
	testDelayedProfileUpdate(t, f, server, repo)
	testFriendProfileCleanup(t, f, server, repo)
	testConcurrentFriendCleanup(t, f, server, repo)
	testFormerFriendCleanup(t, f, server, repo)
}

func testUncommittedDraft(t *testing.T, f *fixture, repo *store.Repository) {
	tx, err := f.db.Begin(f.ctx)
	must(t, err)
	defer tx.Rollback(f.ctx)
	must(t, conversationsync.LockSourceMembership(f.ctx, tx))
	_, err = tx.Exec(f.ctx, `SELECT newim.persist_message('bob','reply','chat','peer_msg','text',1,124,convert_to('{}','UTF8'),'peer_event')`)
	must(t, err)
	must(t, conversationsync.RecordSourceSend(f.ctx, tx, "chat", false, true))
	var projected bool
	must(t, tx.QueryRow(f.ctx, `SELECT EXISTS(SELECT 1 FROM newim.im_conversation_sync_changes
		WHERE user_id='alice' AND change_seq>1 AND octet_length(settings_draft)>0)`).Scan(&projected))
	if !projected {
		t.Fatal("peer send did not project a draft")
	}
	// The peer's uncommitted projection holds the account row past the cleanup
	// lock timeout. The retry after commit must clear both old and new copies.
	state, cleanupErr := repo.ClearExpiredPrivateData(f.ctx, "alice", "first")
	must(t, tx.Commit(f.ctx))
	if cleanupErr != user.StorageUnavailable || state != "" {
		var copies int
		must(t, f.db.QueryRow(f.ctx, "SELECT count(*) FROM newim.im_conversation_sync_changes WHERE user_id='alice' AND settings_draft IS NOT NULL").Scan(&copies))
		t.Fatalf("cleanup during peer send: state=%q error=%v remaining drafts=%d", state, cleanupErr, copies)
	}
	f.requireCount("SELECT count(*) FROM newim.im_account_private_cleanup WHERE user_id='alice'", 0)
	f.requireCount("SELECT count(*) FROM newim.im_conversation_account_settings WHERE user_id='alice'", 1)
}

func checkLockedRetention(t *testing.T, f *fixture) {
	tx, err := f.db.Begin(f.ctx)
	must(t, err)
	defer tx.Rollback(f.ctx)
	policy, err := cancellation.LockRetention(f.ctx, tx, "alice")
	must(t, err)
	now := time.Now()
	if !policy.CanPurge(user.Media, now.Add(-24*time.Hour), now) ||
		policy.CanPurge(user.Message, now.Add(-8*24*time.Hour), now) ||
		policy.CanPurge(user.ReportEvidence, now.Add(-365*24*time.Hour), now) ||
		!policy.CanPurge(user.RecallAudit, now.Add(-30*time.Second), now) {
		t.Fatal("wrong policy or hold snapshot")
	}
	other, err := pgx.Connect(f.ctx, testDSN)
	must(t, err)
	defer other.Close(f.ctx)
	for _, table := range []string{"im_retention_rules", "im_retention_holds"} {
		_, err = other.Exec(f.ctx, "BEGIN; LOCK TABLE newim."+table+" IN ROW EXCLUSIVE MODE NOWAIT")
		var dbErr *pgconn.PgError
		if !errors.As(err, &dbErr) || dbErr.Code != "55P03" {
			t.Fatalf("policy modification not serialized: %v", err)
		}
		_, err = other.Exec(f.ctx, "ROLLBACK")
		must(t, err)
	}
}

func testMediaDependency(t *testing.T, f *fixture, repo *store.Repository, server *process) {
	_, err := f.db.Exec(f.ctx, `INSERT INTO newim.im_media_assets(media_key,owner_user_id,device_id,session_id,
		connection_id,token_id,conversation_id,media_kind,content_type,declared_size_bytes,sha256,upload_grant_id,
		upload_grant_digest,upload_expires_at,state)
		SELECT 'asset',s.user_id,s.device_id,s.session_id,'conn',t.token_id,'chat','image','image/png',1,
		decode(repeat('02',32),'hex'),repeat('a',32),decode(repeat('03',32),'hex'),now(),'pending'
		FROM newim.im_auth_tokens t JOIN newim.im_sessions s USING(session_id) WHERE s.user_id='bob'`)
	must(t, err)
	f.cancellation(server, "apply", "bob", "second").requireCancellation(t, "pending")
	_, err = f.db.Exec(f.ctx, `UPDATE newim.im_account_cancellations SET requested_at=now()-interval '31 days'
		WHERE user_id='bob' AND request_id='second'`)
	must(t, err)
	state, err := repo.ClearExpiredPrivateData(f.ctx, "bob", "second")
	must(t, err)
	if state != store.WaitingForMedia {
		t.Fatalf("linked credential state: %s", state)
	}
	f.requireCount("SELECT count(*) FROM newim.im_media_assets", 1)
	f.requireCount("SELECT count(*) FROM newim.im_auth_tokens WHERE revoked_at IS NOT NULL", 1)
	f.requireCount("SELECT count(*) FROM newim.im_account_private_cleanup WHERE user_id='bob'", 0)
}
