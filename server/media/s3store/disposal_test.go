package s3store

import (
	"crypto/sha256"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/m-ice/NewIM/server/media"
)

func TestEmptyVersioning(t *testing.T) {
	for _, doc := range []string{
		"<VersioningConfiguration/>",
		`<?xml version="1.0" encoding="UTF-8"?>
<VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
</VersioningConfiguration>`,
	} {
		if !emptyVersioning([]byte(doc)) {
			t.Fatal("valid empty versioning response rejected")
		}
	}
	for _, doc := range []string{
		"<VersioningConfiguration>",
		"<VersioningConfiguration>unknown</VersioningConfiguration>",
		`<VersioningConfiguration Status="Enabled"/>`,
		`<VersioningConfiguration xmlns="urn:other" xmlns=""/>`,
		`<?xml version="1.0"?><?xml version="1.0"?><VersioningConfiguration/>`,
	} {
		if emptyVersioning([]byte(doc)) {
			t.Fatal("ambiguous versioning response accepted")
		}
	}
}

func TestDisposalRequiresConfirmedRemoval(t *testing.T) {
	const body = "test object"
	info := media.ObjectInfo{Size: int64(len(body)), SHA256: sha256.Sum256([]byte(body))}
	for _, tc := range []struct {
		name    string
		deletes int32
	}{
		{"empty 200", 0}, {"no content", 0}, {"wrong root", 0}, {"empty status", 0}, {"unknown element", 0},
		{"unknown namespace", 0}, {"trailing root", 0}, {"oversize", 0}, {"missing with marker", 0}, {"missing with version", 0},
		{"enabled", 0}, {"suspended", 0}, {"permission denied", 0}, {"unknown bucket", 0},
		{"generic 404", 0}, {"versioned object", 0}, {"invalid tag", 0}, {"no tag", 0},
		{"stale revision", 1}, {"delete marker", 1}, {"still present", 1}, {"lost response", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var deletes atomic.Int32
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch {
				case r.Method == http.MethodGet && r.URL.Query().Has("versioning"):
					switch tc.name {
					case "empty 200":
						w.WriteHeader(http.StatusOK)
					case "no content":
						w.WriteHeader(http.StatusNoContent)
					case "wrong root":
						io.WriteString(w, "<Unexpected/>")
					case "empty status":
						io.WriteString(w, "<VersioningConfiguration><Status/></VersioningConfiguration>")
					case "unknown element":
						io.WriteString(w, "<VersioningConfiguration><Unknown/></VersioningConfiguration>")
					case "unknown namespace":
						io.WriteString(w, `<VersioningConfiguration xmlns="urn:other"/>`)
					case "trailing root":
						io.WriteString(w, "<VersioningConfiguration/><Other/>")
					case "oversize":
						io.WriteString(w, "<VersioningConfiguration/>"+strings.Repeat(" ", 4097))
					case "enabled":
						io.WriteString(w, "<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>")
					case "suspended":
						io.WriteString(w, "<VersioningConfiguration><Status>Suspended</Status></VersioningConfiguration>")
					case "permission denied":
						w.WriteHeader(http.StatusForbidden)
					default:
						io.WriteString(w, "<VersioningConfiguration/>")
					}
				case r.Method == http.MethodGet && r.URL.Path == "/private-objects/key":
					switch tc.name {
					case "missing with marker", "missing with version":
						if tc.name == "missing with marker" {
							w.Header().Set("X-Amz-Delete-Marker", "true")
						} else {
							w.Header().Set("X-Amz-Version-Id", "old")
						}
						w.WriteHeader(http.StatusNotFound)
						io.WriteString(w, "<Error><Code>NoSuchKey</Code></Error>")
						return
					case "generic 404", "unknown bucket":
						w.WriteHeader(http.StatusNotFound)
						if tc.name == "unknown bucket" {
							io.WriteString(w, "<Error><Code>NoSuchBucket</Code></Error>")
						}
						return
					case "versioned object":
						w.Header().Set("X-Amz-Version-Id", "old")
					case "invalid tag":
						w.Header().Set("ETag", "*")
					case "no tag":
					default:
						w.Header().Set("ETag", `"revision"`)
					}
					io.WriteString(w, body)
				case r.Method == http.MethodDelete && r.URL.Path == "/private-objects/key":
					deletes.Add(1)
					if r.Header.Get("If-Match") != `"revision"` {
						t.Error("missing exact precondition")
					}
					switch tc.name {
					case "stale revision":
						w.WriteHeader(http.StatusPreconditionFailed)
					case "lost response":
						w.WriteHeader(http.StatusServiceUnavailable)
					default:
						if tc.name == "delete marker" {
							w.Header().Set("X-Amz-Delete-Marker", "true")
						}
						w.WriteHeader(http.StatusNoContent)
					}
				default:
					t.Error("unexpected request")
					w.WriteHeader(http.StatusBadRequest)
				}
			}))
			defer server.Close()
			client := s3.New(s3.Options{Region: "us-east-1", Credentials: aws.AnonymousCredentials{}, Retryer: aws.NopRetryer{},
				HTTPClient: server.Client(), BaseEndpoint: &server.URL, UsePathStyle: true})
			s := &Store{client: client, bucket: "private-objects", transfers: make(chan struct{}, 1)}
			if err := s.RemoveVerified(t.Context(), "key", info); err == nil || deletes.Load() != tc.deletes || len(s.transfers) != 0 {
				t.Errorf("error=%v delete requests=%d transfers=%d", err, deletes.Load(), len(s.transfers))
			}
			if err := s.ConfirmAbsent(t.Context(), "key"); err == nil {
				t.Error("ambiguous absence accepted")
			}
		})
	}
}
