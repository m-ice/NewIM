package user

import (
	"context"
	"encoding/json"

	"github.com/jackc/pgx/v5"
	"github.com/m-ice/NewIM/server/user"
)

// The caller holds the account row FOR UPDATE and the retention tables in
// SHARE mode. Friend changes take a key-share lock on both accounts.
func clearFriendProfiles(ctx context.Context, tx pgx.Tx, userID string) (held bool, err error) {
	blank, err := json.Marshal(user.Profile{UserID: userID})
	if err != nil {
		return false, err
	}
	// Two retiring friends each hold only their own account lock. Lock both
	// directions in a common order, then read remarks in a fresh snapshot.
	_, err = tx.Exec(ctx, `SELECT 1 FROM newim.im_friend_edges
		WHERE owner_id=$1 OR peer_id=$1 ORDER BY owner_id,peer_id FOR UPDATE`, userID)
	if err != nil {
		return false, err
	}
	// After mutual removal there are no edges left to lock. A historical
	// update can contain both one user's remark and the other's profile.
	_, err = tx.Exec(ctx, `SELECT 1 FROM newim.im_friend_sync_accounts
		WHERE owner_id=$1 OR owner_id IN (
			SELECT owner_id FROM newim.im_friend_sync_changes
			WHERE peer_id=$1 AND kind='friend_upserted'
		) ORDER BY owner_id FOR UPDATE`, userID)
	if err != nil {
		return false, err
	}
	// A former friend can still have a protected snapshot.
	err = tx.QueryRow(ctx, `SELECT EXISTS (
		SELECT 1 FROM newim.im_retention_holds h
		JOIN newim.im_friend_sync_changes c ON c.owner_id=h.user_id
		WHERE c.peer_id=$1 AND c.kind='friend_upserted' AND c.payload->'profile'<>$2::jsonb
	)`, userID, blank).Scan(&held)
	if err != nil || held {
		return held, err
	}
	profile, err := tx.Exec(ctx, "DELETE FROM newim.im_user_profiles WHERE user_id=$1", userID)
	if err != nil {
		return false, err
	}
	// A peer may have read the current profile via the full list without
	// receiving it in a change. Use both sources and lock heads in owner order.
	_, err = tx.Exec(ctx, `WITH redacted AS (
		UPDATE newim.im_friend_sync_changes
		SET payload=jsonb_set(payload,'{profile}',$2::jsonb)
		WHERE peer_id=$1 AND kind='friend_upserted' AND payload->'profile'<>$2::jsonb
		RETURNING owner_id
	), targets AS (
		SELECT owner_id,remark FROM newim.im_friend_edges
		WHERE peer_id=$1 AND ($3 OR owner_id IN (SELECT owner_id FROM redacted))
	), heads AS (
		INSERT INTO newim.im_friend_sync_accounts AS h (owner_id,latest_revision)
		SELECT owner_id,1 FROM targets ORDER BY owner_id
		ON CONFLICT (owner_id) DO UPDATE SET latest_revision=h.latest_revision+1
		RETURNING owner_id,latest_revision
	)
	INSERT INTO newim.im_friend_sync_changes(owner_id,revision,kind,peer_id,payload)
	SELECT owner_id,latest_revision,'friend_upserted',$1,jsonb_build_object('profile',$2::jsonb,'remark',remark)
	FROM heads JOIN targets USING (owner_id)`, userID, blank, profile.RowsAffected() != 0)
	return false, err
}
