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
pub mod events;
pub(crate) mod runtime;
#[cfg(test)]
mod stack_tests;

use crate::client::timeline::snapshot::{self as timeline_snapshot, TimelineSnapshot};
use allo_isolate::ffi::DartPostCObjectFnType;
use std::ffi::{CStr, CString, c_char};
use std::sync::Arc;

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
        runtime::post_command_result(
            request_id,
            Err(crate::error::HubError::invalid("Invalid command name")),
        );
        return;
    };
    let Some(args) = (unsafe { utf8_arg(args, args_len) }) else {
        runtime::post_command_result(
            request_id,
            Err(crate::error::HubError::invalid("Invalid command arguments")),
        );
        return;
    };
    let payload = unsafe { bytes_arg(payload, payload_len) };
    let command = issued_command(name, args, payload);
    runtime::spawn_command(request_id, async move {
        runtime::post_command_result(request_id, command.await);
    });
}

/// Runs a command as issued now, by the current session and isolate.
fn issued_command(
    name: String,
    args: String,
    payload: Vec<u8>,
) -> impl Future<Output = Result<runtime::CommandOutput, crate::error::HubError>> + Send {
    let port = runtime::port_generation();
    runtime::run_in_port_generation(
        port,
        crate::client::issue(async move { commands::dispatch(&name, &args, payload).await }),
    )
}

/// Acquires the current snapshot for a room, or null if none is published.
/// The caller owns one reference and must call `meteor_snapshot_release`.
///
/// `timeline_key` is a room id, or a thread timeline key (see
/// `client::TimelineTarget::key`).
///
/// # Safety
/// `timeline_key` must point to `timeline_key_len` valid UTF-8 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_timeline_snapshot(
    timeline_key: *const u8,
    timeline_key_len: usize,
) -> *const TimelineSnapshot {
    let Some(timeline_key) = (unsafe { utf8_arg(timeline_key, timeline_key_len) }) else {
        return std::ptr::null();
    };
    match timeline_snapshot::current(&timeline_key) {
        Some(snapshot) => Arc::into_raw(snapshot),
        None => std::ptr::null(),
    }
}

/// # Safety
/// `snapshot` must come from `meteor_timeline_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_snapshot_revision(snapshot: *const TimelineSnapshot) -> u64 {
    unsafe { snapshot.as_ref() }.map_or(0, |snapshot| snapshot.revision)
}

/// # Safety
/// `snapshot` must come from `meteor_timeline_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_snapshot_len(snapshot: *const TimelineSnapshot) -> u32 {
    unsafe { snapshot.as_ref() }.map_or(0, |snapshot| snapshot.items.len() as u32)
}

/// Returns the index of the oldest unread message, the first one after the
/// `m.fully_read` marker, or -1 when the snapshot has no marker.
///
/// # Safety
/// `snapshot` must come from `meteor_timeline_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_snapshot_read_marker_index(
    snapshot: *const TimelineSnapshot,
) -> i64 {
    unsafe { snapshot.as_ref() }
        .and_then(|snapshot| snapshot.read_marker_index)
        .map_or(-1, |index| index as i64)
}

/// Returns the item's identity+version stamp, or 0 when out of range. Equal
/// stamps guarantee byte-identical payloads, which lets Dart skip decoding.
///
/// # Safety
/// `snapshot` must come from `meteor_timeline_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_snapshot_item_revision(
    snapshot: *const TimelineSnapshot,
    index: u32,
) -> u64 {
    unsafe { snapshot.as_ref() }
        .and_then(|snapshot| snapshot.items.get(index as usize))
        .map_or(0, |item| item.revision)
}

/// Returns the JSON-encoded `ChatMessageData` for an item. The slice stays
/// valid until the snapshot is released.
///
/// # Safety
/// `snapshot` must come from `meteor_timeline_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_snapshot_item_bytes(
    snapshot: *const TimelineSnapshot,
    index: u32,
) -> MeteorSlice {
    unsafe { snapshot.as_ref() }
        .and_then(|snapshot| snapshot.items.get(index as usize))
        .map_or(MeteorSlice::EMPTY, |item| MeteorSlice {
            ptr: item.encoded.as_ptr(),
            len: item.encoded.len() as u32,
        })
}

/// # Safety
/// `snapshot` must come from `meteor_timeline_snapshot` and be released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_snapshot_release(snapshot: *const TimelineSnapshot) {
    if !snapshot.is_null() {
        drop(unsafe { Arc::from_raw(snapshot) });
    }
}

/// Resolves an `event_id_only` push into displayable content and returns it as
/// a NUL-terminated JSON `PushNotificationData` document. Blocks the calling
/// thread (up to ~25 s) and does not require `meteor_init`, so notification
/// service extensions and background isolates can call it directly. The
/// returned string must be released with `meteor_string_free`.
///
/// `account_id` is the account the push named, null when it named none.
///
/// # Safety
/// Every argument must be a valid NUL-terminated UTF-8 string, `account_id`
/// may also be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_fetch_notification(
    data_dir: *const c_char,
    account_id: *const c_char,
    room_id: *const c_char,
    event_id: *const c_char,
) -> *mut c_char {
    let (Some(data_dir), Some(room_id), Some(event_id)) = (
        unsafe { c_str_arg(data_dir) },
        unsafe { c_str_arg(room_id) },
        unsafe { c_str_arg(event_id) },
    ) else {
        return std::ptr::null_mut();
    };
    let named_account = unsafe { c_str_arg(account_id) };
    if !account_id.is_null() && named_account.is_none() {
        return std::ptr::null_mut();
    }

    let data = crate::client::fetch_push_notification_blocking(
        &data_dir,
        named_account.as_deref(),
        &room_id,
        &event_id,
    );
    let Ok(json) = serde_json::to_string(&data) else {
        return std::ptr::null_mut();
    };
    CString::new(json).map_or(std::ptr::null_mut(), CString::into_raw)
}

/// Runs a button of a message notification, blocking the calling thread for
/// up to ~25 s. Like `meteor_fetch_notification` it needs no `meteor_init`.
/// Returns a `NotificationActionOutcome`.
///
/// `account_id`, `read_up_to` and `reply` may be null; `account_id` is the
/// account the notification belongs to, `read_up_to` the event to mark as
/// read up to, and `reply` the message to send to the room first.
///
/// # Safety
/// Every argument must be null or a valid NUL-terminated UTF-8 string, and
/// `data_dir` and `room_id` must not be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_notification_action(
    data_dir: *const c_char,
    account_id: *const c_char,
    room_id: *const c_char,
    read_up_to: *const c_char,
    reply: *const c_char,
) -> i32 {
    use crate::client::{
        NotificationAction, NotificationActionOutcome, perform_notification_action_blocking,
    };

    let reply_text = unsafe { c_str_arg(reply) };
    let (Some(data_dir), Some(room_id)) = (unsafe { c_str_arg(data_dir) }, unsafe {
        c_str_arg(room_id)
    }) else {
        return NotificationActionOutcome::ReplyNotSent as i32;
    };
    let account = unsafe { c_str_arg(account_id) };
    let read_up_to = unsafe { c_str_arg(read_up_to) };
    let action = NotificationAction {
        room_id: &room_id,
        read_up_to: read_up_to.as_deref(),
        reply: reply_text.as_deref(),
    };
    perform_notification_action_blocking(&data_dir, account.as_deref(), &action) as i32
}

/// # Safety
/// `s` must come from `meteor_fetch_notification` and be freed exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

unsafe fn c_str_arg(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .ok()
        .map(str::to_owned)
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
