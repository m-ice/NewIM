// Package cancellation guards actions that would keep an account active.
package cancellation

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"
)

// Active must run after locking the account in a separate statement. At READ
// COMMITTED the second snapshot includes a request committed while waiting.
func Active(ctx context.Context, tx pgx.Tx, userID string) (bool, error) {
	var installed, active bool
	// Admission and managed groups also run on pre-024 databases.
	err := tx.QueryRow(ctx, "SELECT to_regclass('newim.im_account_cancellations') IS NOT NULL").Scan(&installed)
	if err != nil {
		return false, err
	}
	if !installed {
		// A missing table on an upgraded database must never reopen admission.
		var upgraded bool
		if err := tx.QueryRow(ctx, "SELECT EXISTS (SELECT 1 FROM newim_meta.migrations WHERE version>=24)").Scan(&upgraded); err != nil {
			return false, err
		}
		if upgraded {
			return false, errors.New("missing cancellation table")
		}
		return false, nil
	}
	err = tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM newim.im_account_cancellations
		WHERE user_id=$1 AND withdrawn_at IS NULL)`, userID).Scan(&active)
	return active, err
}
