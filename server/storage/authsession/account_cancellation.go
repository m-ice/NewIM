package authsession

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	app "github.com/m-ice/NewIM/server/auth/session"
	"github.com/m-ice/NewIM/server/user"
)

func (r *Repository) CheckCancellationSchema(ctx context.Context) error {
	if ctx == nil || r == nil || !r.admissionRequired || r.pool == nil {
		return user.StorageUnavailable
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	_, err := r.pool.Exec(ctx, `SELECT c.user_id,c.request_id,c.requested_at,c.withdrawn_at,
		  g.dissolved_at,m.group_role,m.departed_at,t.session_id,d.status,d.lease_id,d.lease_until
		FROM newim.im_account_cancellations c, newim.im_groups g, newim.im_conversation_members m,
		  newim.im_push_tokens t, newim.im_push_deliveries d LIMIT 0`)
	if err != nil {
		return user.StorageUnavailable
	}
	return nil
}

// AccountCancellation serializes all transitions with device admission.
func (r *Repository) AccountCancellation(ctx context.Context, req user.CancellationRequest) (user.Cancellation, error) {
	if ctx == nil || !req.Valid() {
		return user.Cancellation{}, user.InvalidInput
	}
	if r == nil || !r.admissionRequired {
		return user.Cancellation{}, user.StorageUnavailable
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	tx, err := r.begin(ctx, pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
	if err != nil {
		return user.Cancellation{}, user.StorageUnavailable
	}
	defer rollback(tx)
	if err = lockAccount(ctx, tx, req.UserID); err != nil {
		if app.ErrorCode(err) == app.AuthForbidden {
			return user.Cancellation{}, user.NotFound
		}
		return user.Cancellation{}, user.StorageUnavailable
	}
	result, err := changeCancellation(ctx, tx, req)
	if err != nil {
		return user.Cancellation{}, user.ErrorCode(err)
	}
	if err = tx.Commit(ctx); err != nil {
		return user.Cancellation{}, user.StorageUnavailable
	}
	return result, nil
}

func changeCancellation(ctx context.Context, tx pgx.Tx, req user.CancellationRequest) (user.Cancellation, error) {
	var start, now time.Time
	var withdrawn bool
	err := tx.QueryRow(ctx, `SELECT requested_at,withdrawn_at IS NOT NULL,clock_timestamp()
		FROM newim.im_account_cancellations WHERE user_id=$1 AND request_id=$2 FOR UPDATE`,
		req.UserID, req.RequestID).Scan(&start, &withdrawn, &now)
	if errors.Is(err, pgx.ErrNoRows) {
		if req.Action != user.ApplyCancellation {
			return user.Cancellation{}, user.NotFound
		}
		return applyCancellation(ctx, tx, req)
	}
	if err != nil {
		return user.Cancellation{}, err
	}
	result := user.CancellationAt(start, now, withdrawn)
	if req.Action != user.WithdrawCancellation || withdrawn {
		return result, nil
	}
	if result.State == "expired" {
		return user.Cancellation{}, user.CancellationExpired
	}
	_, err = tx.Exec(ctx, `UPDATE newim.im_account_cancellations SET withdrawn_at=$3
		WHERE user_id=$1 AND request_id=$2`, req.UserID, req.RequestID, now)
	return user.CancellationAt(start, now, true), err
}

func applyCancellation(ctx context.Context, tx pgx.Tx, req user.CancellationRequest) (user.Cancellation, error) {
	var pending, owner bool
	err := tx.QueryRow(ctx, `SELECT
		EXISTS (SELECT 1 FROM newim.im_account_cancellations WHERE user_id=$1 AND withdrawn_at IS NULL),
		EXISTS (SELECT 1 FROM newim.im_conversation_members m JOIN newim.im_groups g ON g.group_id=m.conversation_id
		  WHERE m.user_id=$1 AND m.group_role='owner' AND m.departed_at IS NULL AND g.dissolved_at IS NULL)`,
		req.UserID).Scan(&pending, &owner)
	if err != nil {
		return user.Cancellation{}, err
	}
	if pending {
		return user.Cancellation{}, user.CancellationPending
	}
	if owner {
		return user.Cancellation{}, user.GroupOwner
	}

	var start time.Time
	err = tx.QueryRow(ctx, `INSERT INTO newim.im_account_cancellations(user_id,request_id,requested_at)
		  VALUES ($1,$2,clock_timestamp()) RETURNING requested_at`, req.UserID, req.RequestID).Scan(&start)
	if err != nil {
		return user.Cancellation{}, err
	}
	if _, err = revokeAccountSessions(ctx, tx, req.UserID, start, "account_cancellation"); err != nil {
		return user.Cancellation{}, err
	}
	if _, err = tx.Exec(ctx, `DELETE FROM newim.im_push_tokens WHERE user_id=$1`, req.UserID); err != nil {
		return user.Cancellation{}, err
	}
	_, err = tx.Exec(ctx, `UPDATE newim.im_push_deliveries SET status='cancelled',lease_id=NULL,lease_until=NULL
		WHERE user_id=$1 AND status IN ('pending','leased')`, req.UserID)
	return user.CancellationAt(start, start, false), err
}
