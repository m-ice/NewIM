use crate::{SqliteStore, conversation_sync, db, message_sync};
use newim_sdk_core::store::*;
use rusqlite::{Connection, OptionalExtension, Row, TransactionBehavior, params};
#[cfg(not(target_arch = "wasm32"))]
use std::{sync::mpsc, time::Duration};

pub(crate) const COLUMNS: &str = "server_id,sender_id,client_id,conversation_id,sequence,server_time,schema_version,message_type,payload";
pub(crate) fn bounded(row: &Row<'_>, index: usize, max: usize) -> rusqlite::Result<()> {
    let value = row.get_ref(index)?;
    let len = match value {
        rusqlite::types::ValueRef::Text(v) | rusqlite::types::ValueRef::Blob(v) => v.len(),
        rusqlite::types::ValueRef::Null => 0,
        _ => return Err(rusqlite::Error::InvalidQuery),
    };
    if len > max {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}
pub(crate) fn row_read_error(error: rusqlite::Error) -> StoreError {
    match error {
        rusqlite::Error::InvalidQuery
        | rusqlite::Error::InvalidColumnType(..)
        | rusqlite::Error::FromSqlConversionFailure(..)
        | rusqlite::Error::IntegralValueOutOfRange(..)
        | rusqlite::Error::Utf8Error(..) => StoreError::Corrupt,
        // 持久化行的解码/类型错误必须按损坏处理并冻结适配器。
        // Persisted row decoding/type failures are corruption and must freeze the adapter.
        _ => db(error),
    }
}
pub(crate) fn message(row: &Row<'_>) -> rusqlite::Result<Message> {
    for index in 0..4 {
        bounded(row, index, 128)?;
    }
    bounded(row, 7, 64)?;
    bounded(row, 8, MAX_VALUE_BYTES)?;
    Ok(Message {
        server_id: row.get(0)?,
        sender_id: row.get(1)?,
        client_id: row.get(2)?,
        conversation_id: row.get(3)?,
        sequence: row.get(4)?,
        server_time: row.get(5)?,
        schema_version: row.get(6)?,
        message_type: row.get(7)?,
        payload: row.get::<_, Option<Vec<u8>>>(8)?.map(Blob),
    })
}
pub(crate) fn validate_message_read(m: &Message) -> Result<(), StoreError> {
    m.validate().map_err(|_| StoreError::Corrupt)
}
fn lookup(conn: &Connection, id: &str) -> Result<Option<Message>, StoreError> {
    let found = conn
        .query_row(
            &format!("SELECT {COLUMNS} FROM messages WHERE server_id=?"),
            [id],
            message,
        )
        .optional()
        .map_err(row_read_error)?;
    if let Some(message) = &found {
        validate_message_read(message)?;
    }
    Ok(found)
}
fn identity(a: &Message, b: &Message) -> bool {
    a.server_id == b.server_id
        && a.sender_id == b.sender_id
        && a.client_id == b.client_id
        && a.conversation_id == b.conversation_id
        && a.sequence == b.sequence
}
pub(crate) fn unsigned(row: &Row<'_>, index: usize) -> rusqlite::Result<u64> {
    let n: i64 = row.get(index)?;
    u64::try_from(n).map_err(|_| rusqlite::Error::IntegralValueOutOfRange(index, n))
}
pub(crate) fn revision(conn: &Connection) -> Result<u64, StoreError> {
    conn.query_row("SELECT revision FROM store_metadata WHERE id=1", [], |r| {
        unsigned(r, 0)
    })
    .map_err(db)
}
pub(crate) fn pending(row: &Row<'_>) -> rusqlite::Result<Pending> {
    for index in 0..3 {
        bounded(row, index, 128)?;
    }
    bounded(row, 3, MAX_VALUE_BYTES)?;
    Ok(Pending {
        sender_id: row.get(0)?,
        client_id: row.get(1)?,
        conversation_id: row.get(2)?,
        payload: Blob(row.get(3)?),
    })
}

pub(crate) fn existing_message(
    conn: &Connection,
    item: &Message,
) -> Result<Option<Message>, StoreError> {
    let mut statement = conn.prepare(&format!(
        "SELECT {COLUMNS} FROM messages WHERE server_id=? OR (sender_id=? AND client_id=?) OR (conversation_id=? AND sequence=?)"
    )).map_err(db)?;
    let mut matches = statement
        .query_map(
            params![
                item.server_id,
                item.sender_id,
                item.client_id,
                item.conversation_id,
                item.sequence
            ],
            message,
        )
        .map_err(db)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(row_read_error)?;
    for found in &matches {
        validate_message_read(found)?;
    }
    if matches.len() > 1 || matches.first().is_some_and(|found| !identity(found, item)) {
        return Err(StoreError::IdentityConflict);
    }
    Ok(matches.pop())
}

pub(crate) fn insert_message(
    conn: &Connection,
    item: &Message,
    max_records: usize,
) -> Result<(), StoreError> {
    let count: i64 = conn
        .query_row("SELECT count(*) FROM messages", [], |row| row.get(0))
        .map_err(db)?;
    if count >= max_records as i64 {
        return Err(StoreError::CapacityExceeded);
    }
    let hidden = crate::visibility::sanitize_insert(conn, item)?;
    let item = hidden.as_ref().unwrap_or(item);
    conn.execute(
        "INSERT INTO messages VALUES(?,?,?,?,?,?,?,?,?)",
        params![
            item.server_id,
            item.sender_id,
            item.client_id,
            item.conversation_id,
            item.sequence,
            item.server_time,
            item.schema_version,
            item.message_type,
            item.payload.as_ref().map(|payload| &payload.0)
        ],
    )
    .map_err(db)?;
    Ok(())
}
pub(crate) fn pending_page(
    conn: &Connection,
    after: Option<&str>,
    limit: usize,
) -> Result<PendingPage, StoreError> {
    let mut statement=conn.prepare("SELECT sender_id,client_id,conversation_id,payload FROM pending_outbox WHERE (sender_id || ':' || client_id)>? ORDER BY (sender_id || ':' || client_id) LIMIT ?").map_err(db)?;
    let rows = statement
        .query_map(params![after.unwrap_or(""), limit as i64 + 1], pending)
        .map_err(db)?;
    let mut items = Vec::new();
    let mut bytes = 0;
    let mut more = false;
    for row in rows {
        let p = row.map_err(db)?;
        if p.payload.0.len() > MAX_VALUE_BYTES
            || p.sender_id.len() > 128
            || p.client_id.len() > 128
            || p.conversation_id.len() > 128
        {
            return Err(StoreError::Corrupt);
        }
        let size =
            p.payload.0.len() + p.sender_id.len() + p.client_id.len() + p.conversation_id.len();
        if items.len() == limit || bytes + size > MAX_BATCH_BYTES {
            more = true;
            break;
        }
        bytes += size;
        items.push(p);
    }
    let next = if more {
        items
            .last()
            .map(|p| format!("{}:{}", p.sender_id, p.client_id))
    } else {
        None
    };
    Ok(PendingPage { items, next })
}
impl SqliteStore {
    /// Read the mutation high-water mark for the current open store generation.
    pub fn last_operation_id(&self) -> Result<u64, StoreError> {
        if self.requires_reopen {
            return Err(StoreError::RecoveryRequired);
        }
        self.conn
            .query_row(
                "SELECT last_operation FROM store_metadata WHERE id=1",
                [],
                |row| unsigned(row, 0),
            )
            .map_err(db)
    }

    pub(crate) fn perform(&mut self, r: &Request) -> Result<Response, StoreError> {
        match &r.action {
            Action::Lookup { server_id } => Ok(Response::Found(lookup(&self.conn, server_id)?)),
            Action::Snapshot { conversation } => {
                let tx = self.conn.transaction().map_err(db)?;
                let (revision, recovery_required) = tx
                    .query_row(
                        "SELECT revision,recovery_required FROM store_metadata WHERE id=1",
                        [],
                        |r| Ok((unsigned(r, 0)?, r.get(1)?)),
                    )
                    .map_err(db)?;
                let cursor = Blob(
                    tx.query_row("SELECT cursor FROM sync_state WHERE id=1", [], |r| r.get(0))
                        .map_err(db)?,
                );
                let conversation = if let Some(id) = conversation {
                    tx.query_row(
                        "SELECT id,unread,summary FROM conversations WHERE id=?",
                        [id],
                        |r| {
                            Ok(Conversation {
                                id: r.get(0)?,
                                unread: unsigned(r, 1)?,
                                summary: Blob(r.get(2)?),
                            })
                        },
                    )
                    .optional()
                    .map_err(db)?
                } else {
                    None
                };
                Ok(Response::Snapshot(Snapshot {
                    revision,
                    cursor,
                    conversation,
                    recovery_required,
                }))
            }
            Action::ConversationSyncSnapshot(query) => {
                let tx = self.conn.transaction().map_err(db)?;
                Ok(Response::ConversationSyncSnapshot(
                    conversation_sync::snapshot(&tx, query)?,
                ))
            }
            Action::MessageSyncSnapshot(query) => {
                let tx = self.conn.transaction().map_err(db)?;
                Ok(Response::MessageSyncSnapshot(message_sync::snapshot(
                    &tx, query,
                )?))
            }
            Action::Messages {
                conversation,
                after,
                limit,
            } => {
                let tx = self.conn.transaction().map_err(db)?;
                let after = after
                    .unwrap_or(-1)
                    .max(
                        conversation_sync::published_history_floor(&tx, conversation)?
                            .unwrap_or(-1),
                    )
                    .max(message_sync::history_floor(&tx, conversation)?.unwrap_or(-1));
                let mut statement=tx.prepare(&format!("SELECT {COLUMNS} FROM messages WHERE conversation_id=? AND sequence>? ORDER BY sequence LIMIT ?")).map_err(db)?;
                let rows = statement
                    .query_map(params![conversation, after, *limit as i64 + 1], message)
                    .map_err(db)?;
                let mut items = Vec::new();
                let mut bytes = 0;
                let mut more = false;
                for row in rows {
                    let m = row.map_err(row_read_error)?;
                    validate_message_read(&m)?;
                    if m.payload
                        .as_ref()
                        .is_some_and(|p| p.0.len() > MAX_VALUE_BYTES)
                    {
                        return Err(StoreError::Corrupt);
                    }
                    let size = m.payload.as_ref().map_or(0, |p| p.0.len())
                        + m.server_id.len()
                        + m.sender_id.len()
                        + m.client_id.len()
                        + m.conversation_id.len()
                        + m.message_type.len()
                        + 32;
                    if items.len() == *limit || bytes + size > MAX_BATCH_BYTES {
                        more = true;
                        break;
                    }
                    bytes += size;
                    items.push(m);
                }
                let next = if more {
                    items.last().map(|m| m.sequence)
                } else {
                    None
                };
                Ok(Response::Messages(MessagePage { items, next }))
            }
            Action::Pending { after, limit } => Ok(Response::Pending(pending_page(
                &self.conn,
                after.as_deref(),
                *limit,
            )?)),
            Action::Metrics => {
                let number = |p: &str| {
                    self.conn
                        .pragma_query_value(None, p, |r| unsigned(r, 0))
                        .map_err(db)
                };
                let (pending_count,recovery_required)=self.conn.query_row("SELECT (SELECT count(*) FROM pending_outbox),recovery_required FROM store_metadata WHERE id=1",[],|r|Ok((unsigned(r,0)?,r.get(1)?))).map_err(db)?;
                let revision = revision(&self.conn)?;
                let page_count = number("page_count")?;
                let free_pages = number("freelist_count")?;
                let page_size = number("page_size")?;
                let (database_bytes, wal_bytes) = self.storage_sizes()?;
                Ok(Response::Metrics(Metrics {
                    revision,
                    page_count,
                    free_pages,
                    page_size,
                    database_bytes,
                    wal_bytes,
                    pending_count,
                    recovery_required,
                }))
            }
            Action::Compact { budget_ms } => self.compact(*budget_ms),
            _ => self.mutate(r),
        }
    }

    #[cfg(not(target_arch = "wasm32"))]
    fn storage_sizes(&self) -> Result<(u64, u64), StoreError> {
        let file_size = |name: &str| match std::fs::metadata(self.root.join("active").join(name)) {
            Ok(m) => Ok(m.len()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(0),
            Err(_) => Err(StoreError::Io),
        };
        Ok((file_size("store.db")?, file_size("store.db-wal")?))
    }

    #[cfg(not(target_arch = "wasm32"))]
    fn compact(&self, budget_ms: u64) -> Result<Response, StoreError> {
        let handle = self.conn.get_interrupt_handle();
        let (done, wait) = mpsc::channel();
        let worker = std::thread::spawn(move || {
            if wait.recv_timeout(Duration::from_millis(budget_ms)).is_err() {
                handle.interrupt();
            }
        });
        let result = (|| {
            let busy: i64 = self
                .conn
                .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))
                .map_err(db)?;
            if busy != 0 {
                return Err(StoreError::Busy);
            }
            // VACUUM attaches one private transient database; no public SQL is accepted.
            self.conn
                .set_limit(rusqlite::limits::Limit::SQLITE_LIMIT_ATTACHED, 1)
                .map_err(db)?;
            let vacuum = self.conn.execute_batch("VACUUM").map_err(db);
            self.conn
                .set_limit(rusqlite::limits::Limit::SQLITE_LIMIT_ATTACHED, 0)
                .map_err(db)?;
            vacuum?;
            Ok(Response::Compacted)
        })();
        let _ = done.send(());
        worker.join().map_err(|_| StoreError::Io)?;
        result
    }

    fn mutate(&mut self, r: &Request) -> Result<Response, StoreError> {
        let bytes = request_bytes(r)?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(db)?;
        let (rev,last,previous,last_rev,last_affected):(u64,u64,Vec<u8>,u64,u32)=tx.query_row("SELECT revision,last_operation,last_request,last_revision,last_affected FROM store_metadata WHERE id=1",[],|r|Ok((unsigned(r,0)?,unsigned(r,1)?,r.get(2)?,unsigned(r,3)?,r.get(4)?))).map_err(db)?;
        if r.operation_id < last {
            return Err(StoreError::OperationExpired);
        }
        if r.operation_id == last {
            if bytes != previous {
                return Err(StoreError::OperationConflict);
            }
            if let Action::Enqueue(requested) = &r.action {
                let current = tx
                    .query_row(
                        "SELECT sender_id,client_id,conversation_id,payload FROM pending_outbox WHERE sender_id=? AND client_id=?",
                        params![requested.sender_id, requested.client_id],
                        pending,
                    )
                    .optional()
                    .map_err(db)?;
                match current {
                    Some(current) if current != *requested => {
                        return Ok(Response::ExistingPending(current));
                    }
                    None => return Err(StoreError::OperationExpired),
                    Some(_) => {}
                }
            }
            return Ok(Response::Committed(Receipt {
                revision: last_rev,
                affected: last_affected,
                replayed: true,
            }));
        }
        if rev == i64::MAX as u64 {
            return Err(StoreError::CapacityExceeded);
        }
        let mut affected = 0;
        match &r.action {
            Action::Enqueue(p) => {
                let old=tx.query_row("SELECT sender_id,client_id,conversation_id,payload FROM pending_outbox WHERE sender_id=? AND client_id=?",params![p.sender_id,p.client_id],pending).optional().map_err(db)?;
                if let Some(old) = old {
                    return Ok(Response::ExistingPending(old));
                }
                let persisted: bool = tx
                    .query_row(
                        "SELECT EXISTS(SELECT 1 FROM messages WHERE sender_id=? AND client_id=?)",
                        params![p.sender_id, p.client_id],
                        |r| r.get(0),
                    )
                    .map_err(db)?;
                if persisted {
                    return Err(StoreError::IdentityConflict);
                }
                let count: i64 = tx
                    .query_row("SELECT count(*) FROM pending_outbox", [], |r| r.get(0))
                    .map_err(db)?;
                if count >= MAX_PENDING as i64 {
                    return Err(StoreError::CapacityExceeded);
                }
                tx.execute(
                    "INSERT INTO pending_outbox VALUES(?,?,?,?)",
                    params![p.sender_id, p.client_id, p.conversation_id, p.payload.0],
                )
                .map_err(db)?;
                affected = 1;
            }
            Action::Apply(batch) => {
                if batch.expected_revision != rev {
                    return Err(StoreError::StaleRevision);
                }
                for write in &batch.messages {
                    let m = match write {
                        MessageWrite::Insert(m) | MessageWrite::PreserveExisting(m) => m,
                    };
                    let existing = existing_message(&tx, m)?;
                    match (write, existing.as_ref()) {
                        (MessageWrite::Insert(_), Some(old)) => {
                            return Ok(Response::Existing(old.clone()));
                        }
                        (MessageWrite::PreserveExisting(_), Some(old)) if old == m => {}
                        (MessageWrite::PreserveExisting(_), _) => {
                            return Err(StoreError::StaleRevision);
                        }
                        (MessageWrite::Insert(_), None) => {
                            insert_message(&tx, m, self.limits.records)?;
                            affected += 1;
                        }
                    }
                }
                for c in &batch.conversations {
                    tx.execute("INSERT INTO conversations VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET unread=excluded.unread,summary=excluded.summary",params![c.id,c.unread as i64,c.summary.0]).map_err(db)?;
                }
                let count: i64 = tx
                    .query_row("SELECT count(*) FROM conversations", [], |r| r.get(0))
                    .map_err(db)?;
                if count > 1000 {
                    return Err(StoreError::CapacityExceeded);
                }
                if let Some(cursor) = &batch.cursor {
                    tx.execute("UPDATE sync_state SET cursor=? WHERE id=1", [&cursor.0])
                        .map_err(db)?;
                }
                for p in &batch.resolve_pending {
                    let matched:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM pending_outbox p JOIN messages m ON p.sender_id=m.sender_id AND p.client_id=m.client_id AND p.conversation_id=m.conversation_id WHERE p.sender_id=? AND p.client_id=? AND m.server_id=?)",params![p.sender_id,p.client_id,p.server_id],|r|r.get(0)).map_err(db)?;
                    if !matched {
                        return Err(StoreError::IdentityConflict);
                    }
                    tx.execute(
                        "DELETE FROM pending_outbox WHERE sender_id=? AND client_id=?",
                        params![p.sender_id, p.client_id],
                    )
                    .map_err(db)?;
                }
            }
            Action::ApplyConversationSync(batch)
            | Action::ApplyConversationSyncWithRemovals { batch, .. } => {
                if batch.expected_revision != rev {
                    return Err(StoreError::StaleRevision);
                }
                affected = conversation_sync::apply(&tx, batch)?;
                if let Action::ApplyConversationSyncWithRemovals { removed, .. } = &r.action {
                    message_sync::invalidate(&tx, removed.iter().map(String::as_str))?;
                }
            }
            Action::ApplyMessageSync(batch) => {
                if batch.expected_revision != rev {
                    return Err(StoreError::StaleRevision);
                }
                affected = message_sync::apply(&tx, r, batch, self.limits.records)?;
            }
            Action::Trim {
                conversation,
                through,
                limit,
            } => {
                // An authoritative ACK still needs the original payload while the matching send is pending.
                // 匹配的待发记录存在时，ACK 仍需要原始正文。
                affected = tx
                    .execute(
                        "UPDATE messages SET payload=NULL WHERE server_id IN (
                        SELECT m.server_id FROM messages m
                        WHERE m.conversation_id=? AND m.sequence<=? AND m.payload IS NOT NULL
                          AND NOT EXISTS (
                            SELECT 1 FROM pending_outbox p
                            WHERE p.sender_id=m.sender_id AND p.client_id=m.client_id
                              AND p.conversation_id=m.conversation_id
                          )
                        ORDER BY m.sequence LIMIT ?
                    )",
                        params![conversation, through, *limit as i64],
                    )
                    .map_err(db)? as u32;
            }
            Action::AdvanceGeneration => {
                if self.fence.generation == i64::MAX as u64 {
                    return Err(StoreError::CapacityExceeded);
                }
                tx.execute("UPDATE store_metadata SET generation=generation+1,revision=revision+1,last_operation=0,last_request=X'',last_revision=0,last_affected=0 WHERE id=1",[]).map_err(db)?;
                tx.commit().map_err(|_| StoreError::CommitOutcomeUnknown)?;
                self.fence.generation += 1;
                return Ok(Response::Generation(self.fence.clone()));
            }
            _ => return Err(StoreError::InvalidInput),
        }
        tx.execute("UPDATE store_metadata SET revision=?,last_operation=?,last_request=?,last_revision=?,last_affected=? WHERE id=1",params![(rev+1) as i64,r.operation_id as i64,bytes,(rev+1) as i64,affected]).map_err(db)?;
        tx.commit().map_err(|_| StoreError::CommitOutcomeUnknown)?;
        Ok(Response::Committed(Receipt {
            revision: rev + 1,
            affected,
            replayed: false,
        }))
    }
}

impl SqliteStore {
    fn update_pending_inner(
        &mut self,
        mutation: PendingMutation,
    ) -> Result<PendingReceipt, StoreError> {
        mutation.validate()?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(db)?;
        let rev = tx
            .query_row("SELECT revision FROM store_metadata WHERE id=1", [], |r| {
                unsigned(r, 0)
            })
            .map_err(db)?;
        if mutation.expected_revision != rev {
            return Err(StoreError::StaleRevision);
        }
        if rev == i64::MAX as u64 {
            return Err(StoreError::CapacityExceeded);
        }
        let current: Option<String> = tx
            .query_row(
                "SELECT conversation_id FROM pending_outbox WHERE sender_id=? AND client_id=?",
                params![mutation.identity.sender_id, mutation.identity.client_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(db)?;
        if current.as_deref() != Some(mutation.identity.conversation_id.as_str()) {
            return Err(StoreError::IdentityConflict);
        }
        let changed = tx
            .execute(
                "UPDATE pending_outbox SET payload=? WHERE sender_id=? AND client_id=? AND conversation_id=?",
                params![
                    mutation.payload.0,
                    mutation.identity.sender_id,
                    mutation.identity.client_id,
                    mutation.identity.conversation_id
                ],
            )
            .map_err(db)?;
        if changed != 1 {
            return Err(StoreError::IdentityConflict);
        }
        tx.execute(
            "UPDATE store_metadata SET revision=revision+1 WHERE id=1",
            [],
        )
        .map_err(db)?;
        tx.commit().map_err(|_| StoreError::CommitOutcomeUnknown)?;
        Ok(PendingReceipt { revision: rev + 1 })
    }

    fn remove_pending_inner(
        &mut self,
        removal: PendingRemoval,
    ) -> Result<PendingReceipt, StoreError> {
        removal.validate()?;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(db)?;
        let rev = tx
            .query_row("SELECT revision FROM store_metadata WHERE id=1", [], |r| {
                unsigned(r, 0)
            })
            .map_err(db)?;
        if removal.expected_revision != rev {
            return Err(StoreError::StaleRevision);
        }
        if rev == i64::MAX as u64 {
            return Err(StoreError::CapacityExceeded);
        }
        let changed = tx
            .execute(
                "DELETE FROM pending_outbox WHERE sender_id=? AND client_id=? AND conversation_id=?",
                params![
                    removal.identity.sender_id,
                    removal.identity.client_id,
                    removal.identity.conversation_id
                ],
            )
            .map_err(db)?;
        if changed != 1 {
            return Err(StoreError::IdentityConflict);
        }
        tx.execute(
            "UPDATE store_metadata SET revision=revision+1 WHERE id=1",
            [],
        )
        .map_err(db)?;
        tx.commit().map_err(|_| StoreError::CommitOutcomeUnknown)?;
        Ok(PendingReceipt { revision: rev + 1 })
    }

    fn note_pending_failure(&mut self, result: &Result<PendingReceipt, StoreError>) {
        if matches!(
            result,
            Err(StoreError::Corrupt | StoreError::CommitOutcomeUnknown)
        ) {
            self.requires_reopen = true;
        }
    }
}

impl PendingMutationStore for SqliteStore {
    fn current_fence(&self) -> &Fence {
        &self.fence
    }

    fn update_pending(&mut self, mutation: PendingMutation) -> Result<PendingReceipt, StoreError> {
        if self.requires_reopen {
            return Err(StoreError::RecoveryRequired);
        }
        let result = self.update_pending_inner(mutation);
        self.note_pending_failure(&result);
        result
    }

    fn remove_pending(&mut self, removal: PendingRemoval) -> Result<PendingReceipt, StoreError> {
        if self.requires_reopen {
            return Err(StoreError::RecoveryRequired);
        }
        let result = self.remove_pending_inner(removal);
        self.note_pending_failure(&result);
        result
    }
}

#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests {
    use super::*;
    use crate::Limits;

    #[test]
    fn pending_mutations_fail_closed_after_requires_reopen() {
        let base = if cfg!(target_os = "macos") {
            std::path::PathBuf::from("/private/tmp")
        } else {
            std::env::temp_dir()
        };
        let root = base.join(format!("newim-pending-freeze-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let mut store = SqliteStore::open(&root, "alice", Limits::default()).unwrap();
        store.note_pending_failure(&Err(StoreError::CommitOutcomeUnknown));
        assert!(store.requires_reopen);
        let identity = PendingIdentity {
            sender_id: "alice".into(),
            client_id: "client".into(),
            conversation_id: "room".into(),
        };
        assert_eq!(
            store.update_pending(PendingMutation {
                expected_revision: 0,
                identity: identity.clone(),
                payload: Blob(vec![1]),
            }),
            Err(StoreError::RecoveryRequired)
        );
        assert_eq!(
            store.remove_pending(PendingRemoval {
                expected_revision: 0,
                identity,
            }),
            Err(StoreError::RecoveryRequired)
        );
        drop(store);
        let _ = std::fs::remove_dir_all(root);
    }
}
