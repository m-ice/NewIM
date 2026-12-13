package media

import (
	"context"
	"encoding/hex"
	"errors"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"
	protocol "github.com/m-ice/NewIM/core/protocol/go"
	app "github.com/m-ice/NewIM/server/media"
	"github.com/m-ice/NewIM/server/storage/user/cancellation"
	"github.com/m-ice/NewIM/server/user"
)

type DisposalState string

const (
	Disposed DisposalState = "disposed"
	Shared   DisposalState = "shared"
	Retained DisposalState = "retained"
)

// DisposeExpired removes an unshared object or preserves a verified download.
// Only the maintenance process supplies the store. No request supplies a path.
func (r *Repository) DisposeExpired(ctx context.Context, objects app.ObjectDisposer, owner, request, key string) (DisposalState, error) {
	if ctx == nil || objects == nil || !user.ValidID(owner) || !user.ValidID(request) || !protocol.ValidMediaKey(key) {
		return "", app.Fail(app.MediaInvalidInput)
	}
	if r == nil || r.pool == nil {
		return "", app.Fail(app.MediaStorageUnavailable)
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	tx, err := r.begin(ctx)
	if err != nil {
		return "", err
	}
	defer rollback(tx)

	state, err := dispose(ctx, tx, objects, owner, request, key)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", app.Fail(app.MediaNotFound)
	}
	if err != nil {
		return "", fixed(err)
	}
	if state == Disposed || state == Shared {
		if err = tx.Commit(ctx); err != nil {
			return "", app.Fail(app.MediaStorageUnavailable)
		}
	}
	return state, nil
}

func dispose(ctx context.Context, tx pgx.Tx, objects app.ObjectDisposer, owner, request, key string) (DisposalState, error) {
	var account string
	if err := tx.QueryRow(ctx, "SELECT user_id FROM newim.im_users WHERE user_id=$1 FOR UPDATE", owner).Scan(&account); err != nil {
		return "", err
	}
	policy, err := cancellation.LockRetention(ctx, tx, account)
	if err != nil {
		return "", err
	}
	var start, now time.Time
	var withdrawn, live bool
	err = tx.QueryRow(ctx, `SELECT requested_at,clock_timestamp(),withdrawn_at IS NOT NULL,
        EXISTS (SELECT 1 FROM newim.im_sessions WHERE user_id=$1 AND revoked_at IS NULL)
        FROM newim.im_account_cancellations WHERE user_id=$1 AND request_id=$2 FOR UPDATE`,
		account, request).Scan(&start, &now, &withdrawn, &live)
	if err != nil {
		return "", err
	}
	if withdrawn || live || now.Before(start.Add(user.WithdrawalPeriod)) || len(policy.Holds) > 0 || policy.Periods[user.Media] <= 0 {
		return Retained, nil
	}

	grant, err := scanGrant(tx.QueryRow(ctx, "SELECT "+grantFields+
		" FROM newim.im_media_assets WHERE media_key=$1 AND owner_user_id=$2 FOR UPDATE", key, account))
	if errors.Is(err, pgx.ErrNoRows) {
		return replayDisposition(ctx, tx, objects, account, request, key)
	}
	if err != nil {
		return "", err
	}
	reserved, err := keyReserved(ctx, tx, key)
	if err != nil {
		return "", err
	}
	if reserved {
		return "", app.Fail(app.MediaConflict)
	}
	if !app.ValidGrant(grant) {
		return "", app.Fail(app.MediaStorageUnavailable)
	}
	since := grant.ExpiresAt
	if grant.CompletedAt != nil {
		since = *grant.CompletedAt
	}
	if now.Before(grant.ExpiresAt) || !policy.CanPurge(user.Media, since, now) {
		return Retained, nil
	}
	message, known, err := sharing(ctx, tx, grant)
	if err != nil {
		return "", err
	}
	if !known {
		return Retained, nil
	}
	if message != "" {
		return keepShared(ctx, tx, objects, grant, message)
	}

	// Reserve the receipt before touching storage. It is only visible after
	// the verified removal and the metadata deletion have both succeeded.
	tag, err := tx.Exec(ctx, `INSERT INTO newim.im_media_disposals (media_key,user_id,request_id)
        VALUES ($1,$2,$3) ON CONFLICT (media_key) DO NOTHING`, key, account, request)
	if err != nil {
		return "", err
	}
	if tag.RowsAffected() != 1 {
		return "", app.Fail(app.MediaConflict)
	}
	tag, err = tx.Exec(ctx, "DELETE FROM newim.im_media_assets WHERE media_key=$1 AND owner_user_id=$2", key, account)
	if err != nil {
		return "", err
	}
	if tag.RowsAffected() != 1 {
		return "", app.Fail(app.MediaStorageUnavailable)
	}
	// Apply SQL constraints first, while both writes can still roll back.
	info := app.ObjectInfo{Size: grant.DeclaredSize, SHA256: grant.SHA256}
	return Disposed, objects.RemoveVerified(ctx, key, info)
}

// persist_message takes the conversation lock before inserting. Read the
// original log in a new snapshot after waiting, including recalled messages.
func sharing(ctx context.Context, tx pgx.Tx, grant app.Grant) (message string, known bool, err error) {
	var id string
	if err := tx.QueryRow(ctx, "SELECT conversation_id FROM newim.im_conversations WHERE conversation_id=$1 FOR SHARE", grant.ConversationID).Scan(&id); err != nil {
		return "", false, err
	}
	rows, err := tx.Query(ctx, `SELECT protocol_version,schema_version,message_type,payload_bytes,sender_id,server_msg_id
        FROM newim.im_messages WHERE conversation_id=$1
        AND (message_type<>'text' OR protocol_version<>1 OR schema_version<>1)
        ORDER BY conversation_seq`, id)
	if err != nil {
		return "", false, err
	}
	defer rows.Close()
	for rows.Next() {
		var version, schema int
		var kind, sender, msgID string
		var payload []byte
		if err = rows.Scan(&version, &schema, &kind, &payload, &sender, &msgID); err != nil {
			return "", false, err
		}
		if version != 1 || schema != 1 || kind != "media" {
			return "", false, nil
		}
		meta, err := protocol.DecodeMediaPayload(payload)
		if err != nil {
			return "", false, nil
		}
		if meta.MediaKey != grant.MediaKey {
			continue
		}
		if grant.State != app.StateReady || sender != grant.OwnerUserID || meta.ContentType != grant.ContentType ||
			meta.Kind != grant.Kind || meta.Size != strconv.FormatInt(grant.DeclaredSize, 10) || meta.SHA256 != hex.EncodeToString(grant.SHA256[:]) {
			return "", false, nil
		}
		if message == "" {
			message = msgID
		}
	}
	return message, true, rows.Err()
}
