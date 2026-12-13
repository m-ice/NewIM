package s3store

import (
	"bytes"
	"context"
	"encoding/xml"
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

// The SDK treats a blank 2xx response just like an empty versioning
// configuration. Check the wire response before the decoder loses that
// distinction, using the store's existing signed, restricted HTTP client.
type disposalClient struct {
	s3.HTTPClient
	versioning bool
}

func checkResponse(versioning bool) func(*s3.Options) {
	return func(o *s3.Options) { o.HTTPClient = disposalClient{o.HTTPClient, versioning} }
}

func (c disposalClient) Do(req *http.Request) (*http.Response, error) {
	resp, err := c.HTTPClient.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.Header.Values("X-Amz-Version-Id") != nil || resp.Header.Values("X-Amz-Delete-Marker") != nil {
		_ = resp.Body.Close()
		return nil, unavailable()
	}
	if !c.versioning {
		return resp, nil
	}
	const limit = 4096
	body, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if resp.Body.Close() != nil || err != nil || resp.StatusCode != http.StatusOK || len(body) > limit || !emptyVersioning(body) {
		return nil, unavailable()
	}
	resp.Body = io.NopCloser(bytes.NewReader(body))
	return resp, nil
}

func emptyVersioning(body []byte) bool {
	d := xml.NewDecoder(bytes.NewReader(body))
	root, closed := false, false
	for {
		offset := d.InputOffset()
		token, err := d.Token()
		if err != nil {
			return err == io.EOF && closed
		}
		switch v := token.(type) {
		case xml.StartElement:
			if root || len(v.Attr) > 1 || v.Name.Local != "VersioningConfiguration" ||
				(v.Name.Space != "" && v.Name.Space != "http://s3.amazonaws.com/doc/2006-03-01/") {
				return false
			}
			for _, attr := range v.Attr {
				if attr.Name.Space != "" || attr.Name.Local != "xmlns" {
					return false
				}
			}
			root = true
		case xml.EndElement:
			closed = true
		case xml.CharData:
			if len(bytes.TrimSpace(v)) != 0 {
				return false
			}
		case xml.ProcInst:
			if offset != 0 || v.Target != "xml" {
				return false
			}
		default:
			return false
		}
	}
}

// Maintenance requires an unversioned bucket with conditional delete support.
// A delete marker alone would leave prior versions accessible.
func (s *Store) unversioned(ctx context.Context) bool {
	version, err := s.client.GetBucketVersioning(ctx, &s3.GetBucketVersioningInput{Bucket: &s.bucket}, checkResponse(true))
	return err == nil && version != nil && version.Status == "" && version.MFADelete == ""
}

// Only a missing key is conclusive. A missing bucket or generic proxy 404 is not.
func (s *Store) lookup(ctx context.Context, key string) (*s3.GetObjectOutput, error) {
	object, err := s.client.GetObject(ctx, &s3.GetObjectInput{Bucket: &s.bucket, Key: &key}, checkResponse(false))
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
	deleted, err := s.client.DeleteObject(ctx, &s3.DeleteObjectInput{Bucket: &s.bucket, Key: &key, IfMatch: object.ETag}, checkResponse(false))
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
