//go:build darwin || linux

package localfs

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/m-ice/NewIM/server/media"
)

func TestRemoveVerified(t *testing.T) {
	root := filepath.Join(t.TempDir(), "objects")
	s, err := Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	ctx := t.Context()
	data := []byte("private")
	expected := info(data)
	if _, err = s.PutImmutable(ctx, "asset", bytes.NewReader(data), expected); err != nil {
		t.Fatal(err)
	}
	if err = s.ConfirmAbsent(ctx, "asset"); media.ErrorCode(err) != media.MediaConflict {
		t.Fatalf("existing: %v", err)
	}
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if err = s.RemoveVerified(cancelled, "asset", expected); err == nil {
		t.Fatal("removed with cancelled context")
	}
	if err = s.root.Symlink("asset", "link"); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"../asset", "link", "."} {
		if err = s.RemoveVerified(ctx, key, expected); err == nil {
			t.Fatalf("accepted %q", key)
		}
	}
	if err = s.RemoveVerified(ctx, "asset", info([]byte("another"))); media.ErrorCode(err) != media.MediaConflict {
		t.Fatalf("digest mismatch: %v", err)
	}
	if err = s.root.Link("asset", "alias"); err != nil {
		t.Fatal(err)
	}
	if err = s.RemoveVerified(ctx, "asset", expected); media.ErrorCode(err) != media.MediaConflict {
		t.Fatalf("multiple links: %v", err)
	}
	if err = s.root.Remove("alias"); err != nil {
		t.Fatal(err)
	}
	if got, err := s.root.ReadFile("asset"); err != nil || !bytes.Equal(got, data) {
		t.Fatal("unexpected change to protected object")
	}
	s.syncHook = func() error { return errors.New("failed directory sync") }
	for range 2 {
		if err = s.RemoveVerified(ctx, "asset", expected); media.ErrorCode(err) != media.MediaStorageUnavailable {
			t.Fatalf("lost sync failure: %v", err)
		}
	}
	if _, err = s.root.Lstat("asset"); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("expected unlink before sync")
	}
	s.syncHook = nil
	if err = s.RemoveVerified(ctx, "asset", expected); err != nil {
		t.Fatal(err)
	}
	if err = s.ConfirmAbsent(ctx, "asset"); err != nil {
		t.Fatal(err)
	}
}
