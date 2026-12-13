package s3store

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strings"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/m-ice/NewIM/server/media"
	"github.com/m-ice/NewIM/server/media/internal/objectio"
)

var _ media.ObjectDisposer = (*Store)(nil)

// Maintenance requires an unversioned bucket with conditional delete support.
// A delete marker alone would leave prior versions accessible.
func (s *Store) unversioned(ctx context.Context) bool {
	version, err := s.client.GetBucketVersioning(ctx, &s3.GetBucketVersioningInput{Bucket: &s.bucket})
	return err == nil && version != nil && version.Status == "" && version.MFADelete == ""
}

// Only a missing key is conclusive. A missing bucket or generic proxy 404 is not.
func (s *Store) lookup(ctx context.Context, key string) (*s3.GetObjectOutput, error) {
	object, err := s.client.GetObject(ctx, &s3.GetObjectInput{Bucket: &s.bucket, Key: &key})
	var missing *types.NoSuchKey
	if responseStatus(err) == http.StatusNotFound && errors.As(err, &missing) {
		return nil, nil
	}
	if err != nil || object == nil || object.Body == nil {
		return nil, unavailable()
	}
	return object, nil
}

func (s *Store) RemoveVerified(ctx context.Context, key string, expected media.ObjectInfo) error {
	if s == nil || ctx == nil || !objectio.ValidKey(key) || !media.ValidObjectInfo(expected) {
		return media.Fail(media.MediaInvalidInput)
	}
	if !s.acquire(ctx) {
		return unavailable()
	}
	defer s.release()
	if !s.unversioned(ctx) {
		return unavailable()
	}
	object, err := s.lookup(ctx, key)
	if err != nil || object == nil {
		return err
	}
	etag := aws.ToString(object.ETag)
	if object.VersionId != nil || aws.ToBool(object.DeleteMarker) || len(etag) < 3 || etag[0] != '"' ||
		etag[len(etag)-1] != '"' || strings.ContainsAny(etag[1:len(etag)-1], "\",*\r\n") {
		_ = object.Body.Close()
		return unavailable()
	}
	info, err := objectio.Inspect(ctx, io.Discard, object.Body)
	if object.Body.Close() != nil || err != nil {
		return unavailable()
	}
	if info != expected {
		return media.Fail(media.MediaConflict)
	}
	deleted, err := s.client.DeleteObject(ctx, &s3.DeleteObjectInput{Bucket: &s.bucket, Key: &key, IfMatch: object.ETag})
	if err != nil || deleted == nil || deleted.VersionId != nil || aws.ToBool(deleted.DeleteMarker) {
		return unavailable()
	}
	return s.absent(ctx, key)
}

func (s *Store) ConfirmAbsent(ctx context.Context, key string) error {
	if s == nil || ctx == nil || !objectio.ValidKey(key) {
		return media.Fail(media.MediaInvalidInput)
	}
	if !s.acquire(ctx) {
		return unavailable()
	}
	defer s.release()
	return s.absent(ctx, key)
}

func (s *Store) absent(ctx context.Context, key string) error {
	if !s.unversioned(ctx) {
		return unavailable()
	}
	object, err := s.lookup(ctx, key)
	if object != nil {
		_ = object.Body.Close()
		return media.Fail(media.MediaConflict)
	}
	return err
}
