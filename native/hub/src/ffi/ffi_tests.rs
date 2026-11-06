//! What the C entry points read and route, past their string arguments.

use super::{
    accounts::manager, acquire_snapshot, issued_command, meteor_account_timeline_snapshot,
    meteor_snapshot_item_bytes, meteor_snapshot_item_revision, meteor_snapshot_len,
    meteor_snapshot_read_marker_index, meteor_snapshot_release, meteor_snapshot_revision,
    test_fixture::two_accounts,
};
use meteor_dto::{AccountId, ErrorCode};
use meteor_matrix::accounts::{
    AccountManager, SyncPolicy,
    snapshots::{SnapshotItem, TimelineSnapshot},
};
use serde_json::json;
use std::sync::Arc;

fn snapshot(revision: u64, payload: &[u8]) -> Arc<TimelineSnapshot> {
    Arc::new(TimelineSnapshot {
        revision,
        items: vec![Arc::new(SnapshotItem {
            revision: revision + 1,
            message_id: "$e".to_owned(),
            encoded: payload.to_vec(),
        })],
        read_marker_index: Some(0),
    })
}

fn release(snapshot: *const TimelineSnapshot) {
    unsafe { meteor_snapshot_release(snapshot) };
}

#[tokio::test]
async fn snapshots_are_read_per_account() {
    let fixture = two_accounts("snapshots", SyncPolicy::AllOnline);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    let (a, b) = (AccountId::new("a"), AccountId::new("b"));
    let (Some(account_a), Some(account_b)) = (manager.account(&a), manager.account(&b)) else {
        panic!("both accounts run");
    };
    account_a
        .timelines()
        .publish("!r:x".to_owned(), snapshot(10, b"from a"));
    account_b
        .timelines()
        .publish("!r:x".to_owned(), snapshot(20, b"from b"));

    let of_a = acquire_snapshot(manager, &a, "!r:x");
    let of_b = acquire_snapshot(manager, &b, "!r:x");

    unsafe {
        assert_eq!(meteor_snapshot_revision(of_b), 20);
        assert_eq!(meteor_snapshot_revision(of_a), 10);
        assert_eq!(meteor_snapshot_len(of_b), 1);
        assert_eq!(meteor_snapshot_read_marker_index(of_b), 0);
        assert_eq!(meteor_snapshot_item_revision(of_b, 0), 21);
        assert_eq!(meteor_snapshot_item_revision(of_b, 1), 0);
        let bytes = meteor_snapshot_item_bytes(of_b, 0);
        let bytes = std::slice::from_raw_parts(bytes.ptr, bytes.len as usize);
        assert_eq!(bytes, b"from b");
    }
    release(of_a);
    release(of_b);
}

#[tokio::test]
async fn a_snapshot_held_by_dart_outlives_the_account_that_published_it() {
    let fixture = two_accounts("snapshot-outlives", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    let Some(account) = manager.foreground() else {
        panic!("an account runs");
    };
    account
        .timelines()
        .publish("!r:x".to_owned(), snapshot(10, b"kept"));
    let held = acquire_snapshot(manager, account.id(), "!r:x");

    manager.shutdown().await;

    assert_eq!(unsafe { meteor_snapshot_revision(held) }, 10);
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

#[tokio::test]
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
    );

    manager.shutdown().await;

    let code = issued.await.err().map(|error| error.code);
    assert_eq!(code, Some(ErrorCode::SessionEnded));
}

#[tokio::test]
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
    );
    async move { issued.await.err().map(|error| error.code) }
}

#[tokio::test]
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

#[tokio::test]
async fn letting_go_on_a_running_account_is_left_to_its_domain() {
    let fixture = two_accounts("releases-running", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;

    for name in RELEASES {
        assert_eq!(
            issue(manager, Some("a"), name).await,
            Some(ErrorCode::NotPorted),
            "{name}"
        );
    }
}

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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
    );

    let code = issued.await.err().map(|error| error.code);
    assert_eq!(code, Some(ErrorCode::SessionEnded));
}

#[tokio::test]
async fn the_app_starts_with_the_login_page_until_accounts_can_run() {
    let fixture = two_accounts("unported", SyncPolicy::ForegroundOnly);
    let args = json!({"dataDir": fixture.app_dir.to_str()}).to_string();

    let configured = issued_command(
        manager(),
        None,
        "configure_storage".to_owned(),
        args,
        Vec::new(),
    )
    .await;

    assert!(configured.is_ok());
    assert!(manager().foreground().is_none());
    assert_eq!(
        crate::ffi::runtime::posted_events_for_tests("session_restored"),
        [(None, json!(false))]
    );
}
