//! What the C entry points read and route, past their string arguments.

use super::{
    accounts::manager, acquire_snapshot, issued_command, meteor_account_timeline_snapshot,
    meteor_snapshot_item_bytes, meteor_snapshot_item_revision, meteor_snapshot_len,
    meteor_snapshot_read_marker_index, meteor_snapshot_release, meteor_snapshot_revision,
    meteor_timeline_snapshot, test_fixture::two_accounts,
};
use meteor_dto::{AccountId, ErrorCode};
use meteor_matrix::accounts::{
    SyncPolicy,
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
async fn snapshots_are_read_per_account_with_the_foreground_as_default() {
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

    let of_b = acquire_snapshot(manager, Some(&b), "!r:x");
    let in_front = acquire_snapshot(manager, None, "!r:x");

    unsafe {
        assert_eq!(meteor_snapshot_revision(of_b), 20);
        assert_eq!(meteor_snapshot_revision(in_front), 10);
        assert_eq!(meteor_snapshot_len(of_b), 1);
        assert_eq!(meteor_snapshot_read_marker_index(of_b), 0);
        assert_eq!(meteor_snapshot_item_revision(of_b, 0), 21);
        assert_eq!(meteor_snapshot_item_revision(of_b, 1), 0);
        let bytes = meteor_snapshot_item_bytes(of_b, 0);
        let bytes = std::slice::from_raw_parts(bytes.ptr, bytes.len as usize);
        assert_eq!(bytes, b"from b");
    }
    release(of_b);
    release(in_front);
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
    let held = acquire_snapshot(manager, None, "!r:x");

    manager.shutdown().await;

    assert_eq!(unsafe { meteor_snapshot_revision(held) }, 10);
    assert!(acquire_snapshot(manager, None, "!r:x").is_null());
    release(held);
}

#[test]
fn no_snapshot_reads_as_null_and_its_accessors_as_empty() {
    let key = b"!r:x";
    let account = b"a";
    unsafe {
        let in_front = meteor_timeline_snapshot(key.as_ptr(), key.len());
        let named = meteor_account_timeline_snapshot(
            account.as_ptr(),
            account.len(),
            key.as_ptr(),
            key.len(),
        );
        assert!(in_front.is_null() && named.is_null());
        assert_eq!(meteor_snapshot_revision(in_front), 0);
        assert_eq!(meteor_snapshot_len(in_front), 0);
        assert_eq!(meteor_snapshot_read_marker_index(in_front), -1);
        assert_eq!(meteor_snapshot_item_bytes(in_front, 0).len, 0);
    }
}

#[tokio::test]
async fn an_issued_command_is_bound_to_the_account_before_it_runs() {
    let fixture = two_accounts("issued", SyncPolicy::ForegroundOnly);
    let manager = &fixture.manager;
    manager.configure(fixture.app_dir.to_path_buf()).await;
    let issued = issued_command(
        manager,
        None,
        "chat_background_dir".to_owned(),
        String::new(),
        Vec::new(),
    );

    manager.shutdown().await;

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
