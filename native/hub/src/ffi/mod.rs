//! Hand-written C ABI exposed to Dart.
//!
//! Three interaction styles are supported:
//! - **Sync query**: `meteor_timeline_snapshot` + `meteor_snapshot_*` read an
//!   immutable, reference-counted snapshot without touching any tokio lock, so
//!   Dart can call them from `build()`.
//! - **Async command**: `meteor_command` spawns work on the hub's tokio runtime
//!   and posts a command-result message tagged with the caller's `request_id`.
//! - **Event**: Rust pushes named JSON events through the Dart native port
//!   registered by `meteor_init`.

mod commands;
#[allow(dead_code, reason = "the account runtime is what emits these")]
pub mod events;
pub(crate) mod runtime;

use allo_isolate::ffi::DartPostCObjectFnType;
use meteor_dto::HubError;
use std::ffi::{CString, c_char, c_void};

/// Borrowed view into memory owned by a live snapshot.
#[repr(C)]
pub struct MeteorSlice {
    pub ptr: *const u8,
    pub len: u32,
}

impl MeteorSlice {
    const EMPTY: Self = Self {
        ptr: std::ptr::null(),
        len: 0,
    };
}

/// Registers the Dart native port used for all Rust-to-Dart traffic and starts
/// the hub runtime if it is not running yet. Returns the port generation,
/// which Dart folds into its command request ids.
///
/// # Safety
/// `post_cobject` must be `NativeApi.postCObject` obtained from Dart.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_init(post_cobject: DartPostCObjectFnType, port: i64) -> u32 {
    unsafe { runtime::initialize(post_cobject, port) }
}

/// Runs a named command asynchronously. `args` is a UTF-8 JSON object and
/// `payload` an optional byte buffer; both are copied before returning, so the
/// caller may free them immediately. The result is posted to the Dart port with
/// `request_id`.
///
/// # Safety
/// Each pointer must be valid for its length (or null when the length is 0).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_command(
    name: *const u8,
    name_len: usize,
    args: *const u8,
    args_len: usize,
    payload: *const u8,
    payload_len: usize,
    request_id: u64,
) {
    let Some(name) = (unsafe { utf8_arg(name, name_len) }) else {
        runtime::post_command_result(request_id, Err(HubError::invalid("Invalid command name")));
        return;
    };
    let Some(args) = (unsafe { utf8_arg(args, args_len) }) else {
        runtime::post_command_result(
            request_id,
            Err(HubError::invalid("Invalid command arguments")),
        );
        return;
    };
    let payload = unsafe { bytes_arg(payload, payload_len) };
    let command = issued_command(name, args, payload);
    runtime::spawn_command(request_id, async move {
        runtime::post_command_result(request_id, command.await);
    });
}

/// Runs a command as issued now, by the current isolate.
fn issued_command(
    name: String,
    args: String,
    payload: Vec<u8>,
) -> impl Future<Output = Result<runtime::CommandOutput, HubError>> + Send {
    let port = runtime::port_generation();
    runtime::run_in_port_generation(port, async move {
        let call = commands::Call {
            name: &name,
            args: &args,
            payload,
        };
        commands::dispatch(call).await
    })
}

/// Acquires the current snapshot for a timeline. No timeline is ported yet, so
/// there is none, and Dart never holds a snapshot to pass to the
/// `meteor_snapshot_*` functions below.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_timeline_snapshot(
    _timeline_key: *const u8,
    _timeline_key_len: usize,
) -> *const c_void {
    std::ptr::null()
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_snapshot_revision(_snapshot: *const c_void) -> u64 {
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_snapshot_len(_snapshot: *const c_void) -> u32 {
    0
}

/// -1: the snapshot has no read marker.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_snapshot_read_marker_index(_snapshot: *const c_void) -> i64 {
    -1
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_snapshot_item_revision(_snapshot: *const c_void, _index: u32) -> u64 {
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_snapshot_item_bytes(_snapshot: *const c_void, _index: u32) -> MeteorSlice {
    MeteorSlice::EMPTY
}

#[unsafe(no_mangle)]
pub extern "C" fn meteor_snapshot_release(_snapshot: *const c_void) {}

/// Resolves an `event_id_only` push into a NUL-terminated JSON
/// `PushNotificationData` document, released with `meteor_string_free`. Not
/// ported yet: null, which callers treat as a push that could not be resolved.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_fetch_notification(
    _data_dir: *const c_char,
    _account_id: *const c_char,
    _room_id: *const c_char,
    _event_id: *const c_char,
) -> *mut c_char {
    std::ptr::null_mut()
}

/// The outcome of a notification action that sent nothing, which the
/// notification tells the user about.
const NOTIFICATION_ACTION_REPLY_NOT_SENT: i32 = 1;

/// Runs a button of a message notification. Not ported yet, so nothing is sent.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_notification_action(
    _data_dir: *const c_char,
    _account_id: *const c_char,
    _room_id: *const c_char,
    _read_up_to: *const c_char,
    _reply: *const c_char,
) -> i32 {
    NOTIFICATION_ACTION_REPLY_NOT_SENT
}

/// # Safety
/// `s` must come from `meteor_fetch_notification` and be freed exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

unsafe fn utf8_arg(ptr: *const u8, len: usize) -> Option<String> {
    if len == 0 {
        return Some(String::new());
    }
    if ptr.is_null() {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
    std::str::from_utf8(bytes).ok().map(str::to_owned)
}

unsafe fn bytes_arg(ptr: *const u8, len: usize) -> Vec<u8> {
    if ptr.is_null() || len == 0 {
        return Vec::new();
    }
    unsafe { std::slice::from_raw_parts(ptr, len) }.to_vec()
}
