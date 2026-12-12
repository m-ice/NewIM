use sqlite_wasm_rs::host::LocalTime;

#[link(wasm_import_module = "newim")]
unsafe extern "C" {
    fn epoch_millis(out: *mut i64) -> i32;
    fn entropy(out: *mut u8, len: usize) -> i32;
    fn monotonic_millis() -> f64;
}

pub(crate) fn monotonic_now() -> f64 {
    unsafe { monotonic_millis() }
}

// The memory store is confined to a Worker and has no busy timeout.
#[unsafe(no_mangle)]
extern "C" fn rust_sqlite_wasm_host_sleep(_: u64, _: u32) {}

#[unsafe(no_mangle)]
unsafe extern "C" fn rust_sqlite_wasm_host_random(out: *mut u8, len: usize) -> usize {
    if unsafe { entropy(out, len) } == 0 {
        len
    } else {
        0
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn rust_sqlite_wasm_host_fill_entropy(out: *mut u8, len: usize) -> i32 {
    unsafe { entropy(out, len) }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn rust_sqlite_wasm_host_epoch_timestamp_in_ms(out: *mut i64) -> i32 {
    unsafe { epoch_millis(out) }
}

#[unsafe(no_mangle)]
extern "C" fn rust_sqlite_wasm_host_localtime(_: i64, _: *mut LocalTime) -> i32 {
    sqlite_wasm_rs::host::Error::Unsupported as i32
}
