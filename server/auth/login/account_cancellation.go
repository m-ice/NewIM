package login

import (
	"net/http"

	"github.com/m-ice/NewIM/server/auth/bearerhttp"
	"github.com/m-ice/NewIM/server/user"
	"github.com/m-ice/NewIM/server/userhttp"
)

const AccountCancellationRoute = "/api/v1/internal/users/cancellation"

func NewAccountCancellationHandler(issuer *IssuerHandler, store user.CancellationStore) (http.Handler, error) {
	if issuer == nil || store == nil {
		return nil, errInvalidIssuerConfig
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, ok := issuer.readTrustedRequestWithLimit(w, r, AccountCancellationRoute, IssuerBodyLimit, string(user.InvalidInput))
		if !ok {
			return
		}
		var request user.CancellationRequest
		if !decodeIdentityFields(raw, map[string]*string{
			"action": &request.Action, "userId": &request.UserID, "requestId": &request.RequestID,
		}) || !request.Valid() {
			userhttp.WriteServiceError(w, user.InvalidInput)
			return
		}
		result, err := store.AccountCancellation(r.Context(), request)
		if err != nil {
			userhttp.WriteServiceError(w, err)
			return
		}
		writeSessionResponse(w, struct {
			Version int `json:"version"`
			user.Cancellation
		}{Version: bearerhttp.Version, Cancellation: result})
	}), nil
}
