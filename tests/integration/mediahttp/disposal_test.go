//go:build integration

package mediahttp_test

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"net/http"
	"path/filepath"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/m-ice/NewIM/server/media"
	"github.com/m-ice/NewIM/server/media/s3store"
)

func fixtureS3Store(t *testing.T, cfg *s3Fixture) *s3store.Store {
	t.Helper()
	if cfg == nil || cfg.Bucket != "newim-media-fixture" || cfg.Endpoint != "https://objects.newim.test:8443" {
		t.Fatal("requires isolated S3 fixture")
	}
	t.Setenv("AWS_ACCESS_KEY_ID", cfg.AccessKey)
	t.Setenv("AWS_SECRET_ACCESS_KEY", cfg.SecretKey)
	t.Setenv("AWS_SESSION_TOKEN", "")
	ctx := t.Context()
	store, err := s3store.Open(ctx, s3store.Config{Region: cfg.Region, Endpoint: cfg.Endpoint, Bucket: cfg.Bucket,
		CAFile: cfg.CAFile, StagingRoot: filepath.Join(t.TempDir(), "staging")})
	must(t, err)
	t.Cleanup(func() { _ = store.Close() })
	return store
}

func TestMediaS3Disposal(t *testing.T) {
	cfg := readS3Fixture(t)
	store := fixtureS3Store(t, cfg)
	ctx := t.Context()
	key := "disposal-" + rand.Text()
	data := []byte("synthetic private object")
	info := media.ObjectInfo{Size: int64(len(data)), SHA256: sha256.Sum256(data)}
	_, err := store.PutImmutable(ctx, key, bytes.NewReader(data), info)
	must(t, err)
	wrong := info
	wrong.SHA256[0] ^= 1
	if media.ErrorCode(store.RemoveVerified(ctx, key, wrong)) != media.MediaConflict {
		t.Fatal("accepted a different digest")
	}
	client := cfg.client(t, false)
	bucket := aws.String(cfg.Bucket)
	_, err = client.DeleteObject(ctx, &s3.DeleteObjectInput{Bucket: bucket, Key: &key, IfMatch: aws.String(`"stale-fixture-revision"`)})
	if s3ProbeStatus(err) != http.StatusPreconditionFailed {
		t.Fatal("conditional delete unavailable")
	}
	if media.ErrorCode(store.ConfirmAbsent(ctx, key)) != media.MediaConflict {
		t.Fatal("object disappeared after rejected delete")
	}
	must(t, store.RemoveVerified(ctx, key, info))
	_, err = client.HeadObject(ctx, &s3.HeadObjectInput{Bucket: bucket, Key: &key})
	if s3ProbeStatus(err) != http.StatusNotFound {
		t.Fatal("object remains after deletion")
	}
	must(t, store.RemoveVerified(ctx, key, info))
	must(t, store.ConfirmAbsent(ctx, key))
}
