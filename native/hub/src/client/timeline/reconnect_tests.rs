//! #94: an open live timeline across a reconnect whose limited sync clears the
//! event cache down to its last chunk.
//!
//! Only reaches the timeline through what commands and Dart see (the timeline
//! handed out to commands, its pagination and the published snapshot), so the
//! tests hold for any way of rebuilding it.

use crate::client::{
    messages::actions::{OutgoingText, send_room_message},
    session::lifecycle::{
        MAIN_SESSION_TESTS, current_session, replace_client_for_tests, run_in_session,
    },
    session::sync::announce_sync_recovery_for_tests,
    testing::homeserver::{
        OWN_USER_ID, Requests, Route, routed_client_with_event_cache_store, text_event,
    },
    testing::slow_event_store::SlowEventLookup,
    timeline::snapshot,
    timeline::{
        RoomTimelineState, TimelineTarget, cached_latest_event_id, clear_room_timelines,
        ensure_timeline, fetch_reply_details, load_previous_room_messages, remove_room_timeline,
    },
};
use crate::{error::ErrorCode, ffi::events::posted_events_for_tests};
use matrix_sdk::{Client, config::SyncSettings};
use matrix_sdk_base::event_cache::store::IntoEventCacheStore;
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

const ROOM: &str = "!reconnect:localhost";
const NEWEST_HISTORY: usize = 40;
const PAGE: usize = 20;
/// Bounds every wait for something the tests expect to happen.
const PATIENCE: Duration = Duration::from_secs(10);
const SLOW: Duration = Duration::from_millis(600);
/// Long enough to stand in for a request that never completes.
const HANGING: Duration = Duration::from_secs(600);

/// How long the event cache store takes to find a slow event; longer than
/// any fixed wait for the timeline to take in a page could be.
const SLOW_LOOKUP: Duration = Duration::from_millis(1_500);
/// Far longer than paginating against the local test server takes, yet
/// shorter than any fixed wait for a page to show up was.
const WAITED_FOR_NOTHING: Duration = Duration::from_millis(500);
/// Replies to a message that is never loaded.
const REPLY_INDEX: usize = NEWEST_HISTORY - 2;
const QUOTED: &str = "$quoted";
/// Is in the second page; `/context` around it takes [`SLOW`].
const FOCUSED: &str = "$history30";

fn history_event_id(index: usize) -> String {
    format!("$history{index}")
}

/// A thread root whose bundled summary names `latest_reply`, which the SDK
/// timeline loads from the event cache while it takes the root in.
fn thread_root(event_id: &str, latest_reply: &str, timestamp: u64) -> Value {
    let mut event = text_event(event_id, "Thread", timestamp);
    event["unsigned"] = json!({ "m.relations": { "m.thread": {
        "latest_event": {
            "type": "m.room.message",
            "sender": OWN_USER_ID,
            "event_id": latest_reply,
            "origin_server_ts": timestamp + 1,
            "content": {
                "msgtype": "m.text",
                "body": "In the thread",
                "m.relates_to": { "rel_type": "m.thread", "event_id": event_id },
            },
        },
        "count": 1,
        "current_user_participated": true,
    } } });
    event
}

fn history_event(index: usize) -> Value {
    let mut event = text_event(
        &history_event_id(index),
        &format!("History {index}"),
        100 + index as u64,
    );
    if index == REPLY_INDEX {
        event["content"]["m.relates_to"] = json!({ "m.in_reply_to": { "event_id": QUOTED } });
    }
    event
}

/// `/messages` backwards from `end`: one page of history, older pages after
/// `p1` and `p2`, and the start of the room after that.
fn history_page(end: usize, next_token: Option<&str>) -> Value {
    let first = end.saturating_sub(PAGE - 1);
    let chunk = (first..=end).rev().map(history_event).collect::<Vec<_>>();
    match next_token {
        Some(token) => json!({ "chunk": chunk, "start": "t", "end": token }),
        None => json!({ "chunk": chunk, "start": "t" }),
    }
}

fn hidden_page(next_token: Option<&str>) -> Value {
    let chunk = (0..PAGE)
        .map(|index| {
            json!({
                "type": "m.reaction",
                "sender": OWN_USER_ID,
                "event_id": format!("$hidden{index}"),
                "origin_server_ts": 900 + index as u64,
                "content": { "m.relates_to": {
                    "rel_type": "m.annotation",
                    "event_id": history_event_id(NEWEST_HISTORY),
                    "key": format!("{index}"),
                } },
            })
        })
        .collect::<Vec<_>>();
    match next_token {
        Some(token) => json!({ "chunk": chunk, "start": "t", "end": token }),
        None => json!({ "chunk": chunk, "start": "t" }),
    }
}

/// How the server answers `/messages`, optionally only those `from` a token.
#[derive(Clone, Copy)]
enum Messages {
    Answer,
    Delay(Option<&'static str>, Duration),
    /// Those from a token with a page of reactions only, which the timeline
    /// takes in without showing anything new.
    Hidden(&'static str),
    /// Permanently, so the SDK does not retry.
    Forbid,
}

/// A homeserver whose room starts empty with `p0` before it. Each reconnect
/// sync arrives limited with one new event and a fresh `prev_batch`, as after
/// the server lost the sync position.
struct ReconnectingServer {
    client: Arc<Client>,
    requests: Requests,
    reconnects: Arc<AtomicUsize>,
    messages: Arc<Mutex<Messages>>,
    /// Events the event cache store takes [`SLOW_LOOKUP`] to find.
    slow_lookups: Arc<Mutex<HashSet<String>>>,
    /// Events the next sync brings, without a gap.
    live_events: Arc<Mutex<Vec<Value>>>,
}

impl ReconnectingServer {
    async fn start() -> Self {
        let reconnects = Arc::new(AtomicUsize::new(0));
        let messages = Arc::new(Mutex::new(Messages::Answer));
        let slow_lookups = Arc::new(Mutex::new(HashSet::new()));
        let live_events = Arc::new(Mutex::new(Vec::new()));
        let routed_reconnects = reconnects.clone();
        let routed_messages = messages.clone();
        let store_slow_lookups = slow_lookups.clone();
        let routed_live_events = live_events.clone();
        let store = SlowEventLookup::new(move |event_id| {
            if lock(&store_slow_lookups).contains(event_id.as_str()) {
                SLOW_LOOKUP
            } else {
                Duration::ZERO
            }
        })
        .into_event_cache_store();
        let (client, requests) = routed_client_with_event_cache_store(ROOM, store, move |line| {
            let live_events = if line.contains("/sync") {
                std::mem::take(&mut *lock(&routed_live_events))
            } else {
                Vec::new()
            };
            if !live_events.is_empty() {
                return Some(Route::ok(json!({
                    "next_batch": format!("live{}", live_events.len()),
                    "rooms": { "join": { ROOM: { "timeline": { "events": live_events } } } },
                })));
            }
            let reconnect = routed_reconnects.load(Ordering::Acquire);
            if line.contains("/sync") && reconnect > 0 {
                return Some(Route::ok(json!({
                    "next_batch": format!("reconnected{reconnect}"),
                    "rooms": { "join": { ROOM: { "timeline": {
                        "events": [text_event(
                            &format!("$new{reconnect}"),
                            "New",
                            1_000 + reconnect as u64,
                        )],
                        "limited": true,
                        "prev_batch": format!("q{reconnect}"),
                    } } } },
                })));
            }
            if line.contains("/context/") {
                let mut route = Route::ok(json!({
                    "event": history_event(30),
                    "events_before": [],
                    "events_after": [],
                    "start": "c0",
                    "end": "c1",
                    "state": [],
                }));
                route.delay = SLOW;
                return Some(route);
            }
            if line.contains("/send/m.room.message/") {
                return Some(Route::ok(json!({ "event_id": "$sent" })));
            }
            if !line.contains("/messages") {
                return None;
            }
            let page = if line.contains("from=p1") {
                history_page(NEWEST_HISTORY - PAGE, Some("p2"))
            } else if line.contains("from=p2") {
                history_page(NEWEST_HISTORY - 2 * PAGE, None)
            } else {
                history_page(NEWEST_HISTORY, Some("p1"))
            };
            let mut route = Route::ok(page);
            match *lock(&routed_messages) {
                Messages::Answer => {}
                Messages::Delay(from, delay) => {
                    if from.is_none_or(|from| line.contains(&format!("from={from}"))) {
                        route.delay = delay;
                    }
                }
                Messages::Hidden(from) => {
                    if line.contains(&format!("from={from}")) {
                        route = Route::ok(hidden_page(Some("p1")));
                    }
                }
                Messages::Forbid => {
                    route = Route {
                        status: "403 Forbidden",
                        body: json!({ "errcode": "M_FORBIDDEN", "error": "no" }).to_string(),
                        delay: Duration::ZERO,
                    };
                }
            }
            Some(route)
        })
        .await;
        Self {
            client: Arc::new(client),
            requests,
            reconnects,
            messages,
            slow_lookups,
            live_events,
        }
    }

    fn answer_messages(&self, messages: Messages) {
        *lock(&self.messages) = messages;
    }

    /// Syncs `events` in, without waiting for the sync to finish.
    fn sync_live_events(&self, events: Vec<Value>) {
        *lock(&self.live_events) = events;
        let client = self.client.clone();
        tokio::spawn(async move { client.sync_once(SyncSettings::new()).await });
    }

    fn requests_from(&self, token: &str) -> usize {
        let fragment = format!("from={token}");
        self.requests
            .beyond_sync()
            .iter()
            .filter(|line| line.contains("/messages") && line.contains(&fragment))
            .count()
    }

    async fn reconnect(&self) {
        self.reconnects.fetch_add(1, Ordering::AcqRel);
        if let Err(error) = self.client.sync_once(SyncSettings::new()).await {
            panic!("the reconnect sync failed: {error:?}");
        }
    }

    /// The `/messages` request that bridges the gap of the `reconnect`-th
    /// reconnect, i.e. the first page of the rebuilt timeline.
    async fn wait_for_gap_request(&self, reconnect: usize) {
        let fragment = format!("from=q{reconnect}");
        eventually("the gap request", || async {
            self.requests
                .beyond_sync()
                .iter()
                .any(|line| line.contains("/messages") && line.contains(&fragment))
        })
        .await;
    }

    async fn open_timeline(&self) -> Arc<RoomTimelineState> {
        replace_client_for_tests(Some(self.client.clone())).await;
        current_timeline().await
    }
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

async fn close_timeline() {
    remove_room_timeline(ROOM).await;
    replace_client_for_tests(None).await;
}

async fn eventually<F: Future<Output = bool>>(what: &str, mut condition: impl FnMut() -> F) {
    let deadline = tokio::time::Instant::now() + PATIENCE;
    while !condition().await {
        assert!(tokio::time::Instant::now() < deadline, "{what} never came");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

async fn current_timeline() -> Arc<RoomTimelineState> {
    match ensure_timeline(TimelineTarget::room(ROOM)).await {
        Ok(timeline) => timeline,
        Err(error) => panic!("opening the timeline failed: {error:?}"),
    }
}

async fn timeline_other_than(stale: &Arc<RoomTimelineState>) -> Arc<RoomTimelineState> {
    eventually("the rebuilt timeline", || async {
        !Arc::ptr_eq(&current_timeline().await, stale)
    })
    .await;
    current_timeline().await
}

/// (event id, message id) of the timeline's own messages, in order.
async fn own_messages(timeline: &RoomTimelineState) -> Vec<(String, String)> {
    timeline
        .messages
        .read()
        .await
        .own()
        .iter()
        .filter_map(|message| Some((message.event_id.clone()?, message.id.clone())))
        .collect()
}

/// The published snapshot, which is what Dart shows, decoded.
fn published() -> Vec<Value> {
    snapshot::current(ROOM)
        .map(|snapshot| {
            snapshot
                .items
                .iter()
                .filter_map(|item| serde_json::from_slice(&item.encoded).ok())
                .collect()
        })
        .unwrap_or_default()
}

/// (event id, message id) of what Dart shows, in order.
fn published_messages() -> Vec<(String, String)> {
    published()
        .iter()
        .filter_map(|message| {
            Some((
                message["eventId"].as_str()?.to_owned(),
                message["id"].as_str()?.to_owned(),
            ))
        })
        .collect()
}

fn event_ids(messages: &[(String, String)]) -> Vec<String> {
    messages
        .iter()
        .map(|(event_id, _)| event_id.clone())
        .collect()
}

/// Every message of the room after `reconnects` reconnects, oldest first.
fn whole_history(reconnects: usize) -> Vec<String> {
    (0..=NEWEST_HISTORY)
        .map(history_event_id)
        .chain((1..=reconnects).map(|reconnect| format!("$new{reconnect}")))
        .collect()
}

fn shows_event(messages: &[(String, String)], event_id: &str) -> bool {
    messages.iter().any(|(shown, _)| shown == event_id)
}

/// `messages` show every event once, and `shown` as one run in its order,
/// under the same message ids.
fn assert_shows(shown: &[(String, String)], messages: &[(String, String)]) {
    let mut seen_events = HashSet::new();
    let mut seen_ids = HashSet::new();
    for (event_id, id) in messages {
        assert!(seen_events.insert(event_id), "{event_id} is shown twice");
        assert!(seen_ids.insert(id), "message id {id} is used twice");
    }
    let Some((first, _)) = shown.first() else {
        return;
    };
    let start = messages
        .iter()
        .position(|(event_id, _)| event_id == first)
        .unwrap_or_else(|| panic!("{first} is not shown"));
    assert_eq!(
        messages.get(start..start + shown.len()),
        Some(shown),
        "the shown messages changed"
    );
}

async fn load_previous_page() -> bool {
    match load_previous_room_messages(TimelineTarget::room(ROOM), PAGE as u32).await {
        Ok(reached_start) => reached_start,
        Err(error) => panic!("loading previous messages failed: {error:?}"),
    }
}

async fn load_to_start() {
    for _ in 0..6 {
        if load_previous_page().await {
            return;
        }
    }
    panic!("the start of the room was never reached");
}

/// Waits for the pagination in flight, if any, to finish.
async fn pagination_settled(timeline: &RoomTimelineState) {
    let _ = timeline
        .backwards_pagination
        .paginate(1, std::future::pending(), |_| async { Ok::<_, ()>(false) })
        .await;
}

async fn holds_all_of(timeline: &RoomTimelineState, shown: &[(String, String)]) -> bool {
    let own = own_messages(timeline).await;
    shown
        .iter()
        .all(|(event_id, _)| shows_event(&own, event_id))
}

/// What Rust told Dart about the gap below carried history so far, as
/// (filled, reached start).
fn history_gap_events() -> Vec<(bool, bool)> {
    posted_events_for_tests("timeline_history_gap")
        .iter()
        .filter(|event| event["timelineKey"] == ROOM)
        .filter_map(|event| Some((event["filled"].as_bool()?, event["reachedStart"].as_bool()?)))
        .collect()
}

/// The rebuilt timeline must still show the history shown before, under the
/// same message ids, and keep paginating instead of reporting the start of
/// the room.
#[tokio::test]
async fn a_reconnect_keeps_the_shown_history_and_pagination() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    let stale = server.open_timeline().await;
    assert!(!load_previous_page().await);
    let shown = own_messages(&stale).await;
    assert!(shows_event(
        &shown,
        &history_event_id(NEWEST_HISTORY - PAGE + 1)
    ));

    server.reconnect().await;
    let rebuilt = timeline_other_than(&stale).await;
    assert_shows(&shown, &published_messages());

    eventually("the shown history", || holds_all_of(&rebuilt, &shown)).await;
    assert_shows(&shown, &own_messages(&rebuilt).await);
    let published = published_messages();
    assert_shows(&shown, &published);
    assert_eq!(
        published.last().map(|(event_id, _)| event_id.as_str()),
        Some("$new1")
    );
    assert!(!rebuilt.backwards_pagination.reached_start());

    load_to_start().await;
    let at_start = published_messages();
    close_timeline().await;
    assert_shows(&shown, &at_start);
    assert_eq!(event_ids(&at_start), whole_history(1));
}

/// Loading the shown history back may take long or hang, yet sending must not
/// wait for it, and the local echo shows up at once below that history.
#[tokio::test]
async fn sending_while_the_history_loads_back_shows_the_echo_at_once() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    let stale = server.open_timeline().await;
    assert!(!load_previous_page().await);
    let shown = own_messages(&stale).await;

    server.answer_messages(Messages::Delay(None, HANGING));
    server.reconnect().await;
    server.wait_for_gap_request(1).await;
    let sent = tokio::time::timeout(
        Duration::from_secs(5),
        send_room_message(
            TimelineTarget::room(ROOM),
            OutgoingText::plain("Sent while catching up"),
            None,
        ),
    )
    .await;
    let echoed = async {
        eventually("the local echo", || async {
            published()
                .iter()
                .any(|message| message["body"] == "Sent while catching up")
        })
        .await;
    };
    let echoed = tokio::time::timeout(PATIENCE, echoed).await.is_ok();
    let published = published_messages();
    close_timeline().await;
    assert!(matches!(sent, Ok(Ok(()))), "sending waited: {sent:?}");
    assert!(echoed);
    assert_shows(&shown, &published);
}

/// A failed page while loading the shown history back keeps it shown, and the
/// next pagination carries on from there.
#[tokio::test]
async fn paginating_after_a_failed_reload_carries_on() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    let stale = server.open_timeline().await;
    assert!(!load_previous_page().await);
    let shown = own_messages(&stale).await;

    server.answer_messages(Messages::Forbid);
    server.reconnect().await;
    server.wait_for_gap_request(1).await;
    let rebuilt = current_timeline().await;
    pagination_settled(&rebuilt).await;
    let after_failure = published_messages();
    let held_after_failure = holds_all_of(&rebuilt, &shown).await;

    server.answer_messages(Messages::Answer);
    load_to_start().await;
    let rebuilt = current_timeline().await;
    let held = holds_all_of(&rebuilt, &shown).await;
    let published = published_messages();
    close_timeline().await;
    assert!(!held_after_failure, "the gap was never requested");
    assert_shows(&shown, &after_failure);
    assert!(held);
    assert_shows(&shown, &published);
    assert_eq!(event_ids(&published), whole_history(1));
}

/// A second reconnect while the rebuilt timeline still loads the shown
/// history clears its event cache too. The SDK timeline that saw the clear
/// may be corrupt (see `rebuild_live_timeline`), so it is rebuilt again.
#[tokio::test]
async fn a_reconnect_while_the_history_loads_back_rebuilds_again() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    let stale = server.open_timeline().await;
    assert!(!load_previous_page().await);
    let shown = own_messages(&stale).await;

    server.answer_messages(Messages::Delay(None, SLOW));
    server.reconnect().await;
    server.wait_for_gap_request(1).await;
    let rebuilt = timeline_other_than(&stale).await;
    server.reconnect().await;
    let rebuilt_again = timeline_other_than(&rebuilt).await;
    eventually("the shown history", || holds_all_of(&rebuilt_again, &shown)).await;

    let own = own_messages(&rebuilt_again).await;
    let published = published_messages();
    close_timeline().await;
    assert_eq!(
        own.last().map(|(event_id, _)| event_id.as_str()),
        Some("$new2")
    );
    assert_shows(&shown, &own);
    assert_shows(&shown, &published);
}

/// Signing out while the rebuilt timeline loads the history back must not
/// publish the old account's timeline once that page arrives.
#[tokio::test]
async fn signing_out_while_the_history_loads_back_publishes_nothing() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    server.open_timeline().await;
    assert!(!load_previous_page().await);
    let session = current_session();

    server.answer_messages(Messages::Delay(None, SLOW));
    server.reconnect().await;
    server.wait_for_gap_request(1).await;
    let ended = replace_client_for_tests(None).await;
    clear_room_timelines(&ended).await;
    tokio::time::sleep(SLOW * 2).await;

    let published = snapshot::current(ROOM).is_some();
    let reopened = run_in_session(session, ensure_timeline(TimelineTarget::room(ROOM))).await;
    close_timeline().await;
    assert!(!published, "the old account's timeline was published");
    assert!(reopened.is_err());
}

/// The start of the room stays reached when the whole history was shown
/// before the reconnect.
#[tokio::test]
async fn a_reconnect_after_reaching_the_start_keeps_it_reached() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    let stale = server.open_timeline().await;
    load_to_start().await;
    let shown = own_messages(&stale).await;

    server.reconnect().await;
    let rebuilt = timeline_other_than(&stale).await;
    eventually("the start of the room", || async {
        rebuilt.backwards_pagination.reached_start()
    })
    .await;

    let own = own_messages(&rebuilt).await;
    close_timeline().await;
    assert_shows(&shown, &own);
    assert_eq!(event_ids(&own), whole_history(1));
}

/// A page Dart asked for while a rebuild replaced the timeline is replayed on
/// the rebuilt timeline, so what Dart learns holds for the timeline it shows.
#[tokio::test]
async fn a_page_in_flight_across_a_rebuild_reports_on_the_rebuilt_timeline() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    let stale = server.open_timeline().await;
    assert!(!load_previous_page().await);
    assert!(!load_previous_page().await);

    server.answer_messages(Messages::Delay(Some("p2"), SLOW));
    let in_flight = tokio::spawn(load_previous_room_messages(
        TimelineTarget::room(ROOM),
        PAGE as u32,
    ));
    eventually("the last page request", || async {
        server
            .requests
            .beyond_sync()
            .iter()
            .any(|line| line.contains("from=p2"))
    })
    .await;
    server.reconnect().await;
    let reached_start = match in_flight.await {
        Ok(Ok(reached_start)) => reached_start,
        other => panic!("the page in flight failed: {other:?}"),
    };
    let rebuilt = current_timeline().await;
    let paginated_rebuilt = server
        .requests
        .beyond_sync()
        .iter()
        .any(|line| line.contains("/messages") && line.contains("from=q1"));
    let rebuilt_reached_start = rebuilt.backwards_pagination.reached_start();
    let published = published_messages();
    close_timeline().await;
    assert!(
        !Arc::ptr_eq(&stale, &rebuilt),
        "the timeline was not rebuilt"
    );
    assert!(
        paginated_rebuilt,
        "the page was not replayed on the rebuilt timeline"
    );
    assert!(reached_start);
    assert!(rebuilt_reached_start);
    assert_shows(&[], &published);
    assert_eq!(event_ids(&published), whole_history(1));
}

/// A page finishing after its timeline was closed reports on it; replaying
/// it would open the timeline again, and nothing would close it.
#[tokio::test]
async fn a_page_finishing_after_its_timeline_closed_does_not_reopen_it() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    server.open_timeline().await;
    assert!(!load_previous_page().await);

    server.answer_messages(Messages::Delay(Some("p1"), SLOW));
    let in_flight = tokio::spawn(load_previous_room_messages(
        TimelineTarget::room(ROOM),
        PAGE as u32,
    ));
    eventually("the page request", || async {
        server
            .requests
            .beyond_sync()
            .iter()
            .any(|line| line.contains("from=p1"))
    })
    .await;
    remove_room_timeline(ROOM).await;
    let finished = in_flight.await;
    let reopened = cached_latest_event_id(ROOM).await.is_some();
    let published = snapshot::current(ROOM).is_some();
    close_timeline().await;
    assert!(matches!(finished, Ok(Ok(_))), "{finished:?}");
    assert!(!reopened, "the closed timeline was opened again");
    assert!(!published, "the closed timeline was published again");
}

/// Dart may believe it shows the start of the room, and paginate no more,
/// while a failed reload leaves a gap below the history the rebuilt timeline
/// carries. It is told about the gap, and the gap is filled once sync
/// recovers.
#[tokio::test]
async fn a_failed_reload_after_reaching_the_start_is_reported_and_retried() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    let stale = server.open_timeline().await;
    load_to_start().await;
    let shown = own_messages(&stale).await;
    let reported_before = history_gap_events().len();

    server.answer_messages(Messages::Forbid);
    server.reconnect().await;
    let rebuilt = timeline_other_than(&stale).await;
    eventually("the gap", || async {
        history_gap_events()[reported_before..].contains(&(false, false))
    })
    .await;
    let held_with_gap = holds_all_of(&rebuilt, &shown).await;
    let published_with_gap = published_messages();

    server.answer_messages(Messages::Answer);
    announce_sync_recovery_for_tests();
    eventually("the filled gap", || async {
        history_gap_events()[reported_before..].contains(&(true, true))
    })
    .await;
    let held = holds_all_of(&rebuilt, &shown).await;
    let reached_start = rebuilt.backwards_pagination.reached_start();
    let own = own_messages(&rebuilt).await;
    let published = published_messages();
    close_timeline().await;
    assert!(!held_with_gap, "the reload did not fail");
    assert_shows(&shown, &published_with_gap);
    assert!(held);
    assert!(reached_start);
    assert_shows(&shown, &own);
    assert_shows(&shown, &published);
    assert_eq!(event_ids(&published), whole_history(1));
}

/// The SDK timeline may take long to take in a page, here behind a sync whose
/// two thread roots it needs the latest replies of, each slow to find. The
/// carried history the page replaces stays shown meanwhile, however long that
/// takes.
#[tokio::test]
async fn a_page_taken_in_late_keeps_the_carried_history_shown() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    let stale = server.open_timeline().await;
    load_to_start().await;
    let reported_before = history_gap_events().len();
    let loaded_start_before = server.requests_from("p2");

    server.answer_messages(Messages::Delay(Some("p2"), SLOW));
    server.reconnect().await;
    timeline_other_than(&stale).await;
    eventually("the last page request", || async {
        server.requests_from("p2") > loaded_start_before
    })
    .await;
    lock(&server.slow_lookups).extend(["$slow-reply-a".to_owned(), "$slow-reply-b".to_owned()]);
    server.sync_live_events(vec![
        thread_root("$slow-root-a", "$slow-reply-a", 2_000),
        thread_root("$slow-root-b", "$slow-reply-b", 2_002),
    ]);
    let oldest = history_event_id(0);
    let deadline = tokio::time::Instant::now() + PATIENCE;
    let mut missing = false;
    let published = loop {
        let filled = history_gap_events()[reported_before..].contains(&(true, true));
        let published = published_messages();
        missing |= !shows_event(&published, &oldest);
        if filled && shows_event(&published, "$slow-root-b") {
            break published;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "the gap was never filled"
        );
        tokio::time::sleep(Duration::from_millis(5)).await;
    };
    close_timeline().await;
    assert!(!missing, "the oldest message disappeared");
    let mut whole_history = whole_history(1);
    whole_history.extend(["$slow-root-a".to_owned(), "$slow-root-b".to_owned()]);
    assert_shows(&[], &published);
    assert_eq!(event_ids(&published), whole_history);
}

/// A page that shows nothing new, as it holds only reactions, still counts
/// as taken in once the timeline handled it, without waiting any longer.
#[tokio::test]
async fn a_page_of_hidden_events_is_taken_in_at_once() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    let stale = server.open_timeline().await;
    assert!(!load_previous_page().await);
    let shown = own_messages(&stale).await;

    server.answer_messages(Messages::Hidden("q1"));
    server.reconnect().await;
    server.wait_for_gap_request(1).await;
    let hidden_page_requested = tokio::time::Instant::now();
    eventually("the page after the hidden one", || async {
        server.requests_from("p1") > 0
    })
    .await;
    let next_page_after = hidden_page_requested.elapsed();
    let rebuilt = current_timeline().await;
    eventually("the shown history", || holds_all_of(&rebuilt, &shown)).await;
    let published = published_messages();
    close_timeline().await;
    assert!(
        next_page_after < WAITED_FOR_NOTHING,
        "the hidden page was waited for: {next_page_after:?}"
    );
    assert_shows(&shown, &published);
}

/// The reply details of a carried reply wait for the rebuilt timeline to
/// hold it, as the SDK can fetch them only then; asking for them sooner is no
/// failure.
#[tokio::test]
async fn a_carried_reply_awaits_the_rebuilt_timeline() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    server.open_timeline().await;
    assert!(!load_previous_page().await);
    let reply = history_event_id(REPLY_INDEX);

    server.answer_messages(Messages::Delay(None, HANGING));
    server.reconnect().await;
    server.wait_for_gap_request(1).await;
    let status = published()
        .iter()
        .find(|message| message["eventId"] == reply.as_str())
        .map(|message| message["replyDetails"]["status"].clone());
    let fetched = fetch_reply_details(TimelineTarget::room(ROOM), &reply).await;
    close_timeline().await;
    assert_eq!(status, Some(json!("awaitingTimeline")));
    assert!(matches!(fetched, Ok(false)), "{fetched:?}");
}

/// Commands waiting for a timeline still being created learn that the
/// session ended once it does.
#[tokio::test]
async fn signing_out_while_a_timeline_is_created_ends_the_commands_waiting_for_it() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    server.open_timeline().await;
    let session = current_session();
    let focused = TimelineTarget {
        room_id: ROOM,
        thread_root_event_id: None,
        focused_event_id: Some(FOCUSED),
    };

    let creating = tokio::spawn(run_in_session(session, ensure_timeline(focused)));
    eventually("the context request", || async {
        server
            .requests
            .beyond_sync()
            .iter()
            .any(|line| line.contains("/context/"))
    })
    .await;
    let waiting = tokio::spawn(run_in_session(session, ensure_timeline(focused)));
    tokio::task::yield_now().await;
    let ended = replace_client_for_tests(None).await;
    clear_room_timelines(&ended).await;

    let creating = creating.await;
    let waiting = waiting.await;
    let published = snapshot::current(&focused.key()).is_some();
    close_timeline().await;
    for outcome in [creating, waiting] {
        match outcome {
            Ok(Err(error)) => assert_eq!(error.code, ErrorCode::SessionEnded, "{error:?}"),
            Ok(Ok(_)) => panic!("the command got the old account's timeline"),
            Err(error) => panic!("the command failed: {error:?}"),
        }
    }
    assert!(!published);
}

/// Leaving a focused timeline (or a thread) while its first request is in
/// flight ends its creation: nothing of it reaches Dart, then or later.
#[tokio::test]
async fn closing_a_timeline_while_it_is_created_publishes_nothing_of_it() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    server.open_timeline().await;
    let session = current_session();
    let focused = TimelineTarget {
        room_id: ROOM,
        thread_root_event_id: None,
        focused_event_id: Some(FOCUSED),
    };

    let creating = tokio::spawn(run_in_session(session, ensure_timeline(focused)));
    eventually("the context request", || async {
        server
            .requests
            .beyond_sync()
            .iter()
            .any(|line| line.contains("/context/"))
    })
    .await;
    run_in_session(session, crate::client::timeline::close_timeline(focused)).await;

    let created = creating.await;
    let published = snapshot::current(&focused.key()).is_some();
    let changes = posted_events_for_tests("timeline_changed")
        .iter()
        .filter(|event| event["timelineKey"] == focused.key().as_str())
        .count();
    close_timeline().await;
    match created {
        Ok(Err(error)) => assert_eq!(error.code, ErrorCode::NotFound, "{error:?}"),
        Ok(Ok(_)) => panic!("the closed timeline was handed out"),
        Err(error) => panic!("the command failed: {error:?}"),
    }
    assert!(!published, "the closed timeline's snapshot was left behind");
    assert_eq!(changes, 0, "Dart was told about the closed timeline");
}

/// Dart names messages by what it shows, carried history included: a search
/// anchored in the carried history goes on from there instead of from the
/// newest message.
#[tokio::test]
async fn an_anchor_in_the_carried_history_is_found() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = ReconnectingServer::start().await;
    server.open_timeline().await;
    assert!(!load_previous_page().await);

    server.answer_messages(Messages::Delay(None, HANGING));
    server.reconnect().await;
    server.wait_for_gap_request(1).await;
    let anchor = history_event_id(NEWEST_HISTORY - 5);
    let Some((_, anchor_id)) = published_messages()
        .into_iter()
        .find(|(event_id, _)| *event_id == anchor)
    else {
        panic!("{anchor} is not shown");
    };
    let registration = crate::client::timeline::queries::MessageSearchRegistration::begin(ROOM);
    let search = tokio::time::timeout(
        PATIENCE,
        crate::client::timeline::queries::search_room_timeline(
            ROOM,
            "History",
            &crate::dto::MessageSearchFilterData::default(),
            Some(&anchor_id),
            1,
            100,
            &registration,
        ),
    )
    .await;
    close_timeline().await;
    let found = match search {
        Ok(Ok((found, _))) => found,
        Ok(Err(error)) => panic!("the search failed: {error:?}"),
        Err(_) => panic!("the search waited for history it already shows"),
    };
    assert_eq!(
        found
            .iter()
            .filter_map(|message| message.event_id.clone())
            .collect::<Vec<_>>(),
        [history_event_id(NEWEST_HISTORY - 6)]
    );
}
