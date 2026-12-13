//go:build darwin || linux

package localfs

import (
	"context"
	"os"
	"syscall"

	"github.com/m-ice/NewIM/server/media"
	"github.com/m-ice/NewIM/server/media/internal/objectio"
)

var _ media.ObjectDisposer = (*Store)(nil)

// RemoveVerified requires exclusive ownership of the immutable directory.
// A second hard link could leave a copy behind after the name is removed.
func (s *Store) RemoveVerified(ctx context.Context, key string, expected media.ObjectInfo) error {
	if s == nil || s.root == nil || ctx == nil || !objectio.ValidKey(key) || !media.ValidObjectInfo(expected) {
		return media.Fail(media.MediaInvalidInput)
	}
	exists, err := s.objectExists(key)
	if err != nil || ctx.Err() != nil {
		return media.Fail(media.MediaStorageUnavailable)
	}
	if !exists {
		return s.ConfirmAbsent(ctx, key)
	}
	file, err := s.openVerified(ctx, key, expected)
	if err != nil {
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return media.Fail(media.MediaStorageUnavailable)
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	current, err := s.root.Lstat(key)
	if !ok || stat.Nlink != 1 || err != nil || !os.SameFile(info, current) {
		return media.Fail(media.MediaConflict)
	}
	if ctx.Err() != nil || s.root.Remove(key) != nil {
		return media.Fail(media.MediaStorageUnavailable)
	}
	return s.ConfirmAbsent(ctx, key)
}

func (s *Store) ConfirmAbsent(ctx context.Context, key string) error {
	if s == nil || s.root == nil || ctx == nil || !objectio.ValidKey(key) {
		return media.Fail(media.MediaInvalidInput)
	}
	// A previous attempt may have unlinked the file but failed to sync.
	if ctx.Err() != nil || s.syncRoot() != nil {
		return media.Fail(media.MediaStorageUnavailable)
	}
	exists, err := s.objectExists(key)
	if err != nil || ctx.Err() != nil {
		return media.Fail(media.MediaStorageUnavailable)
	}
	if exists {
		return media.Fail(media.MediaConflict)
	}
	return nil
}
