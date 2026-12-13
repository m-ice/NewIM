package cancellation

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/m-ice/NewIM/server/user"
)

// LockRetention keeps changes to rules and holds out of the transaction until
// disposition commits. Read the rows in a fresh snapshot after taking the lock.
func LockRetention(ctx context.Context, tx pgx.Tx, userID string) (user.RetentionPolicy, error) {
	if _, err := tx.Exec(ctx, `LOCK TABLE newim.im_retention_holds, newim.im_retention_rules IN SHARE MODE`); err != nil {
		return user.RetentionPolicy{}, err
	}
	rows, err := tx.Query(ctx, `SELECT category,retention_seconds FROM newim.im_retention_rules
		UNION ALL SELECT category,0 FROM newim.im_retention_holds WHERE user_id=$1`, userID)
	if err != nil {
		return user.RetentionPolicy{}, err
	}
	defer rows.Close()
	policy := user.RetentionPolicy{
		Holds:   make(map[user.RetentionClass]bool),
		Periods: make(map[user.RetentionClass]time.Duration),
	}
	for rows.Next() {
		var class user.RetentionClass
		var seconds int64
		if err := rows.Scan(&class, &seconds); err != nil {
			return user.RetentionPolicy{}, err
		}
		if seconds == 0 {
			policy.Holds[class] = true
		} else {
			policy.Periods[class] = time.Duration(seconds) * time.Second
		}
	}
	if err := rows.Err(); err != nil {
		return user.RetentionPolicy{}, err
	}
	return policy, nil
}
