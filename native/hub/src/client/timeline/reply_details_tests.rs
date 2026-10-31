//! A reply quotes its replied-to message from a single `/event` request, no
//! matter how far back in the room that message is.

use crate::client::{
    session::{MAIN_SESSION_TESTS, replace_client_for_tests},
    test_homeserver::{Requests, Route, routed_client, text_event},
    timeline::{TimelineTarget, fetch_reply_details, remove_room_timeline, try_ensure_timeline},
    timeline_snapshot,
};
use matrix_sdk::config::SyncSettings;
use serde_json::{Value, json};
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

const ROOM: &str = "!replies:localhost";
const REPLY: &str = "$reply";
/// Replies to a message older than any page of history is loaded.
const ANCIENT: &str = "$ancient";
const ORPHAN: &str = "$orphan";
/// Replies to a message the server won't hand out.
const GONE: &str = "$gone";
const PATIENCE: Duration = Duration::from_secs(10);

fn reply_event(event_id: &str, replied_to: &str, timestamp: u64) -> Value {
    json!({
        "type": "m.room.message",
        "sender": "@friend:localhost",
        "event_id": event_id,
        "origin_server_ts": timestamp,
        "content": {
            "msgtype": "m.text",
            "body": "Reply",
            "m.relates_to": { "m.in_reply_to": { "event_id": replied_to } },
        },
    })
}

/// Serves the replied-to messages; synced replies arrive once `synced` is set.
async fn reply_server(synced: Arc<AtomicBool>) -> (matrix_sdk::Client, Requests) {
    routed_client(ROOM, move |line| {
        if line.contains("/sync") && synced.load(Ordering::Acquire) {
            return Some(Route::ok(json!({
                "next_batch": "replies",
                "rooms": { "join": { ROOM: { "timeline": {
                    "events": [
                        reply_event(REPLY, ANCIENT, 1_000),
                        reply_event(ORPHAN, GONE, 1_001),
                    ],
                    "limited": true,
                    "prev_batch": "far-from-the-start",
                } } } },
            })));
        }
        if line.contains("/context/") {
            return Some(Route::ok(json!({
                "event": reply_event(REPLY, ANCIENT, 1_000),
                "events_before": [],
                "events_after": [],
                "state": [],
            })));
        }
        if line.contains("/event/") && line.contains("ancient") {
            return Some(Route::ok(text_event(ANCIENT, "Long ago", 1)));
        }
        None
    })
    .await
}

fn reply_details(key: &str, event_id: &str) -> Option<Value> {
    timeline_snapshot::current(key)?
        .items
        .iter()
        .filter_map(|item| serde_json::from_slice::<Value>(&item.encoded).ok())
        .find(|message| message["eventId"] == event_id)
        .map(|message| message["replyDetails"].clone())
}

async fn eventually_status(key: &str, event_id: &str, status: &str) -> Option<Value> {
    let deadline = tokio::time::Instant::now() + PATIENCE;
    loop {
        let details = reply_details(key, event_id);
        if details
            .as_ref()
            .is_some_and(|details| details["status"] == status)
            || tokio::time::Instant::now() >= deadline
        {
            return details;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

fn history_requests(requests: &Requests) -> usize {
    requests
        .beyond_sync()
        .iter()
        .filter(|line| line.contains("/messages"))
        .count()
}

fn event_requests(requests: &Requests, fragment: &str) -> usize {
    requests
        .beyond_sync()
        .iter()
        .filter(|line| line.contains("/event/") && line.contains(fragment))
        .count()
}

#[tokio::test]
async fn a_reply_to_an_ancient_message_quotes_it_without_paging_back() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let synced = Arc::new(AtomicBool::new(false));
    let (client, requests) = reply_server(synced.clone()).await;
    synced.store(true, Ordering::Release);
    if let Err(error) = client.sync_once(SyncSettings::new()).await {
        panic!("syncing the replies failed: {error:?}");
    }
    replace_client_for_tests(Some(Arc::new(client))).await;
    let target = TimelineTarget::room(ROOM);
    let key = target.key();
    if let Err(error) = try_ensure_timeline(target).await {
        panic!("opening the timeline failed: {error:?}");
    }
    let before = eventually_status(&key, REPLY, "unavailable").await;

    let fetched = fetch_reply_details(target, REPLY).await;
    let quoted = eventually_status(&key, REPLY, "ready").await;

    remove_room_timeline(ROOM).await;
    replace_client_for_tests(None).await;
    assert_eq!(
        before.map(|details| details["status"].clone()),
        Some(json!("unavailable"))
    );
    assert!(fetched.is_ok(), "fetching the replied-to message failed");
    let Some(quoted) = quoted else {
        panic!("the reply is not shown");
    };
    assert_eq!(quoted["status"], "ready", "{quoted}");
    assert_eq!(quoted["preview"]["eventId"], ANCIENT);
    assert_eq!(quoted["preview"]["senderId"], "@me:localhost");
    assert_eq!(event_requests(&requests, "ancient"), 1);
    assert_eq!(history_requests(&requests), 0, "paged back for the quote");
}

#[tokio::test]
async fn a_reply_to_a_message_that_cannot_be_fetched_says_so() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let synced = Arc::new(AtomicBool::new(false));
    let (client, requests) = reply_server(synced.clone()).await;
    synced.store(true, Ordering::Release);
    if let Err(error) = client.sync_once(SyncSettings::new()).await {
        panic!("syncing the replies failed: {error:?}");
    }
    replace_client_for_tests(Some(Arc::new(client))).await;
    let target = TimelineTarget::room(ROOM);
    let key = target.key();
    if let Err(error) = try_ensure_timeline(target).await {
        panic!("opening the timeline failed: {error:?}");
    }

    let _ = fetch_reply_details(target, ORPHAN).await;
    let failed = eventually_status(&key, ORPHAN, "error").await;

    remove_room_timeline(ROOM).await;
    replace_client_for_tests(None).await;
    assert_eq!(
        failed.map(|details| details["status"].clone()),
        Some(json!("error"))
    );
    assert_eq!(event_requests(&requests, "gone"), 1);
    assert_eq!(history_requests(&requests), 0, "paged back for the quote");
}

#[tokio::test]
async fn a_focused_reply_quotes_its_replied_to_message() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (client, requests) = reply_server(Arc::new(AtomicBool::new(false))).await;
    replace_client_for_tests(Some(Arc::new(client))).await;
    let target = TimelineTarget {
        room_id: ROOM,
        thread_root_event_id: None,
        focused_event_id: Some(REPLY),
    };
    let key = target.key();
    if let Err(error) = try_ensure_timeline(target).await {
        panic!("opening the timeline failed: {error:?}");
    }

    let fetched = fetch_reply_details(target, REPLY).await;
    let quoted = eventually_status(&key, REPLY, "ready").await;

    remove_room_timeline(ROOM).await;
    replace_client_for_tests(None).await;
    assert!(fetched.is_ok(), "fetching the replied-to message failed");
    assert_eq!(
        quoted.map(|details| details["preview"]["eventId"].clone()),
        Some(json!(ANCIENT))
    );
    assert_eq!(event_requests(&requests, "ancient"), 1);
}
