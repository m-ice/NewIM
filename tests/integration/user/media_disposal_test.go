//go:build integration

package user_test

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	protocol "github.com/m-ice/NewIM/core/protocol/go"
	"github.com/m-ice/NewIM/server/media"
	"github.com/m-ice/NewIM/server/media/localfs"
	assets "github.com/m-ice/NewIM/server/storage/media"
	store "github.com/m-ice/NewIM/server/storage/user"
)

func testMediaDisposal(t *testing.T, f *fixture, users *store.Repository, server *process) {
	ctx := f.ctx
	root := filepath.Join(t.TempDir(), "objects")
	objects, err := localfs.Open(root)
	must(t, err)
	repo, err := assets.Open(ctx, assets.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer func() { objects.Close(); repo.Close() }()
	exec := func(query string, args ...any) {
		t.Helper()
		_, err := f.db.Exec(ctx, query, args...)
		must(t, err)
	}
	check := func(owner, request, key string, want assets.DisposalState) {
		t.Helper()
		got, err := repo.DisposeExpired(ctx, objects, owner, request, key)
		must(t, err)
		if got != want {
			t.Fatalf("%s: state %q want %q", key, got, want)
		}
	}
	failed := func(owner, request, key string, code media.Code) {
		t.Helper()
		state, err := repo.DisposeExpired(ctx, objects, owner, request, key)
		if state != "" || media.ErrorCode(err) != code {
			t.Fatalf("%s: got %q, %v want %s", key, state, err, code)
		}
	}
	// A pending grant can have no object at all.
	check("bob", "second", "asset", assets.Retained)
	exec("UPDATE newim.im_media_assets SET upload_expires_at=now()-interval '2 days' WHERE media_key='asset'")
	check("bob", "other", "asset", assets.Retained)
	failed("alice", "first", "asset", media.MediaNotFound)
	exec("DELETE FROM newim.im_retention_rules WHERE category='media'")
	check("bob", "second", "asset", assets.Retained)
	exec("INSERT INTO newim.im_retention_rules VALUES ('media',86400); INSERT INTO newim.im_retention_holds VALUES ('bob','case','media')")
	check("bob", "second", "asset", assets.Retained)
	f.requireCount("SELECT count(*) FROM newim.im_media_disposals", 0)
	exec("DELETE FROM newim.im_retention_holds WHERE user_id='bob'")
	check("bob", "second", "asset", assets.Disposed)
	state, err := users.ClearExpiredPrivateData(ctx, "bob", "second")
	must(t, err)
	if state != store.Cleared {
		t.Fatal("unshared grant still blocks credential cleanup")
	}
	f.requireCount("SELECT count(*) FROM newim.im_auth_tokens", 0)

	f.admit("carol", "phone")
	data := []byte("fixture")
	info := media.ObjectInfo{Size: int64(len(data)), SHA256: sha256.Sum256(data)}
	put := func(key string) {
		t.Helper()
		_, err := objects.PutImmutable(ctx, key, bytes.NewReader(data), info)
		must(t, err)
	}
	exec("INSERT INTO newim.im_conversation_members(conversation_id,user_id) VALUES ('chat','carol')")
	for _, key := range []string{"private", "sent", "unfinished"} {
		exec(`INSERT INTO newim.im_media_assets(media_key,owner_user_id,device_id,session_id,connection_id,token_id,
            conversation_id,media_kind,content_type,declared_size_bytes,actual_size_bytes,sha256,upload_grant_id,
            upload_grant_digest,upload_expires_at,completed_at,state)
            SELECT $1::text,s.user_id,s.device_id,s.session_id,'conn',t.token_id,'chat','image','image/png',$2,$2,$3,
                left(encode(sha256(convert_to($1,'UTF8')),'hex'),32),sha256(convert_to($1,'UTF8')),now()-interval '2 days',now()-interval '3 days','ready'
            FROM newim.im_auth_tokens t JOIN newim.im_sessions s USING(session_id) WHERE s.user_id='carol'`, key, info.Size, info.SHA256[:])
		put(key)
	}
	exec("UPDATE newim.im_media_assets SET state='pending',completed_at=NULL,actual_size_bytes=NULL WHERE media_key='unfinished'")
	exec("INSERT INTO newim.im_user_profiles(user_id,nickname) VALUES ('carol','private')")
	f.cancellation(server, "apply", "carol", "close").requireCancellation(t, "pending")
	check("carol", "close", "private", assets.Retained)
	exec("UPDATE newim.im_account_cancellations SET requested_at=now()-interval '31 days' WHERE user_id='carol'")
	payload, err := protocol.EncodeMediaPayload(protocol.MediaMetadata{MediaKey: "sent", Kind: "image", ContentType: "image/png",
		Size: fmt.Sprint(len(data)), SHA256: fmt.Sprintf("%x", info.SHA256)})
	must(t, err)
	tx, err := f.db.Begin(ctx)
	must(t, err)
	defer tx.Rollback(ctx)
	_, err = tx.Exec(ctx, `SELECT newim.persist_message('carol','send','chat','delivered_media','media',1,125,$1,'sent_event')`, payload)
	must(t, err)
	failed("carol", "close", "sent", media.MediaStorageUnavailable)
	must(t, tx.Commit(ctx))
	exec("INSERT INTO newim.im_retention_holds VALUES ('carol','pending','all')")
	check("carol", "close", "sent", assets.Retained)
	backupCancellation(t, f, root)
	exec("DELETE FROM newim.im_retention_holds WHERE user_id='carol'")
	exec(`INSERT INTO newim.im_message_visibility_events(conversation_id,visibility_revision,target_seq,actor_user_id,request_id,action)
        SELECT conversation_id,1,conversation_seq,'carol','recall_sent','recall' FROM newim.im_messages WHERE server_msg_id='delivered_media'`)
	exec("UPDATE newim.im_media_assets SET sha256=decode(repeat('00',32),'hex') WHERE media_key='sent'")
	check("carol", "close", "sent", assets.Retained)
	exec("UPDATE newim.im_media_assets SET sha256=$1 WHERE media_key='sent'", info.SHA256[:])
	exec("ALTER TABLE newim.im_shared_media ADD CONSTRAINT fixture_fault CHECK (false)")
	failed("carol", "close", "sent", media.MediaStorageUnavailable)
	f.requireCount("SELECT count(*) FROM newim.im_media_assets WHERE media_key='sent'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_shared_media", 0)
	exec("ALTER TABLE newim.im_shared_media DROP CONSTRAINT fixture_fault")
	check("carol", "close", "sent", assets.Shared)
	sent := filepath.Join(root, "sent")
	must(t, os.Rename(sent, sent+".saved"))
	failed("carol", "close", "sent", media.MediaStorageUnavailable)
	must(t, os.Rename(sent+".saved", sent))
	check("carol", "close", "sent", assets.Shared)
	exec("UPDATE newim.im_messages SET schema_version=2 WHERE server_msg_id='delivered_media'")
	check("carol", "close", "private", assets.Retained)
	exec("UPDATE newim.im_messages SET schema_version=1,payload_bytes=convert_to('{}','UTF8') WHERE server_msg_id='delivered_media'")
	check("carol", "close", "private", assets.Retained)
	exec("UPDATE newim.im_messages SET payload_bytes=$1 WHERE server_msg_id='delivered_media'", payload)
	exec("UPDATE newim.im_media_assets SET sha256=decode(repeat('00',32),'hex') WHERE media_key='private'")
	failed("carol", "close", "private", media.MediaConflict)
	exec("UPDATE newim.im_media_assets SET sha256=$1 WHERE media_key='private'", info.SHA256[:])

	// A late database failure leaves no receipt. Reopen both stores and retry.
	exec(`CREATE TABLE newim.fixture_reference (asset newim.identifier REFERENCES newim.im_media_assets DEFERRABLE INITIALLY DEFERRED);
        INSERT INTO newim.fixture_reference VALUES ('private')`)
	failed("carol", "close", "private", media.MediaStorageUnavailable)
	must(t, objects.ConfirmAbsent(ctx, "private"))
	f.requireCount("SELECT count(*) FROM newim.im_media_disposals WHERE user_id='carol'", 0)
	f.requireCount("SELECT count(*) FROM newim.im_media_assets WHERE media_key='private'", 1)
	exec("DROP TABLE newim.fixture_reference")
	must(t, objects.Close())
	repo.Close()
	objects, err = localfs.Open(root)
	must(t, err)
	repo, err = assets.Open(ctx, assets.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	check("carol", "close", "private", assets.Disposed)
	check("carol", "close", "private", assets.Disposed)
	check("carol", "close", "unfinished", assets.Disposed)
	must(t, objects.ConfirmAbsent(ctx, "unfinished"))
	put("private")
	failed("carol", "close", "private", media.MediaConflict)
	for _, key := range []string{"private", "sent"} {
		got, err := os.ReadFile(filepath.Join(root, key))
		if err != nil || !bytes.Equal(got, data) {
			t.Fatalf("protected object %s missing", key)
		}
	}
	f.requireCount("SELECT count(*) FROM newim.im_media_disposals WHERE user_id='carol'", 2)
	f.requireCount("SELECT count(*) FROM newim.im_media_assets WHERE media_key='sent'", 0)
	f.requireCount("SELECT count(*) FROM newim.im_shared_media WHERE media_key='sent'", 1)
	state, err = users.ClearExpiredPrivateData(ctx, "carol", "close")
	must(t, err)
	if state != store.Cleared {
		t.Fatal("shared media still references a revoked credential")
	}
	f.requireCount("SELECT count(*) FROM newim.im_auth_tokens", 0)
}
