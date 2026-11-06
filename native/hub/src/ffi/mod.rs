//! Hand-written C ABI exposed to Dart.
//!
//! Three interaction styles are supported:
//! - **Sync query**: `meteor_account_timeline_snapshot` + `meteor_snapshot_*` read an
//!   immutable, reference-counted snapshot without touching any tokio lock, so
//!   Dart can call them from `build()`.
//! - **Async command**: `meteor_account_command` spawns work on the hub's tokio runtime
//!   and posts a command-result message tagged with the caller's `request_id`.
//! - **Event**: Rust pushes named JSON events, tagged with their account,
//!   through the Dart native port registered by `meteor_init`.
//!
//! Commands and snapshot reads always say whose they are. Dart knows which
//! account it shows; going by the one in front here instead would let a page
//! that has not heard of a switch yet act on the account that replaced its own.

mod accounts;
mod commands;
mod events;
#[cfg(feature = "headless")]
pub mod headless;
pub(crate) mod runtime;
#[cfg(test)]
mod test_fixture;

use accounts::manager;
use allo_isolate::ffi::DartPostCObjectFnType;
use meteor_dto::{AccountId, HubError};
use meteor_matrix::accounts::AccountManager;
use meteor_matrix::rooms::RoomListSnapshot;
use meteor_timeline::snapshot::TimelineSnapshot;
use std::ffi::{CString, c_char};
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

/// Runs a named command asynchronously on the account `account_id` names, or
/// on none for an empty `account_id`: a command of the app as a whole, or one
/// from a user interface with no account in front. `args` is a UTF-8 JSON
/// object and `payload` an optional byte buffer; all are copied before
/// returning, so the caller may free them immediately. The result is posted
/// to the Dart port with `request_id`.
///
/// # Safety
/// Each pointer must be valid for its length (or null when the length is 0).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_account_command(
    account_id: *const u8,
    account_id_len: usize,
    name: *const u8,
    name_len: usize,
    args: *const u8,
    args_len: usize,
    payload: *const u8,
    payload_len: usize,
    request_id: u64,
) {
    let Some(account) = (unsafe { utf8_arg(account_id, account_id_len) }) else {
        runtime::post_command_result(request_id, Err(HubError::invalid("Invalid account id")));
        return;
    };
    let name = unsafe { utf8_arg(name, name_len) };
    let args = unsafe { utf8_arg(args, args_len) };
    let payload = unsafe { bytes_arg(payload, payload_len) };
    let account = (!account.is_empty()).then(|| AccountId::new(account));
    run_command(account, name, args, payload, request_id);
}

fn run_command(
    account: Option<AccountId>,
    name: Option<String>,
    args: Option<String>,
    payload: Vec<u8>,
    request_id: u64,
) {
    let Some(name) = name else {
        runtime::post_command_result(request_id, Err(HubError::invalid("Invalid command name")));
        return;
    };
    let Some(args) = args else {
        runtime::post_command_result(
            request_id,
            Err(HubError::invalid("Invalid command arguments")),
        );
        return;
    };
    let command = issued_command(manager(), account, name, args, payload);
    runtime::spawn_command(request_id, async move {
        runtime::post_command_result(request_id, command.await);
    });
}

/// Runs a command as issued now, by the current isolate, on `account`.
fn issued_command(
    manager: &AccountManager,
    account: Option<AccountId>,
    name: String,
    args: String,
    payload: Vec<u8>,
) -> impl Future<Output = Result<runtime::CommandOutput, HubError>> + Send + use<'_> {
    let port = runtime::port_generation();
    let issued = match &account {
        Some(account) => manager.issue(Some(account)),
        None => manager.issue_without_account(),
    };
    runtime::run_in_port_generation(port, async move {
        let call = commands::Call {
            name: &name,
            args: &args,
            payload,
            manager,
            issued,
        };
        commands::dispatch(call).await
    })
}

/// The caller owns one reference of a non-null result and must call
/// `meteor_snapshot_release`. Takes no tokio lock, so Dart can call this from
/// `build()`.
fn acquire_snapshot(
    manager: &AccountManager,
    account: &AccountId,
    timeline_key: &str,
) -> *const TimelineSnapshot {
    manager
        .account(account)
        .and_then(|account| account.timelines().current(timeline_key))
        .map_or(std::ptr::null(), Arc::into_raw)
}

/// Acquires the current snapshot of a timeline of the account `account_id`
/// names, or null if none is published. The caller owns one reference and
/// must call `meteor_snapshot_release`.
///
/// `timeline_key` is a room ID, or the key of a thread timeline.
///
/// # Safety
/// Both strings must point to as many valid UTF-8 bytes as their length says.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_account_timeline_snapshot(
    account_id: *const u8,
    account_id_len: usize,
    timeline_key: *const u8,
    timeline_key_len: usize,
) -> *const TimelineSnapshot {
    let account = unsafe { utf8_arg(account_id, account_id_len) };
    let timeline_key = unsafe { utf8_arg(timeline_key, timeline_key_len) };
    let (Some(account), Some(timeline_key)) = (account, timeline_key) else {
        return std::ptr::null();
    };
    acquire_snapshot(manager(), &AccountId::new(account), &timeline_key)
}

/// # Safety
/// `snapshot` must come from `meteor_account_timeline_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_snapshot_revision(snapshot: *const TimelineSnapshot) -> u64 {
    unsafe { snapshot.as_ref() }.map_or(0, |snapshot| snapshot.revision)
}

/// # Safety
/// `snapshot` must come from `meteor_account_timeline_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_snapshot_len(snapshot: *const TimelineSnapshot) -> u32 {
    unsafe { snapshot.as_ref() }.map_or(0, |snapshot| snapshot.items.len() as u32)
}

/// Returns the index of the oldest unread message, the first one after the
/// `m.fully_read` marker, or -1 when the snapshot has no marker.
///
/// # Safety
/// `snapshot` must come from `meteor_account_timeline_snapshot` and not yet be released.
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
/// `snapshot` must come from `meteor_account_timeline_snapshot` and not yet be released.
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
/// `snapshot` must come from `meteor_account_timeline_snapshot` and not yet be released.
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
/// `snapshot` must come from `meteor_account_timeline_snapshot` and be released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_snapshot_release(snapshot: *const TimelineSnapshot) {
    if !snapshot.is_null() {
        drop(unsafe { Arc::from_raw(snapshot) });
    }
}

/// Acquires the account's room list as of now, or null without one. The
/// caller owns the result and must call `meteor_room_list_snapshot_release`.
/// Takes no tokio lock, so Dart can call this from `build()`.
///
/// # Safety
/// The string must point to as many valid UTF-8 bytes as its length says.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot(
    account_id: *const u8,
    account_id_len: usize,
) -> *const RoomListSnapshot {
    let Some(account) = (unsafe { utf8_arg(account_id, account_id_len) }) else {
        return std::ptr::null();
    };
    manager()
        .account(&AccountId::new(account))
        .and_then(|account| account.session())
        .map_or(std::ptr::null(), |session| {
            Box::into_raw(Box::new(session.rooms.snapshot()))
        })
}

/// # Safety
/// `snapshot` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_revision(
    snapshot: *const RoomListSnapshot,
) -> u64 {
    unsafe { snapshot.as_ref() }.map_or(0, |snapshot| snapshot.revision)
}

/// # Safety
/// `snapshot` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_len(snapshot: *const RoomListSnapshot) -> u32 {
    unsafe { snapshot.as_ref() }.map_or(0, |snapshot| snapshot.rows.len() as u32)
}

/// Returns the JSON-encoded `RoomSummaryData` of a row. The slice stays valid
/// until the snapshot is released.
///
/// # Safety
/// `snapshot` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_row_bytes(
    snapshot: *const RoomListSnapshot,
    index: u32,
) -> MeteorSlice {
    unsafe { snapshot.as_ref() }
        .and_then(|snapshot| snapshot.rows.get(index as usize))
        .map_or(MeteorSlice::EMPTY, |row| MeteorSlice {
            ptr: row.encoded.as_ptr(),
            len: row.encoded.len() as u32,
        })
}

/// # Safety
/// `snapshot` must come from `meteor_room_list_snapshot` and be released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_release(snapshot: *const RoomListSnapshot) {
    if !snapshot.is_null() {
        drop(unsafe { Box::from_raw(snapshot.cast_mut()) });
    }
}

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

#[cfg(test)]
#[path = "ffi_tests.rs"]
mod tests;
