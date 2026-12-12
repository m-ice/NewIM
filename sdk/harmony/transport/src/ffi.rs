use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::slice;

use crate::{Connection, Event, Failure, Gateway, MAX_SUBSCRIPTION_BYTES, SubmitError};

const OK: i32 = 0;
const INVALID: i32 = 1;
const CLOSED: i32 = 2;
const BUSY: i32 = 3;
const EMPTY: i32 = 4;
const NEED_SPACE: i32 = 5;
const INTERNAL: i32 = 7;

pub struct Transport {
    connection: Connection,
    pending: Option<Event>,
}

#[repr(C)]
pub struct TransportEvent {
    kind: u32,
    detail: u32,
    size: usize,
}

fn boundary(run: impl FnOnce() -> i32) -> i32 {
    catch_unwind(AssertUnwindSafe(run)).unwrap_or(INTERNAL)
}

unsafe fn bytes<'a>(input: *const u8, len: usize, max: usize) -> Option<&'a [u8]> {
    if input.is_null() || len == 0 || len > max {
        return None;
    }
    // The N-API bridge owns the buffers throughout each synchronous ABI call.
    Some(unsafe { slice::from_raw_parts(input, len) })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn newim_harmony_wss_open(
    origin: *const u8,
    origin_len: usize,
    bearer: *const u8,
    bearer_len: usize,
    pem: *const u8,
    pem_len: usize,
    out: *mut *mut Transport,
) -> i32 {
    boundary(|| {
        if out.is_null() || !out.is_aligned() {
            return INVALID;
        }
        unsafe { out.write(ptr::null_mut()) };
        let origin =
            unsafe { bytes(origin, origin_len, 1024) }.and_then(|v| str::from_utf8(v).ok());
        let bearer =
            unsafe { bytes(bearer, bearer_len, 4096) }.and_then(|v| str::from_utf8(v).ok());
        let pem = unsafe { bytes(pem, pem_len, 512 * 1024) };
        let (Some(origin), Some(bearer), Some(pem)) = (origin, bearer, pem) else {
            return INVALID;
        };
        let Ok(gateway) = Gateway::new(origin, pem) else {
            return INVALID;
        };
        match Connection::start(gateway, bearer) {
            Ok(connection) => {
                let transport = Box::new(Transport {
                    connection,
                    pending: None,
                });
                unsafe { out.write(Box::into_raw(transport)) };
                OK
            }
            Err(Failure::Temporary) => BUSY,
            Err(_) => INVALID,
        }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn newim_harmony_wss_subscribe(
    transport: *mut Transport,
    input: *const u8,
    len: usize,
) -> i32 {
    boundary(|| {
        if transport.is_null() || !transport.is_aligned() {
            return CLOSED;
        }
        let transport = unsafe { &mut *transport };
        let text = unsafe { bytes(input, len, MAX_SUBSCRIPTION_BYTES) }
            .and_then(|v| str::from_utf8(v).ok());
        let Some(text) = text else { return INVALID };
        match transport.connection.subscribe(text.to_owned()) {
            Ok(()) => OK,
            Err(SubmitError::Invalid) => INVALID,
            Err(SubmitError::Busy) => BUSY,
            Err(SubmitError::Closed) => CLOSED,
        }
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn newim_harmony_wss_next(
    transport: *mut Transport,
    out: *mut TransportEvent,
    payload: *mut u8,
    capacity: usize,
) -> i32 {
    boundary(|| {
        if transport.is_null() || !transport.is_aligned() {
            return CLOSED;
        }
        if out.is_null() || !out.is_aligned() || (payload.is_null() && capacity != 0) {
            return INVALID;
        }
        let transport = unsafe { &mut *transport };
        let Some(event) = transport
            .pending
            .take()
            .or_else(|| transport.connection.next_event())
        else {
            return EMPTY;
        };
        let (kind, detail, text) = match &event {
            Event::Opened => (1, 0, ""),
            Event::Subscribed => (2, 0, ""),
            Event::Text(text) => (3, 0, text.as_str()),
            Event::Closed { code, reason } => (4, u32::from(*code), reason.as_str()),
            Event::Failed(failure) => {
                let detail = match failure {
                    Failure::Temporary => 1,
                    Failure::Unauthorized => 2,
                    Failure::Protocol => 3,
                };
                (5, detail, "")
            }
        };
        let size = text.len();
        unsafe { out.write(TransportEvent { kind, detail, size }) };
        if capacity < size {
            transport.pending = Some(event);
            return NEED_SPACE;
        }
        if size != 0 {
            unsafe { ptr::copy_nonoverlapping(text.as_ptr(), payload, size) };
        }
        OK
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn newim_harmony_wss_close(transport: *mut Transport) -> i32 {
    boundary(|| {
        if transport.is_null() || !transport.is_aligned() {
            return CLOSED;
        }
        unsafe { drop(Box::from_raw(transport)) };
        OK
    })
}
