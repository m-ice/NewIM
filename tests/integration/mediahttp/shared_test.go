//go:build integration

package mediahttp_test

import (
	"bytes"
	"crypto/sha256"
	"net/http"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	protocol "github.com/m-ice/NewIM/core/protocol/go"
	"github.com/m-ice/NewIM/server/auth/session"
	"github.com/m-ice/NewIM/server/media"
	"github.com/m-ice/NewIM/server/media/localfs"
	authstore "github.com/m-ice/NewIM/server/storage/authsession"
	assets "github.com/m-ice/NewIM/server/storage/media"
	users "github.com/m-ice/NewIM/server/storage/user"
	"github.com/m-ice/NewIM/server/user"
)

func TestSharedMediaDownload(t *testing.T) {
	f := openFixture(t)
	root := filepath.Join(t.TempDir(), "objects")
	gateway := f.gateway(root, nil)
	owner := f.newAccount("shared_owner")
	peer := f.newAccount("shared_peer")
	stranger := f.newAccount("shared_stranger")
	conversation := f.direct(gateway, owner, "shared_peer")
	data := []byte("synthetic delivered image")
	intent := intentForBytes(conversation, data)
	grant := f.grant(gateway, owner, intent)
	meta := f.completed(gateway, owner, grant, intent, bytes.NewReader(data), int64(len(data)))
	payload, err := protocol.EncodeMediaPayload(meta)
	must(t, err)
	ack(t, f.message(gateway, owner, conversation, "sent_media", "media", payload))
	f.requireDownload(gateway, peer, meta, 0)

	// Upgrade the populated legacy HTTP fixture with the normal migration ledger.
	cmd := exec.CommandContext(f.ctx, "psql", "-X", "-w", "-v", "ON_ERROR_STOP=1", "-d", testDSN, "-f", "/tmp/media-upgrade.sql")
	must(t, cmd.Run())
	testMediaSchemaAccess(t, f)
	auth, err := authstore.Open(f.ctx, authstore.Config{DSN: testDSN, AllowLocalSocket: true, AdmissionRequired: true})
	must(t, err)
	defer auth.Close()
	_, err = auth.AccountCancellation(f.ctx, user.CancellationRequest{UserID: "shared_owner", RequestID: "close", Action: user.ApplyCancellation})
	must(t, err)
	_, err = f.db.Exec(f.ctx, `UPDATE newim.im_account_cancellations SET requested_at=now()-interval '31 days' WHERE user_id='shared_owner';
        INSERT INTO newim.im_retention_rules VALUES ('media',86400)`)
	must(t, err)
	var grantID string
	must(t, f.db.QueryRow(f.ctx, `UPDATE newim.im_media_assets SET completed_at=now()-interval '32 days',
        upload_expires_at=now()-interval '32 days' WHERE media_key=$1 RETURNING upload_grant_id`, meta.MediaKey).Scan(&grantID))

	repo, err := assets.Open(f.ctx, assets.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer repo.Close()
	var objects media.ObjectDisposer
	if f.objects != nil {
		objects = fixtureS3Store(t, f.objects)
	} else {
		disk, err := localfs.Open(root)
		must(t, err)
		defer disk.Close()
		objects = disk
	}
	state, err := repo.DisposeExpired(f.ctx, objects, "shared_owner", "close", meta.MediaKey)
	must(t, err)
	if state != assets.Shared {
		t.Fatalf("unexpected media disposition %q", state)
	}
	accounts, err := users.Open(f.ctx, users.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer accounts.Close()
	result, err := accounts.ClearExpiredPrivateData(f.ctx, "shared_owner", "close")
	must(t, err)
	if result != users.Cleared {
		t.Fatalf("upload credential still linked: %s", result)
	}
	if _, err = repo.LoadGrant(f.ctx, grantID); media.ErrorCode(err) != media.MediaNotFound {
		t.Fatal("old upload grant is still available")
	}
	if _, err = repo.LoadReadyAsset(f.ctx, meta.MediaKey); media.ErrorCode(err) != media.MediaNotFound {
		t.Fatal("shared object has an upload identity")
	}

	restarted := f.gateway(root, nil)
	f.requireDownload(restarted, peer, meta, 0)
	body := map[string]string{"mediaKey": meta.MediaKey}
	f.post(restarted, downloadPath, stranger, body).requireError(t, http.StatusForbidden, "MEDIA_UNAUTHORIZED")
	f.post(restarted, downloadPath, owner, body).requireError(t, http.StatusUnauthorized, "AUTH_INVALID_TOKEN")
	f.message(restarted, peer, conversation, "reuse_media", "media", payload).requireError(t, http.StatusForbidden, "SEND_UNAUTHORIZED")

	// Force the extremely rare key collision through the actual grant transaction.
	var sessionID, tokenID string
	must(t, f.db.QueryRow(f.ctx, `SELECT s.session_id,t.token_id FROM newim.im_sessions s
        JOIN newim.im_auth_tokens t USING(session_id) WHERE s.user_id='shared_peer'`).Scan(&sessionID, &tokenID))
	identity, err := session.NewConnectionIdentity("shared_peer", "phone", sessionID, "conn", tokenID)
	must(t, err)
	err = repo.BeginUpload(f.ctx, time.Now(), identity, conversation, func() (media.Grant, error) {
		return media.Grant{MediaKey: meta.MediaKey, OwnerUserID: identity.UserID(), DeviceID: identity.DeviceID(),
			SessionID: sessionID, ConnectionID: "conn", TokenID: tokenID, ConversationID: conversation,
			State: media.StatePending, Kind: meta.Kind, ContentType: meta.ContentType, DeclaredSize: int64(len(data)),
			SHA256: sha256.Sum256(data), GrantID: "11223344556677889900aabbccddeeff",
			GrantDigest: sha256.Sum256([]byte("other grant")), ExpiresAt: time.Now().Add(time.Minute)}, nil
	})
	if media.ErrorCode(err) != media.MediaGrantCollision {
		t.Fatalf("reissuing shared key: %v", err)
	}
	f.requireDownload(restarted, peer, meta, 0)
	restarted.requireRedacted(t, owner, peer, stranger, grant.UploadToken, string(data))
}

// Use a separate role inside the disposable database. Grant only the columns
// needed to read key reservations and verify shared downloads.
func testMediaSchemaAccess(t *testing.T, f *fixture) {
	exec := func(sql string) {
		t.Helper()
		_, err := f.db.Exec(f.ctx, sql)
		must(t, err)
	}
	exec(`CREATE ROLE media_reader LOGIN;
        GRANT USAGE ON SCHEMA newim TO media_reader;
        GRANT SELECT ON newim.im_media_assets TO media_reader`)
	dsn := strings.Replace(testDSN, "user=newim_test", "user=media_reader", 1)
	reader, err := assets.Open(f.ctx, assets.Config{DSN: dsn, AllowLocalSocket: true})
	must(t, err)
	defer reader.Close()
	unavailable := func(name string) {
		t.Helper()
		if err := reader.CheckSchema(f.ctx); media.ErrorCode(err) != media.MediaStorageUnavailable {
			t.Fatalf("missing %s access: got %v", name, err)
		}
	}
	unavailable("migration")
	exec(`GRANT USAGE ON SCHEMA newim_meta TO media_reader;
        GRANT SELECT(version) ON newim_meta.migrations TO media_reader`)
	unavailable("disposal")
	exec("GRANT SELECT(media_key) ON newim.im_media_disposals TO media_reader")
	unavailable("shared")
	exec("GRANT SELECT(media_key,conversation_id,size_bytes,sha256) ON newim.im_shared_media TO media_reader")
	must(t, reader.CheckSchema(f.ctx))
	exec("REVOKE SELECT(sha256) ON newim.im_shared_media FROM media_reader")
	unavailable("digest")
	exec("GRANT SELECT(sha256) ON newim.im_shared_media TO media_reader")
	must(t, reader.CheckSchema(f.ctx))
}
