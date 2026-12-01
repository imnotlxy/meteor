//! What the C entry points read and route, past their string arguments.

use super::{
    acquire_room_list, acquire_snapshot, cancellation_of, issued_command,
    meteor_account_timeline_snapshot, meteor_call_media_guard_swap, meteor_message_document,
    meteor_message_html_contents, meteor_message_html_max_bytes, meteor_room_list_snapshot,
    meteor_room_list_snapshot_changed_index, meteor_room_list_snapshot_changed_len,
    meteor_room_list_snapshot_is_whole, meteor_room_list_snapshot_len,
    meteor_room_list_snapshot_release, meteor_room_list_snapshot_removed_id,
    meteor_room_list_snapshot_removed_len, meteor_room_list_snapshot_revision,
    meteor_room_list_snapshot_row_bytes, meteor_room_list_snapshot_row_revision,
    meteor_snapshot_item_bytes, meteor_snapshot_item_revision, meteor_snapshot_len,
    meteor_snapshot_read_marker_index, meteor_snapshot_release, meteor_snapshot_revision,
    meteor_string_free, meteor_work_cancel, meteor_work_free, meteor_work_new, read_message_html,
    test_fixture::two_accounts,
};
use futures_util::FutureExt;
use meteor_dto::{AccountId, ErrorCode, plain_chat_message};
use meteor_matrix::accounts::{Account, AccountManager, SyncPolicy};
use meteor_matrix::ops::notification_defaults_turn;
use meteor_net::RetryWatch;
use meteor_timeline::snapshot::{SnapshotItems, TimelineSnapshot};

/// Publishes one message reading `body` with the marker before it, and
/// returns the revision.
fn publish(account: &Account, key: &str, body: &str) -> u64 {
    let message = plain_chat_message(
        Some("$e".to_owned()),
        "@a:x".to_owned(),
        "a".to_owned(),
        body.to_owned(),
    );
    let mut items = SnapshotItems::from_messages(&[message]);
    items.set_read_marker(Some(0));
    let mut published = 0;
    let outcome = items.publish(
        account.timelines(),
        key,
        || false,
        |revision| published = revision,
    );
    assert!(outcome.is_ok());
    published
}

fn release(snapshot: *const TimelineSnapshot) {
    unsafe { meteor_snapshot_release(snapshot) };
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn snapshots_are_read_per_account() {
    let fixture = two_accounts("snapshots", SyncPolicy::AllOnline);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    fixture.until_both_run().await;
    let (a, b) = (AccountId::new("a"), AccountId::new("b"));
    let (Some(account_a), Some(account_b)) = (manager.account(&a), manager.account(&b)) else {
        panic!("both accounts run");
    };
    let revision_a = publish(&account_a, "!r:x", "from a");
    let revision_b = publish(&account_b, "!r:x", "from b");

    let of_a = acquire_snapshot(manager, &a, "!r:x");
    let of_b = acquire_snapshot(manager, &b, "!r:x");

    unsafe {
        assert_eq!(meteor_snapshot_revision(of_b), revision_b);
        assert_eq!(meteor_snapshot_revision(of_a), revision_a);
        assert_eq!(meteor_snapshot_len(of_b), 1);
        assert_eq!(meteor_snapshot_read_marker_index(of_b), 0);
        assert_ne!(meteor_snapshot_item_revision(of_b, 0), 0);
        assert_eq!(meteor_snapshot_item_revision(of_b, 1), 0);
        let bytes = meteor_snapshot_item_bytes(of_b, 0);
        let bytes = std::slice::from_raw_parts(bytes.ptr, bytes.len as usize);
        let shown: serde_json::Value = match serde_json::from_slice(bytes) {
            Ok(shown) => shown,
            Err(error) => panic!("the item is unreadable: {error}"),
        };
        assert_eq!(shown["body"], "from b");
    }
    release(of_a);
    release(of_b);
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn a_snapshot_held_by_dart_outlives_the_account_that_published_it() {
    let fixture = two_accounts("snapshot-outlives", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    let Some(account) = manager.foreground() else {
        panic!("an account runs");
    };
    let revision = publish(&account, "!r:x", "kept");
    let held = acquire_snapshot(manager, account.id(), "!r:x");

    manager.shutdown().await;

    assert_eq!(unsafe { meteor_snapshot_revision(held) }, revision);
    assert!(acquire_snapshot(manager, account.id(), "!r:x").is_null());
    release(held);
}

#[test]
fn no_snapshot_reads_as_null_and_its_accessors_as_empty() {
    let key = b"!r:x";
    let account = b"a";
    unsafe {
        let snapshot = meteor_account_timeline_snapshot(
            account.as_ptr(),
            account.len(),
            key.as_ptr(),
            key.len(),
        );
        assert!(snapshot.is_null());
        assert_eq!(meteor_snapshot_revision(snapshot), 0);
        assert_eq!(meteor_snapshot_len(snapshot), 0);
        assert_eq!(meteor_snapshot_read_marker_index(snapshot), -1);
        assert_eq!(meteor_snapshot_item_bytes(snapshot, 0).len, 0);
    }
}

#[test]
fn no_room_list_reads_as_null_and_its_accessors_as_empty() {
    let account = b"nobody";
    unsafe {
        let snapshot = meteor_room_list_snapshot(account.as_ptr(), account.len(), 0);
        assert!(snapshot.is_null());
        assert_eq!(meteor_room_list_snapshot_revision(snapshot), 0);
        assert_eq!(meteor_room_list_snapshot_len(snapshot), 0);
        assert_eq!(meteor_room_list_snapshot_row_bytes(snapshot, 0).len, 0);
        assert_eq!(meteor_room_list_snapshot_row_revision(snapshot, 0), 0);
        assert!(meteor_room_list_snapshot_is_whole(snapshot));
        assert_eq!(meteor_room_list_snapshot_changed_len(snapshot), 0);
        assert_eq!(
            meteor_room_list_snapshot_changed_index(snapshot, 0),
            u32::MAX
        );
        assert_eq!(meteor_room_list_snapshot_removed_len(snapshot), 0);
        assert_eq!(meteor_room_list_snapshot_removed_id(snapshot, 0).len, 0);
        meteor_room_list_snapshot_release(snapshot);
    }
}

/// So that the app tells an account that has not started yet from one it
/// does not know, as the `room_list` command did.
#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn an_account_without_a_session_reads_as_an_empty_room_list() {
    let fixture = two_accounts("room-list-no-session", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    let Some(account) = manager.foreground() else {
        panic!("an account runs");
    };
    assert!(account.session().is_none());

    let snapshot = acquire_room_list(manager, account.id(), 0);
    assert!(!snapshot.is_null());
    unsafe {
        assert_eq!(meteor_room_list_snapshot_len(snapshot), 0);
        meteor_room_list_snapshot_release(snapshot);
    }
    assert!(acquire_room_list(manager, &AccountId::new("nobody"), 0).is_null());
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn an_issued_command_is_bound_to_the_account_before_it_runs() {
    let fixture = two_accounts("issued", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    let issued = issued_command(
        manager,
        Some(AccountId::new("a")),
        "chat_background_dir".to_owned(),
        String::new(),
        Vec::new(),
        RetryWatch::default(),
    );

    manager.shutdown().await;

    let code = issued.await.err().map(|error| error.code);
    assert_eq!(code, Some(ErrorCode::SessionEnded));
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn a_command_for_an_account_that_just_ended_outlived_its_session() {
    let fixture = two_accounts("just-ended", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    manager.shutdown().await;

    let issued = issued_command(
        manager,
        Some(AccountId::new("a")),
        "chat_background_dir".to_owned(),
        String::new(),
        Vec::new(),
        RetryWatch::default(),
    );

    let code = issued.await.err().map(|error| error.code);
    assert_eq!(code, Some(ErrorCode::SessionEnded));
}

const RELEASES: [&str; 7] = [
    "timeline_close",
    "thread_timeline_close",
    "focused_timeline_close",
    "message_media_file_release",
    "message_search_cancel",
    "close_space_room_list",
    "cancel_identity_reset",
];

const PORTED_RELEASE: &str = "cancel_identity_reset";

fn issue(
    manager: &AccountManager,
    account: Option<&str>,
    name: &str,
) -> impl Future<Output = Option<ErrorCode>> {
    let issued = issued_command(
        manager,
        account.map(AccountId::new),
        name.to_owned(),
        String::new(),
        Vec::new(),
        RetryWatch::default(),
    );
    async move { issued.await.err().map(|error| error.code) }
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn letting_go_of_what_an_ended_account_held_is_already_done() {
    let fixture = two_accounts("releases-ended", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    let issued_before_the_end: Vec<_> = RELEASES
        .iter()
        .map(|name| issue(manager, Some("a"), name))
        .collect();

    manager.shutdown().await;

    for issued in issued_before_the_end {
        assert_eq!(issued.await, None);
    }
    for name in RELEASES {
        assert_eq!(issue(manager, Some("a"), name).await, None, "{name}");
        assert_eq!(issue(manager, None, name).await, None, "{name}");
    }
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn letting_go_on_a_running_account_is_left_to_its_domain() {
    let fixture = two_accounts("releases-running", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;

    for name in RELEASES.iter().filter(|name| **name != PORTED_RELEASE) {
        let answered_by_its_domain = issue(manager, Some("a"), name).await.is_some();
        assert!(answered_by_its_domain, "{name}");
    }
    assert_eq!(issue(manager, Some("a"), PORTED_RELEASE).await, None);
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn letting_go_on_an_account_nobody_knows_is_not_excused() {
    let fixture = two_accounts("releases-unknown", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;

    assert!(
        issue(manager, Some("gone"), "timeline_close")
            .await
            .is_some()
    );
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn only_commands_that_let_go_are_excused_once_the_account_ended() {
    let fixture = two_accounts("releases-others", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    manager.shutdown().await;

    assert_eq!(
        issue(manager, Some("a"), "chat_background_dir").await,
        Some(ErrorCode::SessionEnded)
    );
}

#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn a_command_that_names_no_account_never_reaches_the_one_in_front() {
    let fixture = two_accounts("no-account", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    assert!(manager.foreground().is_some());

    let issued = issued_command(
        manager,
        None,
        "chat_background_dir".to_owned(),
        String::new(),
        Vec::new(),
        RetryWatch::default(),
    );

    let code = issued.await.err().map(|error| error.code);
    assert_eq!(code, Some(ErrorCode::SessionEnded));
}

/// Commands run in the order their futures are first polled, which need not
/// be the order the user made the changes in.
#[tokio::test(crate = "meteor_net::testing::scoped")]
async fn a_write_of_the_notification_defaults_takes_its_turn_when_issued() {
    let fixture = two_accounts("push-rule-turn", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    let Some(account) = manager.account(&AccountId::new("a")) else {
        panic!("the account in front runs");
    };
    let issue = |name: &str, args: &str| {
        issued_command(
            manager,
            Some(AccountId::new("a")),
            name.to_owned(),
            args.to_owned(),
            Vec::new(),
            RetryWatch::default(),
        )
    };

    let read = issue("notification_defaults", "");
    let unhindered = notification_defaults_turn(&account);
    assert!(unhindered.wait().now_or_never().is_some());
    drop(unhindered);
    drop(read);

    let write = issue(
        "set_notification_switch",
        r#"{"switch":"calls","enabled":false}"#,
    );
    let later = notification_defaults_turn(&account);
    assert!(later.wait().now_or_never().is_none());
    drop(write);
    assert!(later.wait().now_or_never().is_some());
}

#[test]
fn the_platform_ending_work_reaches_what_was_handed_it() {
    let work = meteor_work_new();
    let handed = unsafe { cancellation_of(work) };
    assert!(!handed.is_cancelled());

    unsafe { meteor_work_cancel(work) };

    assert!(handed.is_cancelled());
    unsafe { meteor_work_free(work) };
    assert!(handed.is_cancelled());
}

#[test]
fn without_work_only_the_end_of_the_process_ends_a_call() {
    let handed = unsafe { cancellation_of(std::ptr::null()) };

    unsafe { meteor_work_cancel(std::ptr::null()) };
    unsafe { meteor_work_free(std::ptr::null_mut()) };

    assert!(!handed.is_cancelled());
}

#[test]
fn the_call_media_guard_word_hands_back_what_was_stored_before() {
    assert_eq!(meteor_call_media_guard_swap(0x1000), 0);
    assert_eq!(meteor_call_media_guard_swap(0x2000), 0x1000);
    assert_eq!(meteor_call_media_guard_swap(0), 0x2000);
}

/// The JSON `answer` points at, read and released, or `None` for null.
fn json_answer(answer: *mut std::ffi::c_char) -> Option<serde_json::Value> {
    if answer.is_null() {
        return None;
    }
    let json = unsafe { std::ffi::CStr::from_ptr(answer) }
        .to_str()
        .map(serde_json::from_str::<serde_json::Value>);
    let read = match json {
        Ok(Ok(read)) => read,
        other => panic!("the answer is unreadable: {other:?}"),
    };
    unsafe { meteor_string_free(answer) };
    Some(read)
}

fn message_document(html: &str) -> Option<serde_json::Value> {
    json_answer(unsafe { meteor_message_document(html.as_ptr(), html.len()) })
}

fn message_html_contents(html: &str) -> Option<serde_json::Value> {
    json_answer(unsafe { meteor_message_html_contents(html.as_ptr(), html.len()) })
}

#[test]
fn html_dart_put_together_reads_as_its_document() {
    assert_eq!(
        message_document("* Alice <b>waves</b> 😀"),
        Some(serde_json::json!({
            "blocks": [{"text": {"text": "* Alice waves 😀", "runs": [[8, 13, 0]]}}],
            "styles": [{"bold": true}],
        }))
    );
    assert_eq!(
        message_document(""),
        Some(serde_json::json!({"blocks": [{"text": {"text": ""}}]}))
    );
}

#[test]
fn html_over_the_budget_reads_as_no_document() {
    assert_eq!(message_document(&"<b>".repeat(101)), None);
    assert!(unsafe { meteor_message_document(std::ptr::null(), 3) }.is_null());
}

#[test]
fn html_reads_as_its_nodes_and_the_images_it_shows() {
    assert_eq!(
        message_html_contents("<b>a</b><img src=\"mxc://example.org/a\" alt=\":a:\">"),
        Some(serde_json::json!({
            "nodes": [
                {"name": "b", "children": ["a"]},
                {"name": "img", "attributes": {"src": "mxc://example.org/a", "alt": ":a:"}},
            ],
            "images": [{"url": "mxc://example.org/a", "alt": ":a:", "isEmoticon": true}],
        }))
    );
    assert_eq!(
        message_html_contents(""),
        Some(serde_json::json!({"nodes": []}))
    );
    assert_eq!(message_html_contents(&"<b>".repeat(101)), None);
}

#[test]
fn html_too_long_to_be_read_is_turned_down_before_any_of_it_is_looked_at() {
    let longest = meteor_message_html_max_bytes();
    assert_eq!(longest, meteor_rules::html_budget::MAX_BYTES);
    let as_long_as_allowed = "a".repeat(longest);
    // Nothing is there to read: only the length can turn these down.
    let nowhere = std::ptr::NonNull::<u8>::dangling().as_ptr();

    assert!(message_document(&as_long_as_allowed).is_some());
    assert!(message_html_contents(&as_long_as_allowed).is_some());
    assert!(unsafe { meteor_message_document(nowhere, longest + 1) }.is_null());
    assert!(unsafe { meteor_message_html_contents(nowhere, longest + 1) }.is_null());
    assert!(unsafe { meteor_message_html_contents(nowhere, usize::MAX) }.is_null());
}

#[test]
fn html_that_is_no_text_reads_as_nothing() {
    let not_utf8 = [b'a', 0xff, b'b'];

    assert!(unsafe { meteor_message_document(not_utf8.as_ptr(), not_utf8.len()) }.is_null());
    assert!(unsafe { meteor_message_html_contents(not_utf8.as_ptr(), not_utf8.len()) }.is_null());
    assert!(unsafe { meteor_message_html_contents(std::ptr::null(), 3) }.is_null());
}

#[test]
fn a_panic_while_html_is_read_does_not_leave_through_the_c_abi() {
    let html = "<b>a</b>";
    let read = |html: &str| Some(html.to_uppercase());

    let answered = unsafe { read_message_html(html.as_ptr(), html.len(), read) };
    let panicked = unsafe {
        read_message_html(html.as_ptr(), html.len(), |html| {
            panic!("reading {html} failed");
        })
    };

    assert!(panicked.is_null());
    assert!(!answered.is_null());
    assert_eq!(
        unsafe { std::ffi::CStr::from_ptr(answered) }.to_str(),
        Ok("<B>A</B>")
    );
    unsafe { meteor_string_free(answered) };
    // What reads HTML after a panic reads it as before.
    assert!(message_document(html).is_some());
}
