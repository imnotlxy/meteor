//! Recent emoji stay with the session that used them,
//! and follow both of Element's account data types.

use crate::client::{
    account::data::ACCOUNT_DATA_EDIT,
    account::emoji_preferences::{
        record_recent_emoji, spawn_emoji_preferences_listener, write_recent_emoji,
    },
    session::lifecycle::{
        MAIN_SESSION_TESTS, current_session, replace_client_for_tests, replace_session_for_tests,
        run_in_session,
    },
    session::sync::{start_running_sync, stop_running_sync},
    session::tasks::SessionTasks,
    testing::homeserver::{Requests, Route, routed_client, routed_client_with_account_data},
};
use crate::{error::ErrorCode, ffi::events::posted_events_for_tests};
use matrix_sdk::{Client, config::SyncSettings};
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};
use tokio::sync::mpsc;

const ROOM: &str = "!emoji:localhost";
const SPEC_TYPE: &str = "account_data/m.recent_emoji";
const LEGACY_TYPE: &str = "account_data/io.element.recent_emoji";
/// Long enough to stand in for a request that never finishes.
const HANGING: Duration = Duration::from_secs(3_600);

fn not_found() -> Route {
    Route {
        status: "404 Not Found",
        body: json!({"errcode": "M_NOT_FOUND", "error": "none"}).to_string(),
        delay: Duration::ZERO,
    }
}

fn puts(requests: &Requests) -> Vec<String> {
    requests
        .beyond_sync()
        .into_iter()
        .filter(|line| line.starts_with("PUT"))
        .collect()
}

/// Installs `client` as the main client with its session's tasks running.
async fn install(client: Client) -> Arc<Client> {
    let client = Arc::new(client);
    stop_running_sync(&crate::client::session::registry::current()).await;
    replace_client_for_tests(Some(client.clone())).await;
    start_running_sync(&crate::client::session::registry::current()).await;
    client
}

async fn uninstall() {
    stop_running_sync(&crate::client::session::registry::current()).await;
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn a_use_from_an_ended_session_saves_nothing() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (client, requests) = routed_client(ROOM, |line| {
        line.starts_with("PUT").then(|| Route::ok(json!({})))
    })
    .await;
    install(client).await;
    let ended = current_session();
    replace_session_for_tests();

    let recorded = run_in_session(ended, async { record_recent_emoji(vec!["😀".into()]) }).await;

    assert!(matches!(recorded, Err(error) if error.code == ErrorCode::SessionEnded));
    assert!(puts(&requests).is_empty());
    uninstall().await;
}

/// The writer got its client before the session ended and is still
/// waiting on the server: ending the session stops it there, so it neither
/// writes to the ended account nor keeps the edit lock from the next one.
#[tokio::test]
async fn the_writer_stops_when_its_session_ends() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (fetching, mut fetched) = mpsc::unbounded_channel();
    let (client, requests) = routed_client(ROOM, move |line| {
        if line.starts_with("GET") && line.contains(SPEC_TYPE) {
            let _ = fetching.send(());
            let mut route = Route::ok(json!({}));
            route.delay = HANGING;
            Some(route)
        } else {
            line.starts_with("PUT").then(|| Route::ok(json!({})))
        }
    })
    .await;
    install(client).await;
    let session = current_session();

    let recorded = run_in_session(session, async { record_recent_emoji(vec!["😀".into()]) }).await;
    assert!(recorded.is_ok());
    assert!(fetched.recv().await.is_some());
    stop_running_sync(&crate::client::session::registry::current()).await;

    assert!(ACCOUNT_DATA_EDIT.current().try_lock().is_ok());
    assert!(puts(&requests).is_empty());
    uninstall().await;
}

#[tokio::test]
async fn a_use_is_written_to_both_types_merged_like_element_web() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (client, requests) = routed_client(ROOM, |line| {
        if line.starts_with("PUT") {
            Some(Route::ok(json!({})))
        } else if line.contains(SPEC_TYPE) {
            Some(Route::ok(json!({
                "recent_emoji": [{"emoji": "🎉", "total": 2, "x": 1}],
                "other": true,
            })))
        } else if line.contains(LEGACY_TYPE) {
            Some(Route::ok(json!({"recent_emoji": [["😀", 3], ["🎉", 5]]})))
        } else {
            None
        }
    })
    .await;
    install(client).await;
    let session = current_session();

    let written = run_in_session(session, write_recent_emoji(session, &["😀".into()])).await;

    assert!(written.is_ok());
    assert_eq!(
        requests.json_bodies(SPEC_TYPE),
        [json!({
            "recent_emoji": [{"emoji": "😀", "total": 4}, {"emoji": "🎉", "total": 5, "x": 1}],
            "other": true,
        })]
    );
    assert_eq!(
        requests.json_bodies(LEGACY_TYPE),
        [json!({"recent_emoji": [["😀", 4], ["🎉", 5]]})]
    );
    assert_eq!(
        posted_events_for_tests("recent_emoji").last(),
        Some(&json!(["🎉", "😀"]))
    );
    uninstall().await;
}

/// Element Web has stopped writing the legacy type; an account that never
/// had it does not get it.
#[tokio::test]
async fn the_legacy_type_is_only_kept_up_to_date_where_it_exists() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (client, requests) = routed_client(ROOM, |line| {
        if line.starts_with("PUT") {
            Some(Route::ok(json!({})))
        } else {
            (line.contains(SPEC_TYPE) || line.contains(LEGACY_TYPE)).then(not_found)
        }
    })
    .await;
    install(client).await;
    let session = current_session();

    let written = run_in_session(session, write_recent_emoji(session, &["😀".into()])).await;

    assert!(written.is_ok());
    assert_eq!(
        requests.json_bodies(SPEC_TYPE),
        [json!({"recent_emoji": [{"emoji": "😀", "total": 1}]})]
    );
    assert!(requests.json_bodies(LEGACY_TYPE).is_empty());
    uninstall().await;
}

/// One sync batch with both types: each event is passed on, none is lost
/// behind another, and nothing is once the session's tasks have ended.
#[tokio::test]
async fn every_recent_emoji_change_of_a_sync_batch_is_passed_on() {
    let (client, _requests) = routed_client_with_account_data(
        vec![
            json!({"type": "m.recent_emoji", "content": {"recent_emoji": [{"emoji": "🎉", "total": 1}]}}),
            json!({"type": "io.element.recent_emoji", "content": {"recent_emoji": [["😀", 3]]}}),
            json!({"type": "m.unrelated", "content": {}}),
        ],
        |_| None,
    )
    .await;
    let tasks = SessionTasks::new();
    let client = Arc::new(client);
    spawn_emoji_preferences_listener(client.clone(), &tasks);

    assert!(client.sync_once(SyncSettings::new()).await.is_ok());
    let recent: Vec<Value> = posted_events_for_tests("recent_emoji");
    assert_eq!(recent.len(), 2);
    assert_eq!(recent.last(), Some(&json!(["😀", "🎉"])));

    tasks.end().await;
    assert!(client.sync_once(SyncSettings::new()).await.is_ok());
    assert_eq!(posted_events_for_tests("recent_emoji").len(), 2);
}
