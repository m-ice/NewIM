#[cfg(not(target_arch = "wasm32"))]
use crate::deadline::Deadline;
use crate::{
    SqliteStore, db,
    operations::{bounded, row_read_error},
};
use newim_sdk_core::store::{
    Blob, Fence, FriendCacheItem, FriendCachePage, FriendCacheStore, FriendCacheTarget,
    FriendCollection, FriendKey, MAX_FRIEND_CACHE_PAGE, MAX_VALUE_BYTES, StoreError,
};
use rusqlite::{Connection, TransactionBehavior, params};

struct State {
    slot: i64,
    revision: Option<i64>,
    staged: Option<i64>,
}

fn collection_code(collection: FriendCollection) -> i64 {
    match collection {
        FriendCollection::Friends => 0,
        FriendCollection::Incoming => 1,
        FriendCollection::Outgoing => 2,
    }
}

fn apply_items(
    conn: &Connection,
    slot: i64,
    items: &[FriendCacheItem],
    max_records: usize,
) -> Result<(), StoreError> {
    for item in items {
        let collection = collection_code(item.collection);
        if let Some(payload) = &item.payload {
            conn.execute(
                "INSERT INTO friend_cache_items VALUES(?1,?2,?3,?4,?5,?6)
                 ON CONFLICT(slot,collection,id,request_id) DO UPDATE SET
                 revision=excluded.revision,payload=excluded.payload
                 WHERE excluded.revision>friend_cache_items.revision",
                params![
                    slot,
                    collection,
                    item.key.id,
                    item.key.request_id,
                    item.revision,
                    payload.0
                ],
            )
            .map_err(db)?;
        } else {
            conn.execute(
                "DELETE FROM friend_cache_items WHERE slot=?1 AND collection=?2 AND id=?3
                 AND request_id=?4 AND revision<?5",
                params![
                    slot,
                    collection,
                    item.key.id,
                    item.key.request_id,
                    item.revision
                ],
            )
            .map_err(db)?;
        }
    }
    let count: i64 = conn
        .query_row(
            "SELECT count(*) FROM friend_cache_items WHERE slot=?",
            [slot],
            |row| row.get(0),
        )
        .map_err(db)?;
    if count > max_records as i64 {
        return Err(StoreError::CapacityExceeded);
    }
    Ok(())
}

impl SqliteStore {
    fn friend_transaction<T>(
        &mut self,
        fence: &Fence,
        write: bool,
        operation: impl FnOnce(&Connection, State) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        if self.requires_reopen {
            return Err(StoreError::RecoveryRequired);
        }
        if &self.fence != fence {
            return Err(StoreError::StaleGeneration);
        }
        let result = (|| {
            #[cfg(not(target_arch = "wasm32"))]
            let _deadline = Deadline::new(&self.conn, 5_000);
            let behavior = if write {
                TransactionBehavior::Immediate
            } else {
                TransactionBehavior::Deferred
            };
            let tx = self.conn.transaction_with_behavior(behavior).map_err(db)?;
            #[cfg(target_arch = "wasm32")]
            let changes_before = tx.total_changes();
            let state = tx
                .query_row(
                    "SELECT published_slot,revision,staged_revision FROM friend_cache_state WHERE id=1",
                    [],
                    |row| Ok(State {slot: row.get(0)?, revision: row.get(1)?, staged: row.get(2)?}),
                )
                .map_err(row_read_error)?;
            let result = operation(&tx, state)?;
            #[cfg(target_arch = "wasm32")]
            if write && tx.total_changes() != changes_before {
                // The browser only exports a new SQLite image when this revision changes.
                let updated = tx
                    .execute(
                        "UPDATE store_metadata SET revision=revision+1
                     WHERE id=1 AND revision<9223372036854775807",
                        [],
                    )
                    .map_err(db)?;
                if updated != 1 {
                    return Err(StoreError::CapacityExceeded);
                }
            }
            tx.commit().map_err(|error| {
                if write {
                    StoreError::CommitOutcomeUnknown
                } else {
                    db(error)
                }
            })?;
            Ok(result)
        })();
        if matches!(
            result,
            Err(StoreError::Corrupt | StoreError::CommitOutcomeUnknown)
        ) {
            self.requires_reopen = true;
        }
        result
    }
}

impl FriendCacheStore for SqliteStore {
    fn friend_revision(&mut self, fence: &Fence) -> Result<Option<i64>, StoreError> {
        self.friend_transaction(fence, false, |_, state| Ok(state.revision))
    }

    fn begin_friend_snapshot(&mut self, fence: &Fence, anchor: i64) -> Result<(), StoreError> {
        if anchor < 0 {
            return Err(StoreError::InvalidInput);
        }
        self.friend_transaction(fence, true, |conn, state| {
            if state.revision.is_some_and(|revision| revision > anchor) {
                return Err(StoreError::StaleRevision);
            }
            conn.execute(
                "DELETE FROM friend_cache_items WHERE slot=?",
                [1 - state.slot],
            )
            .map_err(db)?;
            conn.execute(
                "UPDATE friend_cache_state SET staged_revision=? WHERE id=1",
                [anchor],
            )
            .map_err(db)?;
            Ok(())
        })
    }

    fn stage_friend_page(
        &mut self,
        fence: &Fence,
        items: &[FriendCacheItem],
    ) -> Result<(), StoreError> {
        if items.len() > MAX_FRIEND_CACHE_PAGE
            || items
                .iter()
                .any(|item| !item.valid(&fence.account) || item.payload.is_none())
        {
            return Err(StoreError::InvalidInput);
        }
        let max = self.limits.records;
        self.friend_transaction(fence, true, |conn, state| {
            let anchor = state.staged.ok_or(StoreError::StaleRevision)?;
            if items.iter().any(|item| item.revision < anchor) {
                return Err(StoreError::StaleRevision);
            }
            apply_items(conn, 1 - state.slot, items, max)
        })
    }

    fn apply_friend_changes(
        &mut self,
        fence: &Fence,
        target: FriendCacheTarget,
        after: i64,
        changes: &[FriendCacheItem],
    ) -> Result<i64, StoreError> {
        if after < 0 || changes.len() > MAX_FRIEND_CACHE_PAGE {
            return Err(StoreError::InvalidInput);
        }
        let mut end = after;
        for item in changes {
            end = end.checked_add(1).ok_or(StoreError::InvalidInput)?;
            if item.revision != end || !item.valid(&fence.account) {
                return Err(StoreError::InvalidInput);
            }
        }
        let max = self.limits.records;
        self.friend_transaction(fence, true, |conn, state| {
            let (slot, revision) = match target {
                FriendCacheTarget::Published => (state.slot, state.revision),
                _ => (1 - state.slot, state.staged),
            };
            if revision != Some(after) {
                return Err(StoreError::StaleRevision);
            }
            if target == FriendCacheTarget::Published && end == after {
                return Ok(end);
            }
            if target == FriendCacheTarget::PublishStaging
                && state.revision.is_some_and(|published| published > end)
            {
                return Err(StoreError::StaleRevision);
            }
            apply_items(conn, slot, changes, max)?;
            let update = match target {
                FriendCacheTarget::Published => {
                    "UPDATE friend_cache_state SET revision=?1 WHERE id=1"
                }
                FriendCacheTarget::Staging => {
                    "UPDATE friend_cache_state SET staged_revision=?1 WHERE id=1"
                }
                FriendCacheTarget::PublishStaging => {
                    let ahead: bool = conn.query_row(
                        "SELECT EXISTS(SELECT 1 FROM friend_cache_items WHERE slot=?1 AND revision>?2)",
                        params![slot, end],
                        |row| row.get(0),
                    ).map_err(db)?;
                    if ahead {
                        return Err(StoreError::StaleRevision);
                    }
                    conn.execute("DELETE FROM friend_cache_items WHERE slot=?", [state.slot])
                        .map_err(db)?;
                    "UPDATE friend_cache_state SET revision=?1,published_slot=1-published_slot,
                     staged_revision=NULL WHERE id=1"
                }
            };
            conn.execute(update, [end]).map_err(db)?;
            Ok(end)
        })
    }

    fn list_cached_friends(
        &mut self,
        fence: &Fence,
        collection: FriendCollection,
        after: Option<&FriendKey>,
        limit: usize,
    ) -> Result<FriendCachePage, StoreError> {
        if !(1..=MAX_FRIEND_CACHE_PAGE).contains(&limit)
            || after.is_some_and(|key| !key.valid(collection))
        {
            return Err(StoreError::InvalidInput);
        }
        self.friend_transaction(fence, false, |conn, state| {
            let mut items = Vec::new();
            let mut next = None;
            if state.revision.is_some() {
                let mut statement = conn
                    .prepare(
                        "SELECT id,request_id,payload FROM friend_cache_items WHERE slot=?1
                         AND collection=?2 AND (id,request_id)>(?3,?4)
                         ORDER BY id,request_id LIMIT ?5",
                    )
                    .map_err(db)?;
                let mut rows = statement
                    .query(params![
                        state.slot,
                        collection_code(collection),
                        after.map_or("", |key| key.id.as_str()),
                        after.map_or("", |key| key.request_id.as_str()),
                        (limit + 1) as i64,
                    ])
                    .map_err(db)?;
                while let Some(row) = rows.next().map_err(row_read_error)? {
                    if items.len() == limit {
                        return Ok(FriendCachePage {
                            revision: state.revision,
                            items,
                            next,
                        });
                    }
                    bounded(row, 0, 128).map_err(row_read_error)?;
                    bounded(row, 1, 128).map_err(row_read_error)?;
                    bounded(row, 2, MAX_VALUE_BYTES).map_err(row_read_error)?;
                    let key = FriendKey {
                        id: row.get(0).map_err(row_read_error)?,
                        request_id: row.get(1).map_err(row_read_error)?,
                    };
                    if !key.valid(collection) {
                        return Err(StoreError::Corrupt);
                    }
                    items.push(Blob(row.get(2).map_err(row_read_error)?));
                    next = Some(key);
                }
            }
            Ok(FriendCachePage {
                revision: state.revision,
                items,
                next: None,
            })
        })
    }
}
