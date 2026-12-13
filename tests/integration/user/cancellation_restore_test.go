//go:build integration

package user_test

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/m-ice/NewIM/server/media/localfs"
	assets "github.com/m-ice/NewIM/server/storage/media"
	store "github.com/m-ice/NewIM/server/storage/user"
)

const backupPath = "/tmp/user-backup"

// The isolated fixture has no concurrent writers. Capture the object files
// and database before removing the hold or running any disposal.
func backupCancellation(t *testing.T, f *fixture, root string) {
	t.Helper()
	must(t, os.Mkdir(backupPath, 0700))
	must(t, os.Mkdir(filepath.Join(backupPath, "objects"), 0700))
	for _, key := range []string{"private", "unfinished", "sent"} {
		data, err := os.ReadFile(filepath.Join(root, key))
		must(t, err)
		must(t, os.WriteFile(filepath.Join(backupPath, "objects", key), data, 0600))
	}
	dump := exec.CommandContext(f.ctx, "pg_dump", "--dbname", testDSN, "--format=custom", "--no-owner",
		"--file", filepath.Join(backupPath, "database.dump"))
	must(t, dump.Run())
}

// TestUserCancellationRestore runs on a separate volume restored by the suite.
func TestUserCancellationRestore(t *testing.T) {
	f := openFixture(t)
	ctx := f.ctx
	p := f.serverWithCancellation("1", "1")
	f.cancellation(p, "status", "carol", "close").requireCancellation(t, "expired")
	f.cancellation(p, "withdraw", "carol", "close").requireError(t, 409, "USER_CANCELLATION_EXPIRED")

	root := filepath.Join(backupPath, "objects")
	objects, err := localfs.Open(root)
	must(t, err)
	defer objects.Close()
	users, err := store.Open(ctx, store.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer users.Close()
	repo, err := assets.Open(ctx, assets.Config{DSN: testDSN, AllowLocalSocket: true})
	must(t, err)
	defer repo.Close()
	verify := func(key string) {
		t.Helper()
		got, err := os.ReadFile(filepath.Join(root, key))
		must(t, err)
		if !bytes.Equal(got, []byte("fixture")) {
			t.Fatalf("unexpected object %s", key)
		}
	}
	clear := func(want store.CleanupState) {
		t.Helper()
		state, err := users.ClearExpiredPrivateData(ctx, "carol", "close")
		must(t, err)
		if state != want {
			t.Fatalf("private data state %q want %q", state, want)
		}
	}
	dispose := func(key string, want assets.DisposalState) {
		t.Helper()
		state, err := repo.DisposeExpired(ctx, objects, "carol", "close", key)
		must(t, err)
		if state != want {
			t.Fatalf("%s: state %q want %q", key, state, want)
		}
	}

	clear(store.Held)
	for _, key := range []string{"private", "sent", "unfinished"} {
		dispose(key, assets.Retained)
		verify(key)
	}
	f.requireCount("SELECT count(*) FROM newim.im_sessions WHERE user_id='carol' AND revoked_at IS NULL", 0)
	f.requireCount("SELECT count(*) FROM newim.im_auth_tokens WHERE revoked_at IS NOT NULL", 1)
	f.requireCount("SELECT count(*) FROM newim.im_user_profiles WHERE user_id='carol'", 1)
	f.requireCount("SELECT count(*) FROM newim.im_account_private_cleanup WHERE user_id='carol'", 0)
	_, err = f.db.Exec(ctx, "DELETE FROM newim.im_retention_holds WHERE user_id='carol' AND hold_id='pending'")
	must(t, err)
	clear(store.WaitingForMedia)
	for i := 0; i < 2; i++ {
		dispose("private", assets.Disposed)
		dispose("unfinished", assets.Disposed)
		dispose("sent", assets.Shared)
		clear(store.Cleared)
		must(t, objects.ConfirmAbsent(ctx, "private"))
		must(t, objects.ConfirmAbsent(ctx, "unfinished"))
		verify("sent")
		f.requireCount("SELECT count(*) FROM newim.im_auth_tokens", 0)
		f.requireCount("SELECT count(*) FROM newim.im_media_assets WHERE owner_user_id='carol'", 0)
		f.requireCount("SELECT count(*) FROM newim.im_shared_media WHERE media_key='sent'", 1)
		f.requireCount("SELECT count(*) FROM newim.im_messages WHERE server_msg_id='delivered_media'", 1)
		f.requireCount("SELECT count(*) FROM newim.im_user_profiles WHERE user_id='carol'", 0)
		f.requireCount("SELECT count(*) FROM newim.im_account_private_cleanup WHERE user_id='carol'", 1)
		f.requireCount("SELECT count(*) FROM newim.im_media_disposals WHERE user_id='carol'", 2)
	}
}
