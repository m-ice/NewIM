//! Host-driven SDK session engine and its native C entry points.
#![deny(unsafe_op_in_unsafe_fn)]

#[cfg(feature = "sqlite")]
mod abi;
mod client;
mod codec;
mod friend;
mod friend_sync;
mod history;
mod outbound;
mod settings;
mod store;
mod view;

#[cfg(feature = "sqlite")]
pub use abi::*;
pub use client::Client as Session;
pub use store::SessionStore;

use newim_sdk_core::store::StoreError;
use std::sync::atomic::{AtomicU64, Ordering};

pub const MAX_EVENT_BYTES: usize = 1024 * 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i32)]
pub enum Status {
    Ok = 0,
    InvalidInput = 1,
    Closed = 2,
    Busy = 3,
    NoEvent = 4,
    BufferTooSmall = 5,
    StoreUnavailable = 6,
    InternalFailure = 7,
}

type Result<T> = std::result::Result<T, Status>;

impl From<StoreError> for Status {
    fn from(error: StoreError) -> Self {
        match error {
            StoreError::InvalidInput => Self::InvalidInput,
            StoreError::Busy => Self::Busy,
            _ => Self::StoreUnavailable,
        }
    }
}

fn id() -> Result<u64> {
    static NEXT_ID: AtomicU64 = AtomicU64::new(1);
    NEXT_ID
        .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |id| id.checked_add(1))
        .map_err(|_| Status::InternalFailure)
}
