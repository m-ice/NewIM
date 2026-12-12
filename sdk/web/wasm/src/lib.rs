//! Byte buffers and a single shared SDK session for the browser Worker.
#![deny(unsafe_op_in_unsafe_fn)]

mod host;
mod store;

use newim_native::{MAX_EVENT_BYTES, Session, Status};
use newim_sdk_core::store::{Fence, StoreError};
use newim_web_sqlite::BROWSER_SNAPSHOT_BYTES;
use serde::Deserialize;
use std::{cell::RefCell, mem};
use store::BrowserStore;

const MAX_METADATA_BYTES: usize = 2048;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Account {
    account: String,
    instance: String,
    generation: String,
}

impl Account {
    fn fence(self) -> Result<Fence, StoreError> {
        let generation: u64 = self
            .generation
            .parse()
            .map_err(|_| StoreError::InvalidInput)?;
        if generation == 0
            || generation > i64::MAX as u64
            || self.generation != generation.to_string()
        {
            return Err(StoreError::InvalidInput);
        }
        Ok(Fence {
            account: self.account,
            instance: self.instance,
            generation,
        })
    }
}

#[derive(Default)]
struct Worker {
    input: Vec<u8>,
    snapshot: Vec<u8>,
    revision: u64,
    checkpoint: bool,
    session: Option<Session<BrowserStore>>,
    error: Option<&'static str>,
}

thread_local! { static WORKER: RefCell<Worker> = RefCell::new(Worker::default()); }

impl Worker {
    fn fail(&mut self, error: StoreError) -> i32 {
        self.error = Some(error.code());
        Status::from(error) as i32
    }

    fn open(&mut self, metadata_len: usize) -> Result<(), StoreError> {
        if self.session.is_some()
            || metadata_len == 0
            || metadata_len > MAX_METADATA_BYTES
            || metadata_len > self.input.len()
        {
            return Err(StoreError::InvalidInput);
        }
        let input = mem::take(&mut self.input);
        let (metadata, bytes) = input.split_at(metadata_len);
        let account: Account =
            serde_json::from_slice(metadata).map_err(|_| StoreError::InvalidInput)?;
        let (store, revision) = BrowserStore::open(account.fence()?, bytes)?;
        self.revision = match revision {
            Some(durable) => durable,
            None => store.sqlite.browser_revision()?,
        };
        self.checkpoint = revision.is_none();
        let mut session = Session::new(store).map_err(|_| StoreError::RecoveryRequired)?;
        session.set_monotonic_clock(host::monotonic_now);
        self.session = Some(session);
        Ok(())
    }

    fn submit(&mut self) -> i32 {
        let Some(session) = self.session.as_mut() else {
            return Status::Closed as i32;
        };
        session.store_view().take_error();
        let status = session.submit(&self.input).err().unwrap_or(Status::Ok);
        if status == Status::InvalidInput
            && (session.peek().is_some()
                || session.store_view().sqlite.browser_revision() != Ok(self.revision))
        {
            return self.fail(StoreError::RecoveryRequired);
        }
        if matches!(status, Status::InternalFailure | Status::StoreUnavailable) {
            self.error = Some(
                session
                    .store_view()
                    .take_error()
                    .unwrap_or(StoreError::RecoveryRequired)
                    .code(),
            );
        }
        status as i32
    }

    fn snapshot(&mut self) -> Result<(), StoreError> {
        self.snapshot.clear();
        let session = self.session.as_mut().ok_or(StoreError::RecoveryRequired)?;
        let store = &mut session.store_view().sqlite;
        let revision = store.browser_revision()?;
        if self.checkpoint || self.revision != revision {
            let data = store.browser_snapshot()?;
            self.snapshot
                .try_reserve_exact(data.len())
                .map_err(|_| StoreError::StorageFull)?;
            self.snapshot.extend_from_slice(&data);
            self.revision = revision;
            self.checkpoint = false;
        }
        Ok(())
    }
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_abi_version() -> u32 {
    1
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_reserve(length: usize) -> usize {
    WORKER.with_borrow_mut(|worker| {
        worker.error = None;
        let limit = if worker.session.is_some() {
            MAX_EVENT_BYTES
        } else {
            BROWSER_SNAPSHOT_BYTES + MAX_METADATA_BYTES
        };
        if length == 0 || length > limit {
            worker.fail(StoreError::InvalidInput);
            return 0;
        }
        worker.input.clear();
        if worker.input.try_reserve_exact(length).is_err() {
            worker.fail(StoreError::StorageFull);
            return 0;
        }
        worker.input.resize(length, 0);
        worker.input.as_mut_ptr() as usize
    })
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_open(metadata_len: usize) -> i32 {
    WORKER.with_borrow_mut(|worker| match worker.open(metadata_len) {
        Ok(()) => Status::Ok as i32,
        Err(error) => worker.fail(error),
    })
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_submit() -> i32 {
    WORKER.with_borrow_mut(Worker::submit)
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_generation() -> u64 {
    WORKER.with_borrow_mut(|worker| {
        worker
            .session
            .as_mut()
            .map_or(0, |session| session.store_view().sqlite.fence().generation)
    })
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_snapshot() -> i32 {
    WORKER.with_borrow_mut(|worker| match worker.snapshot() {
        Ok(()) => Status::Ok as i32,
        Err(error) => worker.fail(error),
    })
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_snapshot_ptr() -> usize {
    WORKER.with_borrow(|worker| worker.snapshot.as_ptr() as usize)
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_snapshot_len() -> usize {
    WORKER.with_borrow(|worker| worker.snapshot.len())
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_event_ptr() -> usize {
    WORKER.with_borrow(|worker| {
        worker
            .session
            .as_ref()
            .and_then(Session::peek)
            .map_or(0, |body| body.as_ptr() as usize)
    })
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_event_len() -> usize {
    WORKER.with_borrow(|worker| {
        worker
            .session
            .as_ref()
            .and_then(Session::peek)
            .map_or(0, <[u8]>::len)
    })
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_pop_event() {
    WORKER.with_borrow_mut(|worker| {
        if let Some(session) = &mut worker.session {
            session.pop();
        }
    });
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_error_ptr() -> usize {
    WORKER.with_borrow(|worker| worker.error.map_or(0, |code| code.as_ptr() as usize))
}

#[unsafe(no_mangle)]
extern "C" fn newim_web_error_len() -> usize {
    WORKER.with_borrow(|worker| worker.error.map_or(0, str::len))
}
