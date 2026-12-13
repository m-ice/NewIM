package user

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/m-ice/NewIM/server/storage/user/cancellation"
	app "github.com/m-ice/NewIM/server/user"
)

// CleanupState covers profiles, private remarks, settings and revoked credentials.
type CleanupState string

const (
	NotDue          CleanupState = "not_due"
	Held            CleanupState = "held"
	WaitingForMedia CleanupState = "waiting_for_media"
	Cleared         CleanupState = "cleared"
)

// ClearExpiredPrivateData is for the internal maintenance process. It never
// accepts a caller-supplied clock, deadline or exemption from a hold.
func (r *Repository) ClearExpiredPrivateData(ctx context.Context, userID, requestID string) (CleanupState, error) {
	if ctx == nil || !app.ValidID(userID) || !app.ValidID(requestID) {
		return "", app.InvalidInput
	}
	if r == nil || r.pool == nil {
		return "", app.StorageUnavailable
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	tx, err := r.pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
	if err != nil {
		return "", app.StorageUnavailable
	}
	defer rollback(tx)
	var account string
	err = tx.QueryRow(ctx, `SELECT user_id FROM newim.im_users WHERE user_id=$1 FOR UPDATE`, userID).Scan(&account)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", app.NotFound
	}
	if err != nil {
		return "", app.StorageUnavailable
	}
	policy, err := cancellation.LockRetention(ctx, tx, account)
	if err != nil {
		return "", app.StorageUnavailable
	}
	var start, now time.Time
	var withdrawn bool
	err = tx.QueryRow(ctx, `SELECT requested_at,clock_timestamp(),withdrawn_at IS NOT NULL
		FROM newim.im_account_cancellations WHERE user_id=$1 AND request_id=$2 FOR UPDATE`, account, requestID).Scan(&start, &now, &withdrawn)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", app.NotFound
	}
	if err != nil {
		return "", app.StorageUnavailable
	}
	if withdrawn || now.Before(start.Add(app.WithdrawalPeriod)) {
		return NotDue, nil
	}
	// Identity and device data can be relevant to any held class.
	if len(policy.Holds) > 0 {
		return Held, nil
	}
	var live bool
	if err = tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM newim.im_sessions
		WHERE user_id=$1 AND revoked_at IS NULL)`, account).Scan(&live); err != nil || live {
		return "", app.StorageUnavailable
	}
	held, err := clearFriendProfiles(ctx, tx, account)
	if err != nil {
		return "", app.StorageUnavailable
	}
	if held {
		return Held, nil
	}
	state, err := clearPrivateData(ctx, tx, account, requestID)
	if err != nil {
		return "", app.StorageUnavailable
	}
	if err = tx.Commit(ctx); err != nil {
		return "", app.StorageUnavailable
	}
	return state, nil
}

func clearPrivateData(ctx context.Context, tx pgx.Tx, userID, requestID string) (CleanupState, error) {
	// Reconcile the rows on every retry, even if a restored receipt exists.
	for _, query := range []string{
		// The account lock excludes friend writes. Keep the peer's own remark
		// and all application messages, including on a restored projection.
		"UPDATE newim.im_friend_edges SET remark='' WHERE owner_id=$1 AND remark<>''",
		`UPDATE newim.im_friend_sync_changes SET payload=jsonb_set(payload,'{remark}','""'::jsonb,false)
			WHERE owner_id=$1 AND kind='friend_upserted' AND payload->>'remark'<>''`,
		"DELETE FROM newim.im_conversation_account_settings WHERE user_id=$1",
		// Match the send path's settings → sync account lock order. The next
		// statement then sees drafts published by a writer we waited for.
		"SELECT user_id FROM newim.im_conversation_sync_accounts WHERE user_id=$1 FOR UPDATE",
		`UPDATE newim.im_conversation_sync_changes SET settings_version=NULL,settings_pinned=NULL,
			settings_muted=NULL,settings_draft=NULL,settings_clear_through_seq=NULL
			WHERE user_id=$1 AND settings_version IS NOT NULL`,
		"DELETE FROM newim.im_gateway_subscriptions WHERE user_id=$1",
		"DELETE FROM newim.im_push_tokens WHERE user_id=$1",
		`UPDATE newim.im_push_deliveries SET status='cancelled',lease_id=NULL,lease_until=NULL
			WHERE user_id=$1 AND status IN ('pending','leased')`,
		`DELETE FROM newim.im_gateway_handshakes h USING newim.im_auth_tokens t,newim.im_sessions s
			WHERE h.token_id=t.token_id AND t.session_id=s.session_id AND s.user_id=$1`,
		`DELETE FROM newim.im_auth_tokens t USING newim.im_sessions s
			WHERE t.session_id=s.session_id AND s.user_id=$1 AND t.revoked_at IS NOT NULL
			AND NOT EXISTS (SELECT 1 FROM newim.im_media_assets m WHERE m.token_id=t.token_id)`,
	} {
		if _, err := tx.Exec(ctx, query, userID); err != nil {
			return "", err
		}
	}
	var remaining, unrevoked bool
	err := tx.QueryRow(ctx, `SELECT count(*)>0,count(*) FILTER (WHERE t.revoked_at IS NULL)>0
		FROM newim.im_auth_tokens t JOIN newim.im_sessions s USING (session_id)
		WHERE s.user_id=$1`, userID).Scan(&remaining, &unrevoked)
	if err != nil {
		return "", err
	}
	if unrevoked {
		return "", app.StorageUnavailable
	}
	if remaining {
		return WaitingForMedia, nil
	}
	_, err = tx.Exec(ctx, `INSERT INTO newim.im_account_private_cleanup (user_id,request_id)
		VALUES ($1,$2) ON CONFLICT (user_id,request_id) DO NOTHING`, userID, requestID)
	return Cleared, err
}
