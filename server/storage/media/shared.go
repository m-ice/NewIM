package media

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"
	app "github.com/m-ice/NewIM/server/media"
)

const sharedFields = "media_key,conversation_id,size_bytes,sha256"

func mediaSchemaVersion(ctx context.Context, tx pgx.Tx) (int, error) {
	var version int
	err := tx.QueryRow(ctx, "SELECT max(version) FROM newim_meta.migrations").Scan(&version)
	return version, err
}

// Check after inserting the grant. A concurrent transfer can commit while
// the insert waits for the old grant's primary key to be released.
func keyReserved(ctx context.Context, tx pgx.Tx, key string) (bool, error) {
	version, err := mediaSchemaVersion(ctx, tx)
	if err != nil {
		return false, err
	}
	if version < 26 {
		return false, nil
	}
	query := "SELECT EXISTS(SELECT 1 FROM newim.im_media_disposals WHERE media_key=$1)"
	if version >= 27 {
		query += " OR EXISTS(SELECT 1 FROM newim.im_shared_media WHERE media_key=$1)"
	}
	var reserved bool
	err = tx.QueryRow(ctx, query, key).Scan(&reserved)
	return reserved, err
}

// LoadSharedDownload supplies no credentials and never authorizes an operation.
func (r *Repository) LoadSharedDownload(ctx context.Context, key string) (app.SharedDownload, error) {
	if r == nil || r.pool == nil || ctx == nil || !identifier(key) {
		return app.SharedDownload{}, app.Fail(app.MediaNotFound)
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	var installed bool
	if err := r.pool.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM newim_meta.migrations WHERE version=27)").Scan(&installed); err != nil {
		return app.SharedDownload{}, app.Fail(app.MediaStorageUnavailable)
	}
	if !installed {
		return app.SharedDownload{}, app.Fail(app.MediaNotFound)
	}
	var asset app.SharedDownload
	var digest []byte
	err := r.pool.QueryRow(ctx, "SELECT "+sharedFields+" FROM newim.im_shared_media WHERE media_key=$1", key).Scan(&asset.MediaKey, &asset.ConversationID, &asset.Info.Size, &digest)
	if errors.Is(err, pgx.ErrNoRows) {
		return app.SharedDownload{}, app.Fail(app.MediaNotFound)
	}
	if err != nil || len(digest) != len(asset.Info.SHA256) {
		return app.SharedDownload{}, app.Fail(app.MediaStorageUnavailable)
	}
	copy(asset.Info.SHA256[:], digest)
	return asset, nil
}

// A receipt cannot authorize removal of an object restored on its own.
// Recheck the storage state for both outcomes, without issuing any writes.
func replayDisposition(ctx context.Context, tx pgx.Tx, objects app.ObjectDisposer, account, request, key string) (DisposalState, error) {
	var recorded string
	err := tx.QueryRow(ctx, `SELECT media_key FROM newim.im_media_disposals
        WHERE media_key=$1 AND user_id=$2 AND request_id=$3
        AND NOT EXISTS (SELECT 1 FROM newim.im_media_assets WHERE media_key=$1)`, key, account, request).Scan(&recorded)
	if err == nil {
		return Disposed, objects.ConfirmAbsent(ctx, recorded)
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return "", err
	}
	var info app.ObjectInfo
	var digest []byte
	err = tx.QueryRow(ctx, `SELECT d.size_bytes,d.sha256 FROM newim.im_shared_media d
        JOIN newim.im_messages m USING(conversation_id,server_msg_id)
        WHERE d.media_key=$1 AND m.sender_id=$2
        AND NOT EXISTS (SELECT 1 FROM newim.im_media_assets WHERE media_key=$1)`, key, account).Scan(&info.Size, &digest)
	if err != nil {
		return "", err
	}
	if len(digest) != len(info.SHA256) {
		return "", app.Fail(app.MediaStorageUnavailable)
	}
	copy(info.SHA256[:], digest)
	return Shared, verifyShared(ctx, objects, key, info)
}

func verifyShared(ctx context.Context, objects app.ObjectDisposer, key string, info app.ObjectInfo) error {
	reader, ok := objects.(app.ObjectReader)
	if !ok {
		return app.Fail(app.MediaStorageUnavailable)
	}
	body, err := reader.OpenVerified(ctx, key, info)
	if err != nil || body == nil || body.Close() != nil {
		return app.Fail(app.MediaStorageUnavailable)
	}
	return nil
}

func keepShared(ctx context.Context, tx pgx.Tx, objects app.ObjectDisposer, grant app.Grant, message string) (DisposalState, error) {
	info := app.ObjectInfo{Size: grant.DeclaredSize, SHA256: grant.SHA256}
	if err := verifyShared(ctx, objects, grant.MediaKey, info); err != nil {
		return "", err
	}
	tag, err := tx.Exec(ctx, `WITH original AS (
         DELETE FROM newim.im_media_assets
         WHERE media_key=$1 AND owner_user_id=$2 AND state='ready'
         RETURNING media_key,conversation_id,actual_size_bytes,sha256
        )
        INSERT INTO newim.im_shared_media(media_key,conversation_id,server_msg_id,size_bytes,sha256)
        SELECT media_key,conversation_id,$3,actual_size_bytes,sha256 FROM original`, grant.MediaKey, grant.OwnerUserID, message)
	if err != nil || tag.RowsAffected() != 1 {
		return "", app.Fail(app.MediaStorageUnavailable)
	}
	return Shared, nil
}
