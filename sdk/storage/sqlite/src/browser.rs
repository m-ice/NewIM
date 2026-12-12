use crate::{Limits, SqliteStore, configure_limits, db, migrations, operations, verify_engine};
use newim_sdk_core::store::{Action, Fence, Request, Response, StoreError, validate_request};
use rusqlite::{Connection, params, serialize::Data};
use std::time::Duration;

pub const BROWSER_SNAPSHOT_BYTES: usize = 60 * 1024 * 1024;
const PAGE_BYTES: u32 = 4096;
const MAX_PAGES: u32 = BROWSER_SNAPSHOT_BYTES as u32 / PAGE_BYTES;

fn validate_image(bytes: &[u8]) -> Result<(), StoreError> {
    if bytes.len() > BROWSER_SNAPSHOT_BYTES {
        return Err(StoreError::CapacityExceeded);
    }
    if bytes.len() < PAGE_BYTES as usize
        || !bytes.len().is_multiple_of(PAGE_BYTES as usize)
        || !bytes.starts_with(b"SQLite format 3\0")
        || u16::from_be_bytes([bytes[16], bytes[17]]) != PAGE_BYTES as u16
        || bytes[18..20] != [1, 1]
    {
        return Err(StoreError::Corrupt);
    }
    Ok(())
}

impl SqliteStore {
    /// 从持久快照打开浏览器内存视图，并返回已持久的修订。
    /// Open a browser memory view and report its already durable revision, if any.
    pub fn open_browser(fence: Fence, snapshot: &[u8]) -> Result<(Self, Option<u64>), StoreError> {
        validate_request(&Request {
            fence: fence.clone(),
            operation_id: 1,
            action: Action::Metrics,
        })?;
        verify_engine()?;
        let new = snapshot.is_empty();
        let mut conn = Connection::open_in_memory().map_err(db)?;
        if new {
            if fence.generation != 1 {
                return Err(StoreError::StaleGeneration);
            }
            conn.pragma_update(None, "page_size", PAGE_BYTES)
                .map_err(db)?;
        } else {
            validate_image(snapshot)?;
            conn.deserialize_read_exact("main", snapshot, snapshot.len(), false)
                .map_err(db)?;
            if conn
                .pragma_query_value(None, "page_count", |row| row.get::<_, u32>(0))
                .map_err(db)? as usize
                != snapshot.len() / PAGE_BYTES as usize
            {
                return Err(StoreError::Corrupt);
            }
        }
        conn.busy_timeout(Duration::ZERO).map_err(db)?;
        configure_limits(&conn)?;
        conn.execute_batch(
            "PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY;",
        )
        .map_err(db)?;
        conn.pragma_update(None, "max_page_count", MAX_PAGES)
            .map_err(db)?;
        let mut checks = 0;
        // Bound the integrity check and migration work on a synchronous Worker.
        conn.progress_handler(
            1000,
            Some(move || {
                checks += 1;
                checks >= 30_000
            }),
        )
        .map_err(db)?;
        let integrity: String = conn
            .query_row("PRAGMA quick_check(1)", [], |row| row.get(0))
            .map_err(db)?;
        if integrity != "ok" {
            return Err(StoreError::Corrupt);
        }
        let version: i64 = conn
            .pragma_query_value(None, "user_version", |row| row.get(0))
            .map_err(db)?;
        migrations::apply(&mut conn, &fence.account, false, new)?;
        if new {
            conn.execute(
                "UPDATE store_metadata SET instance=?1 WHERE id=1",
                [&fence.instance],
            )
            .map_err(db)?;
        }
        let (matches, recovery): (bool, bool) = conn.query_row(
            "SELECT account=?1 AND instance=?2 AND generation=?3,recovery_required FROM store_metadata WHERE id=1",
            params![fence.account, fence.instance, fence.generation as i64],
            |row| Ok((row.get(0)?, row.get(1)?)),
        ).map_err(operations::row_read_error)?;
        if !matches {
            return Err(StoreError::StaleGeneration);
        }
        if recovery {
            return Err(StoreError::RecoveryRequired);
        }
        conn.progress_handler(0, None::<fn() -> bool>).map_err(db)?;
        let revision = if version == migrations::VERSION {
            Some(operations::revision(&conn)?)
        } else {
            None
        };
        Ok((
            Self {
                conn,
                fence,
                limits: Limits {
                    pages: MAX_PAGES,
                    ..Limits::default()
                },
                completion: None,
                requires_reopen: false,
            },
            revision,
        ))
    }

    /// 读取内存视图修订 / Read the memory view revision.
    pub fn browser_revision(&self) -> Result<u64, StoreError> {
        if self.requires_reopen {
            return Err(StoreError::RecoveryRequired);
        }
        operations::revision(&self.conn)
    }

    /// 读出待提交给 IndexedDB 的视图 / Read the image to be committed by IndexedDB.
    pub fn browser_snapshot(&mut self) -> Result<Data<'_>, StoreError> {
        let (length, _) = self.storage_sizes()?;
        if length > BROWSER_SNAPSHOT_BYTES as u64 {
            return Err(StoreError::CapacityExceeded);
        }
        let data = self.conn.serialize("main").map_err(db)?;
        validate_image(&data)?;
        Ok(data)
    }

    pub(crate) fn storage_sizes(&self) -> Result<(u64, u64), StoreError> {
        let pages: u64 = self
            .conn
            .pragma_query_value(None, "page_count", |row| operations::unsigned(row, 0))
            .map_err(db)?;
        Ok((pages * u64::from(PAGE_BYTES), 0))
    }

    pub(crate) fn compact(&self, _budget_ms: u64) -> Result<Response, StoreError> {
        // The browser always reuses free pages. File compaction is a desktop maintenance action.
        Err(StoreError::UnsupportedEngine)
    }
}
