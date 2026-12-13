//go:build integration

package user_test

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/m-ice/NewIM/server/gateway"
	store "github.com/m-ice/NewIM/server/storage/user"
	"github.com/m-ice/NewIM/server/user"
	"github.com/m-ice/NewIM/server/userhttp"
)

type delayedBody struct {
	io.ReadCloser
	beforeRead func()
}

func (b *delayedBody) Read(buf []byte) (int, error) {
	if b.beforeRead != nil {
		b.beforeRead()
		b.beforeRead = nil
	}
	return b.ReadCloser.Read(buf)
}

// Both handlers authenticate before reading the body. Complete the account
// transitions in that interval, before the write can take any locks.
func postAfterAuth(t *testing.T, h http.Handler, path, token, payload string, beforeRead func()) response {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "https://localhost"+path, strings.NewReader(payload))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	body := &delayedBody{req.Body, beforeRead}
	req.Body = body
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if body.beforeRead != nil {
		t.Fatal("request failed before reading the body")
	}
	return response{status: w.Code, headers: w.Header(), body: w.Body.Bytes()}
}

func testDelayedProfileUpdate(t *testing.T, f *fixture, p *process, repo *store.Repository) {
	service, err := user.NewService(repo)
	must(t, err)
	h, err := userhttp.New(service, f.auth, gateway.NewProfileBudget(10, 10))
	must(t, err)
	token := f.admit("fran", "mobile").Token.RawToken()
	update := func(token, data string, beforeRead func()) response {
		return postAfterAuth(t, h, userhttp.UpdateRoute, token, data, beforeRead)
	}
	update(token, `{"nickname":"before","ex":"keep"}`, nil).requireProfile(t, false)
	var fresh string
	result := update(token, `{"nickname":"delayed","ex":"changed"}`, func() {
		f.cancellation(p, "apply", "fran", "first").requireCancellation(t, "pending")
		f.cancellation(p, "withdraw", "fran", "first").requireCancellation(t, "withdrawn")
		fresh = f.admit("fran", "mobile").Token.RawToken()
	})
	profile, err := repo.Get(f.ctx, "fran")
	must(t, err)
	if profile.Nickname != "before" || profile.Ex != "keep" {
		t.Error("old session changed the profile after withdrawal")
	}
	result.requireError(t, http.StatusUnauthorized, "AUTH_INVALID_TOKEN")
	if result.headers.Get("WWW-Authenticate") != "Bearer" {
		t.Fatal("missing bearer challenge")
	}
	_, err = f.db.Exec(f.ctx, "ALTER TABLE newim.im_account_cancellations RENAME TO unavailable_cancellations")
	must(t, err)
	failed := update(fresh, `{"ex":"lost"}`, nil)
	_, err = f.db.Exec(f.ctx, "ALTER TABLE newim.unavailable_cancellations RENAME TO im_account_cancellations")
	must(t, err)
	failed.requireError(t, http.StatusServiceUnavailable, "USER_STORAGE_UNAVAILABLE")
	got := update(fresh, `{"nickname":"after"}`, nil).requireProfile(t, false)
	if got.Nickname != "after" || got.Ex != "keep" {
		t.Fatal("fresh session could not update the profile")
	}
}
