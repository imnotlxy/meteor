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
#[cfg(target_os = "android")]
mod android;
mod commands;
#[cfg(target_os = "linux")]
mod desktop;
mod events;
#[cfg(feature = "headless")]
pub mod headless;
mod qr;
pub(crate) mod runtime;
#[cfg(test)]
mod test_fixture;

use accounts::manager;
use allo_isolate::ffi::DartPostCObjectFnType;
use meteor_dto::{AccountId, HubError};
use meteor_matrix::accounts::AccountManager;
use meteor_matrix::notify::{ActionOutcome, Resolving, Silence};
use meteor_matrix::rooms::RoomListRead;
use meteor_net::RetryWatch;
use meteor_timeline::snapshot::TimelineSnapshot;
use std::ffi::{CStr, CString, c_char};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio_util::sync::CancellationToken;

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
    let running =
        runtime::RunningCommand::register(request_id, commands::ends_with_its_isolate(&name));
    let command = issued_command(manager(), account, name, args, payload, running.retries());
    runtime::spawn_command(request_id, async move {
        let result = running.until_cancelled(command).await;
        runtime::post_command_result(request_id, result);
    });
}

/// Ends a command whose answer no longer matters, which then answers with
/// [`ErrorCode::Cancelled`]. A command that has finished is left alone. The
/// command is known from the moment it was issued, so this can't overtake it.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_cancel_command(request_id: u64) {
    runtime::cancel_command(request_id);
}

/// Asks a command waiting to try again for its next attempt now. What the
/// server asked for stands, and a command that has finished is left alone.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_retry_command(request_id: u64) {
    runtime::retry_command_now(request_id);
}

/// Has `observer` hear `true` when this process starts waiting for the answer
/// to a refresh token and `false` once it waits for none, on whatever thread
/// that happens, see [`meteor_net::observe_refreshes_in_air`]. iOS keeps the
/// app running meanwhile, which it would suspend in the background, losing
/// the answer. It is called in order, so it must only pass the news on.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_observe_refreshes_in_air(observer: extern "C" fn(bool)) {
    meteor_net::observe_refreshes_in_air(move |in_air| observer(in_air));
}

/// The word `meteor_call_media_guard_swap` keeps; see there.
static CALL_MEDIA_GUARD: AtomicUsize = AtomicUsize::new(0);

/// Stores `value` and returns what was stored before. The call media engine
/// keeps the address of the native string naming the peer connection that
/// holds WebRTC's audio device open here: unlike the Dart isolate, this
/// survives a hot restart, so the engine that comes after one can close the
/// connection its predecessor left open.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_call_media_guard_swap(value: usize) -> usize {
    CALL_MEDIA_GUARD.swap(value, Ordering::AcqRel)
}

/// Runs a command as issued now, by the current isolate, on `account`.
fn issued_command(
    manager: &AccountManager,
    account: Option<AccountId>,
    name: String,
    args: String,
    payload: Vec<u8>,
    retries: RetryWatch,
) -> impl Future<Output = Result<runtime::CommandOutput, HubError>> + Send + use<'_> {
    let port = runtime::port_generation();
    let issued = match &account {
        Some(account) => manager.issue(Some(account)),
        None => manager.issue_without_account(),
    };
    let issue_turn = commands::issue_turn(&name, &issued);
    runtime::run_in_port_generation(port, async move {
        let call = commands::Call {
            name: &name,
            args: &args,
            payload,
            manager,
            issued,
            retries,
            issue_turn,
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

/// Acquires the account's room list as of now, empty while the account has no
/// session, or null for an unknown account. `since` is the list revision the
/// caller read last, 0 for none: the result tells which rows changed since,
/// or that the caller is to read the whole list. The caller owns the result
/// and must call `meteor_room_list_snapshot_release`. Takes no tokio lock, so
/// Dart can call this from `build()`.
///
/// # Safety
/// The string must point to as many valid UTF-8 bytes as its length says.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot(
    account_id: *const u8,
    account_id_len: usize,
    since: u64,
) -> *const RoomListRead {
    let Some(account) = (unsafe { utf8_arg(account_id, account_id_len) }) else {
        return std::ptr::null();
    };
    acquire_room_list(manager(), &AccountId::new(account), since)
}

fn acquire_room_list(
    manager: &AccountManager,
    account: &AccountId,
    since: u64,
) -> *const RoomListRead {
    manager
        .account(account)
        .map_or(std::ptr::null(), |account| {
            let read = account
                .session()
                .map(|session| session.rooms.read_since(since))
                .unwrap_or_default();
            Box::into_raw(Box::new(read))
        })
}

/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_revision(read: *const RoomListRead) -> u64 {
    unsafe { read.as_ref() }.map_or(0, |read| read.snapshot.revision)
}

/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_len(read: *const RoomListRead) -> u32 {
    unsafe { read.as_ref() }.map_or(0, |read| read.snapshot.rows.len() as u32)
}

/// Whether the caller is to read every row rather than only the changed ones.
///
/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_is_whole(read: *const RoomListRead) -> bool {
    unsafe { read.as_ref() }.is_none_or(|read| read.since.is_none())
}

/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_changed_len(read: *const RoomListRead) -> u32 {
    unsafe { read.as_ref() }
        .and_then(|read| read.since.as_ref())
        .map_or(0, |delta| delta.changed.len() as u32)
}

/// The row index of the `nth` changed row.
///
/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_changed_index(
    read: *const RoomListRead,
    nth: u32,
) -> u32 {
    unsafe { read.as_ref() }
        .and_then(|read| read.since.as_ref())
        .and_then(|delta| delta.changed.get(nth as usize))
        .copied()
        .unwrap_or(u32::MAX)
}

/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_removed_len(read: *const RoomListRead) -> u32 {
    unsafe { read.as_ref() }
        .and_then(|read| read.since.as_ref())
        .map_or(0, |delta| delta.removed.len() as u32)
}

/// The UTF-8 ID of the `nth` room that left the list. The slice stays valid
/// until the read is released.
///
/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_removed_id(
    read: *const RoomListRead,
    nth: u32,
) -> MeteorSlice {
    unsafe { read.as_ref() }
        .and_then(|read| read.since.as_ref())
        .and_then(|delta| delta.removed.get(nth as usize))
        .map_or(MeteorSlice::EMPTY, |room_id| MeteorSlice {
            ptr: room_id.as_str().as_ptr(),
            len: room_id.as_str().len() as u32,
        })
}

/// The revision of a row, which no other row has: the app decodes only rows
/// at a revision it has not seen.
///
/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_row_revision(
    read: *const RoomListRead,
    index: u32,
) -> u64 {
    unsafe { read.as_ref() }
        .and_then(|read| read.snapshot.rows.get(index as usize))
        .map_or(0, |row| row.revision)
}

/// Returns the JSON-encoded `RoomSummaryData` of a row. The slice stays valid
/// until the read is released.
///
/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and not yet be released.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_row_bytes(
    read: *const RoomListRead,
    index: u32,
) -> MeteorSlice {
    unsafe { read.as_ref() }
        .and_then(|read| read.snapshot.rows.get(index as usize))
        .map_or(MeteorSlice::EMPTY, |row| MeteorSlice {
            ptr: row.encoded.as_ptr(),
            len: row.encoded.len() as u32,
        })
}

/// # Safety
/// `read` must come from `meteor_room_list_snapshot` and be released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_room_list_snapshot_release(read: *const RoomListRead) {
    if !read.is_null() {
        drop(unsafe { Box::from_raw(read.cast_mut()) });
    }
}

/// An optional C string argument, `None` for null or what is not UTF-8.
///
/// # Safety
/// `ptr` must be null or a NUL-terminated string valid for this call.
unsafe fn optional_c_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

/// The event a Matrix push gateway's notify body tells of, as a
/// NUL-terminated JSON `GatewayPushData` released with `meteor_string_free`.
/// Null for what is no such body or names no event. Needs no runtime.
///
/// # Safety
/// `body` must point to `len` readable bytes, or be null with `len` 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_parse_gateway_push(body: *const u8, len: usize) -> *mut c_char {
    let bytes = if body.is_null() {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(body, len) }
    };
    meteor_matrix::notify::parse_gateway_push(bytes)
        .and_then(|push| serde_json::to_string(&push).ok())
        .and_then(|json| CString::new(json).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}

/// The most bytes of message HTML that is read at all, for Dart to turn
/// longer HTML down before it copies any of it.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_message_html_max_bytes() -> usize {
    meteor_rules::html_budget::MAX_BYTES
}

/// The elements and text of a message's HTML and the images it shows, for
/// Dart to turn the message back into what its composer edits, as a
/// NUL-terminated JSON `MessageHtmlContentsData` released with
/// `meteor_string_free`. Null for HTML over the budget of
/// `meteor_rules::html_budget`. Needs no runtime.
///
/// The HTML is a draft the composer wrote, or what a timeline message came
/// with, which is sanitized. It need not be: none of it is shown as HTML,
/// and Dart keeps only what its composer could have written.
///
/// # Safety
/// `html` must point to `len` readable bytes, or be null with `len` 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_message_html_contents(html: *const u8, len: usize) -> *mut c_char {
    unsafe {
        read_message_html(html, len, |html| {
            serde_json::to_string(&meteor_rules::document::contents_of_html(html)?).ok()
        })
    }
}

/// The document of message HTML that came with no message, for the tests of
/// Dart, which lay out HTML they wrote themselves: as a NUL-terminated JSON
/// `MessageDocumentData` released with `meteor_string_free`. The app calls
/// this nowhere, as the HTML of a message comes with its document. Null for
/// HTML over the budget of `meteor_rules::html_budget`. Needs no runtime.
///
/// The HTML is laid out as it is, so it has to be sanitized already.
///
/// # Safety
/// `html` must point to `len` readable bytes, or be null with `len` 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_message_document(html: *const u8, len: usize) -> *mut c_char {
    unsafe {
        read_message_html(html, len, |html| {
            serde_json::to_string(&meteor_rules::document::document_of_shown_html(html)?).ok()
        })
    }
}

/// What `read` makes of the `len` bytes of message HTML at `html`, as a
/// NUL-terminated string released with `meteor_string_free`, or null where
/// it makes nothing of them. HTML too long to be read is turned down by its
/// length alone, and the rest is read where it lies. Dart calls this on its
/// UI thread, where a panic that left through `extern "C"` would end the
/// app, so one is null as well.
///
/// # Safety
/// `html` must point to `len` readable bytes, or be null with `len` 0.
unsafe fn read_message_html(
    html: *const u8,
    len: usize,
    read: impl FnOnce(&str) -> Option<String>,
) -> *mut c_char {
    if len > meteor_rules::html_budget::MAX_BYTES || (html.is_null() && len > 0) {
        return std::ptr::null_mut();
    }
    let bytes = if len == 0 {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(html, len) }
    };
    let Ok(html) = std::str::from_utf8(bytes) else {
        return std::ptr::null_mut();
    };
    // Nothing `read` could leave half done is looked at again: it has the
    // HTML and its own answer, and both are gone after a panic.
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| read(html)))
        .ok()
        .flatten()
        .and_then(|answer| CString::new(answer).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}

/// Resolves an `event_id_only` push into a NUL-terminated JSON
/// `PushNotificationData` document, released with `meteor_string_free`. Null
/// means a push that could not be resolved. Blocks; must not be called on a
/// thread of the hub's runtime.
///
/// With `wait_for_key` it goes on until an encrypted event can be read: see
/// `notify::Resolving`. There is no limit to that but `work`, which may be
/// null where only the end of the process ends the work.
///
/// # Safety
/// `work` must be null or come from `meteor_work_new` and not be freed yet. All
/// other arguments must be null or NUL-terminated strings valid for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_fetch_notification(
    data_dir: *const c_char,
    account_id: *const c_char,
    room_id: *const c_char,
    event_id: *const c_char,
    wait_for_key: bool,
    work: *const CancellationToken,
) -> *mut c_char {
    let arguments = unsafe {
        (
            optional_c_str(data_dir),
            optional_c_str(room_id),
            optional_c_str(event_id),
        )
    };
    let (Some(data_dir), Some(room_id), Some(event_id)) = arguments else {
        return std::ptr::null_mut();
    };
    let account_id = unsafe { optional_c_str(account_id) };
    let resolving = Resolving {
        waits_for_key: wait_for_key,
        cancel: unsafe { cancellation_of(work) },
    };
    commands::fetch_notification(data_dir, account_id, room_id, event_id, resolving)
        .and_then(|json| CString::new(json).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}

/// What `meteor_mark_told` returns when no mark could be made, as for an
/// account that signed out.
const TOLD_UNKNOWN: i32 = -1;

/// Marks the event of a room as told of by a notification of the account,
/// once for all processes and isolates: 1 for the first to mark it, which is
/// to tell of it, 0 for any after it. [`TOLD_UNKNOWN`] if no mark could be
/// made, which leaves the telling to the caller. Blocks on the file system,
/// and needs no runtime.
///
/// # Safety
/// All arguments must be null or NUL-terminated strings valid for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_mark_told(
    data_dir: *const c_char,
    account_id: *const c_char,
    room_id: *const c_char,
    event_id: *const c_char,
) -> i32 {
    let arguments = unsafe {
        (
            optional_c_str(data_dir),
            optional_c_str(room_id),
            optional_c_str(event_id),
        )
    };
    let (Some(data_dir), Some(room_id), Some(event_id)) = arguments else {
        return TOLD_UNKNOWN;
    };
    let account_id = unsafe { optional_c_str(account_id) };
    match commands::mark_told(data_dir, account_id, room_id, event_id) {
        Some(first) => i32::from(first),
        None => TOLD_UNKNOWN,
    }
}

/// Tells which languages notifications are worded in where the app's
/// settings name none: the system's, best first and separated by commas, as
/// in `zh-Hans-CN,en-US`. The app tells the language its interface shows,
/// and whatever resolves pushes beside it what the platform prefers. Needs
/// no runtime, and holds for the process from then on.
///
/// # Safety
/// `locales` must be null or a NUL-terminated string valid for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_set_notification_locales(locales: *const c_char) {
    if let Some(locales) = unsafe { optional_c_str(locales) } {
        meteor_matrix::notify::set_system_locales(locales);
    }
}

/// Something a platform can end, for it to hand to `meteor_fetch_notification`
/// and `meteor_notification_action`. Released with `meteor_work_free`.
#[unsafe(no_mangle)]
pub extern "C" fn meteor_work_new() -> *mut CancellationToken {
    Box::into_raw(Box::new(CancellationToken::new()))
}

/// The platform wants the work to end: what it runs returns with what it has,
/// on the threads it came on. Any thread may call this.
///
/// # Safety
/// `work` must come from `meteor_work_new` and not be freed yet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_work_cancel(work: *const CancellationToken) {
    if let Some(work) = unsafe { work.as_ref() } {
        work.cancel();
    }
}

/// # Safety
/// `work` must come from `meteor_work_new`, be freed once, and no longer be
/// in use by a call that was handed it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_work_free(work: *mut CancellationToken) {
    if !work.is_null() {
        drop(unsafe { Box::from_raw(work) });
    }
}

/// # Safety
/// As for `meteor_work_cancel`, or null.
unsafe fn cancellation_of(work: *const CancellationToken) -> CancellationToken {
    unsafe { work.as_ref() }.cloned().unwrap_or_default()
}

/// The outcome of a notification action that sent nothing, which the
/// notification tells the user about.
const NOTIFICATION_ACTION_REPLY_NOT_SENT: i32 = ActionOutcome::ReplyNotSent as i32;

/// Runs a button of a message notification, and says how it went: see
/// `NotificationActionOutcome` in `lib/services/notification_actions.dart`.
/// Blocks like [`meteor_fetch_notification`], and ends the same way.
///
/// # Safety
/// `work` must be null or come from `meteor_work_new` and not be freed yet. All
/// other arguments must be null or NUL-terminated strings valid for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_notification_action(
    data_dir: *const c_char,
    account_id: *const c_char,
    room_id: *const c_char,
    read_up_to: *const c_char,
    reply: *const c_char,
    work: *const CancellationToken,
) -> i32 {
    let arguments = unsafe { (optional_c_str(data_dir), optional_c_str(room_id)) };
    let (Some(data_dir), Some(room_id)) = arguments else {
        return NOTIFICATION_ACTION_REPLY_NOT_SENT;
    };
    let (account_id, read_up_to, reply) = unsafe {
        (
            optional_c_str(account_id),
            optional_c_str(read_up_to),
            optional_c_str(reply),
        )
    };
    let cancel = unsafe { cancellation_of(work) };
    commands::notification_action(data_dir, account_id, room_id, read_up_to, reply, cancel) as i32
}

/// What `meteor_watch_ring` returns when it can't tell why the call stopped
/// ringing, or the work was called off.
const RING_WATCH_UNTOLD: i32 = -1;

/// Follows the call that the event of a push rang the account into until it
/// stops ringing, and says why: see `RingEnd` in
/// `lib/services/call/ring_watch.dart`. Blocks like
/// [`meteor_fetch_notification`], and ends the same way.
///
/// # Safety
/// As for [`meteor_fetch_notification`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_watch_ring(
    data_dir: *const c_char,
    account_id: *const c_char,
    room_id: *const c_char,
    event_id: *const c_char,
    work: *const CancellationToken,
) -> i32 {
    let arguments = unsafe {
        (
            optional_c_str(data_dir),
            optional_c_str(room_id),
            optional_c_str(event_id),
        )
    };
    let (Some(data_dir), Some(room_id), Some(event_id)) = arguments else {
        return RING_WATCH_UNTOLD;
    };
    let account_id = unsafe { optional_c_str(account_id) };
    let cancel = unsafe { cancellation_of(work) };
    match commands::watch_ring(data_dir, account_id, room_id, event_id, cancel) {
        Some(Silence::Declined) => 0,
        Some(Silence::Answered) => 1,
        Some(Silence::CallerLeft) => 2,
        Some(Silence::RangOut) => 3,
        None => RING_WATCH_UNTOLD,
    }
}

/// Runs the decline button of a call's notification, and says how it went
/// like [`meteor_notification_action`]. Blocks the same way.
///
/// # Safety
/// As for [`meteor_fetch_notification`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_decline_call(
    data_dir: *const c_char,
    account_id: *const c_char,
    room_id: *const c_char,
    event_id: *const c_char,
    work: *const CancellationToken,
) -> i32 {
    let arguments = unsafe {
        (
            optional_c_str(data_dir),
            optional_c_str(room_id),
            optional_c_str(event_id),
        )
    };
    let (Some(data_dir), Some(room_id), Some(event_id)) = arguments else {
        return ActionOutcome::Done as i32;
    };
    let account_id = unsafe { optional_c_str(account_id) };
    let cancel = unsafe { cancellation_of(work) };
    commands::decline_call(data_dir, account_id, room_id, event_id, cancel) as i32
}

/// # Safety
/// `s` must come from a function here that says so and be freed exactly once.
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
