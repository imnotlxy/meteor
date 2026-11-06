//! The backfill against a homeserver that serves a room's history in pages.

use super::{
    AccountSearchIndex, account_index,
    backfill::{foreground_work, run_backfill, subscribe_to_foreground_work},
    close_account_index, follow_event_cache,
    index::IndexProgress,
    spawn_search_indexer,
    tests::{account_search_index, hits, the_room},
};
use crate::client::{
    session::{
        layout::AccountDir,
        registry::{self, Session},
        sync::set_sync_state_for_tests,
        tasks::SessionTasks,
    },
    testing::{
        homeserver::{HeldAnswers, ROOM_ID, Requests, Route, encrypted_room_client, text_event},
        scratch_dir,
    },
};
use crate::dto::{SearchIndexCoverageData, SyncState};
use crate::ffi::events::posted_events_for_tests;
use matrix_sdk::{
    Client, Room,
    config::SyncSettings,
    ruma::{EventId, RoomId, device_id, room_id, user_id},
};
use matrix_sdk_base::event_cache::store::{DynEventCacheStore, MemoryStore};
use matrix_sdk_crypto::{EncryptionSettings, OlmMachine, encrypt_room_key_export};
use matrix_sdk_ui::timeline::{RoomExt, Timeline};
use parking_lot::Mutex;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::sync::{Notify, mpsc, watch};

/// The room's history before the latest sync, by the token that fetches each
/// page, and what was asked of it.
#[derive(Default)]
struct History {
    pages: HashMap<String, Page>,
    fetched: Mutex<Vec<String>>,
    /// Pages that are not answered until the test says so.
    held: Mutex<Vec<String>>,
    /// Pages the server refuses.
    refused: Mutex<Vec<String>>,
    /// Whether a device has synced before, so that what it gets next carries
    /// on from there instead of being a limited timeline with a new gap.
    synced_before: AtomicBool,
    /// What the next sync brings instead of nothing.
    next_sync: Mutex<Option<Value>>,
    requests: Mutex<Requests>,
}

struct Page {
    events: Vec<Value>,
    next: Option<&'static str>,
}

impl History {
    /// `p0` to `p2`, oldest last, each with a word only it has.
    fn of_three_pages() -> Arc<Self> {
        Self::with_pages([
            ("p0", vec![text_event("$p0", "newer page", 30)], Some("p1")),
            ("p1", vec![text_event("$p1", "middle page", 20)], Some("p2")),
            ("p2", vec![text_event("$p2", "oldest page", 10)], None),
        ])
    }

    fn with_pages<const N: usize>(
        pages: [(&str, Vec<Value>, Option<&'static str>); N],
    ) -> Arc<Self> {
        Arc::new(Self {
            pages: pages
                .into_iter()
                .map(|(token, events, next)| (token.to_owned(), Page { events, next }))
                .collect(),
            ..Self::default()
        })
    }

    fn answer(&self, line: &str) -> Option<Route> {
        if line.contains("/sync")
            && let Some(sync) = self.next_sync.lock().take()
        {
            return Some(Route::ok(sync));
        }
        if line.contains("/sync") && self.synced_before.load(Ordering::SeqCst) {
            return Some(Route::ok(json!({
                "next_batch": "again",
                "rooms": { "join": { ROOM_ID: {
                    "state": { "events": [{
                        "type": "m.room.encryption",
                        "state_key": "",
                        "sender": "@me:localhost",
                        "event_id": "$encryption",
                        "origin_server_ts": 1,
                        "content": { "algorithm": "m.megolm.v1.aes-sha2" },
                    }] },
                    "timeline": { "events": [], "limited": false },
                } } },
            })));
        }
        if !line.contains("/messages") {
            return None;
        }
        let token = line
            .split(['?', '&', ' '])
            .find_map(|part| part.strip_prefix("from="))
            .unwrap_or_default()
            .to_owned();
        self.fetched.lock().push(token.clone());
        if self.refused.lock().contains(&token) {
            return Some(Route {
                status: "403 Forbidden",
                body: json!({ "errcode": "M_FORBIDDEN", "error": "no" }).to_string(),
                delay: std::time::Duration::ZERO,
            });
        }
        let delay = if self.held.lock().contains(&token) {
            HELD_FOR
        } else {
            std::time::Duration::ZERO
        };
        let page = self.pages.get(&token);
        Some(Route {
            delay,
            ..Route::ok(json!({
                "start": token,
                "end": page.and_then(|page| page.next),
                "chunk": page.map(|page| page.events.clone()).unwrap_or_default(),
            }))
        })
    }

    fn fetched(&self) -> Vec<String> {
        self.fetched.lock().clone()
    }

    /// Keeps back the answer for the page of `token` from the latest client.
    fn hold(&self, token: &str) -> HeldAnswers {
        self.requests.lock().hold(&format!("from={token}"))
    }
}

/// Longer than any test runs, for a request that must not finish.
const HELD_FOR: std::time::Duration = std::time::Duration::from_secs(3600);

async fn client_of(history: &Arc<History>, store: Arc<DynEventCacheStore>) -> Client {
    let answers = history.clone();
    let (client, requests) = encrypted_room_client(
        vec![text_event("$latest", "latest message", 40)],
        store,
        move |line| answers.answer(line),
    )
    .await;
    history.synced_before.store(true, Ordering::SeqCst);
    *history.requests.lock() = requests;
    client
}

const OTHER_ROOM: &str = "!other:localhost";

/// Makes the client join [`OTHER_ROOM`], with `b0` the token of its history.
async fn join_other_room(client: &Client, history: &History) {
    *history.next_sync.lock() = Some(json!({
        "next_batch": "joined",
        "rooms": { "join": { OTHER_ROOM: {
            "state": { "events": [{
                "type": "m.room.encryption",
                "state_key": "",
                "sender": "@me:localhost",
                "event_id": "$other-encryption",
                "origin_server_ts": 1,
                "content": { "algorithm": "m.megolm.v1.aes-sha2" },
            }] },
            "timeline": {
                "events": [text_event("$other-latest", "latest elsewhere", 40)],
                "limited": true,
                "prev_batch": "b0",
            },
        } } },
    }));
    if let Err(error) = client.sync_once(SyncSettings::default()).await {
        panic!("joining the other room failed: {error}");
    }
    let Some(room) = client.get_room(room_id!("!other:localhost")) else {
        panic!("the client joined the room");
    };
    while find_event(&room, "$other-latest").await.is_none() {
        tokio::task::yield_now().await;
    }
}

async fn find_event(room: &Room, event_id: &str) -> Option<String> {
    let Ok((cache, _drop_handles)) = room.event_cache().await else {
        panic!("the room has an event cache");
    };
    let Ok(event_id) = EventId::parse(event_id) else {
        panic!("{event_id} is an event id");
    };
    match cache.find_event(&event_id).await {
        Ok(event) => event
            .and_then(|event| event.event_id())
            .map(|id| id.to_string()),
        Err(error) => panic!("looking in the cache failed: {error}"),
    }
}

async fn real_timeline(room: &Room) -> Timeline {
    match room.timeline().await {
        Ok(timeline) => timeline,
        Err(error) => panic!("the room has a timeline: {error}"),
    }
}

/// The ids of the messages `timeline` shows.
async fn messages_of(timeline: &Timeline) -> Vec<String> {
    timeline
        .items()
        .await
        .iter()
        .filter_map(|item| item.as_event()?.event_id().map(|id| id.to_string()))
        .collect()
}

fn memory_store() -> Arc<DynEventCacheStore> {
    Arc::new(MemoryStore::new())
}

/// A running backfill and what it tells the search page.
struct Running {
    sync: watch::Sender<SyncState>,
    coverage: mpsc::UnboundedReceiver<SearchIndexCoverageData>,
    tasks: SessionTasks,
}

impl Running {
    fn start(client: &Client, index: &Arc<AccountSearchIndex>, state: SyncState) -> Self {
        let (sync, sync_states) = watch::channel(state);
        let (announced, coverage) = mpsc::unbounded_channel();
        let foreground = subscribe_to_foreground_work(&registry::running());
        let tasks = SessionTasks::new();
        let client = client.clone();
        let index = index.clone();
        tasks.spawn(async move {
            let announce = |_: &RoomId, coverage: &SearchIndexCoverageData| {
                let _ = announced.send(coverage.clone());
            };
            run_backfill(&client, &index, sync_states, foreground, announce).await;
        });
        Self {
            sync,
            coverage,
            tasks,
        }
    }

    async fn until(&mut self, reached: impl Fn(&SearchIndexCoverageData) -> bool) {
        loop {
            match self.coverage.recv().await {
                Some(coverage) if reached(&coverage) => return,
                Some(_) => {}
                None => panic!("the backfill ended"),
            }
        }
    }

    async fn until_complete(&mut self) {
        self.until(|coverage| coverage.history_complete).await;
    }

    /// Past this the backfill has left the room and only something new sets
    /// it off again.
    async fn until_stopped(&mut self) {
        self.until(|coverage| !coverage.backfilling).await;
    }

    fn set_sync(&self, state: SyncState) {
        let _ = self.sync.send(state);
    }

    async fn stop(self) {
        self.tasks.end().await;
    }
}

fn shared_index(path: &Path) -> Arc<AccountSearchIndex> {
    Arc::new(account_search_index(path))
}

/// Past this the backfill has looked for something to do and found nothing.
async fn until_resting(rests: &mut watch::Receiver<u64>) {
    if rests.changed().await.is_err() {
        panic!("the backfill's index went away");
    }
}

/// Waits for `fetched` to have the page, which the server records first.
async fn until_fetched(history: &History, token: &str) {
    while !history
        .fetched
        .lock()
        .iter()
        .any(|fetched| fetched == token)
    {
        tokio::task::yield_now().await;
    }
}

#[tokio::test]
async fn history_this_device_never_saw_can_be_searched() {
    let history = History::of_three_pages();
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let mut running = Running::start(&client, &index, SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "middle"), ["$p1"]);
    assert_eq!(hits(&index.index, ROOM_ID, "newer"), ["$p0"]);
    assert_eq!(history.fetched(), ["p0", "p1", "p2"]);
    let saved = index.index.read_progress();
    let progress = saved.rooms.get(ROOM_ID);
    assert_eq!(
        progress.map(|progress| progress.history_complete),
        Some(true)
    );
    assert_eq!(
        progress.and_then(|progress| progress.oldest_indexed),
        Some(10)
    );
}

#[tokio::test]
async fn the_next_session_goes_on_where_the_last_one_stopped() {
    let history = History::of_three_pages();
    history.held.lock().push("p1".to_owned());
    let store = memory_store();
    let dir = scratch_dir("backfill");
    {
        let client = client_of(&history, store.clone()).await;
        let index = shared_index(&dir);
        let running = Running::start(&client, &index, SyncState::Idle);
        until_fetched(&history, "p1").await;
        running.stop().await;
        assert_eq!(hits(&index.index, ROOM_ID, "newer"), ["$p0"]);
        index.index.close();
    }

    history.held.lock().clear();
    history.fetched.lock().clear();
    let client = client_of(&history, store).await;
    let index = shared_index(&dir);
    let mut running = Running::start(&client, &index, SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(history.fetched(), ["p1", "p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "newer"), ["$p0"]);
}

#[tokio::test]
async fn a_room_with_all_of_its_history_is_not_fetched_again() {
    let history = History::of_three_pages();
    let store = memory_store();
    let dir = scratch_dir("backfill");
    {
        let client = client_of(&history, store.clone()).await;
        let index = shared_index(&dir);
        let mut running = Running::start(&client, &index, SyncState::Idle);
        running.until_complete().await;
        running.stop().await;
        index.index.close();
    }

    history.fetched.lock().clear();
    let client = client_of(&history, store).await;
    let index = shared_index(&dir);
    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start(&client, &index, SyncState::Idle);
    until_resting(&mut rests).await;
    assert!(running.coverage.try_recv().is_err());
    running.stop().await;

    assert!(history.fetched().is_empty());
}

#[tokio::test]
async fn switching_accounts_leaves_the_old_accounts_work_behind() {
    let first_history = History::of_three_pages();
    first_history.held.lock().push("p1".to_owned());
    let first_store = memory_store();
    let first_dir = scratch_dir("backfill-first");
    let first_client = client_of(&first_history, first_store.clone()).await;
    let first_index = shared_index(&first_dir);
    let first = Running::start(&first_client, &first_index, SyncState::Idle);
    until_fetched(&first_history, "p1").await;
    first.stop().await;

    let second_history =
        History::with_pages([("p0", vec![text_event("$other", "second account", 5)], None)]);
    let second_dir = scratch_dir("backfill-second");
    let second_client = client_of(&second_history, memory_store()).await;
    let second_index = shared_index(&second_dir);
    first_history.fetched.lock().clear();
    let mut second = Running::start(&second_client, &second_index, SyncState::Idle);
    second.until_complete().await;
    second.stop().await;

    assert!(first_history.fetched().is_empty());
    assert!(hits(&first_index.index, ROOM_ID, "second").is_empty());
    assert!(hits(&second_index.index, ROOM_ID, "newer").is_empty());
    assert!(
        first_index
            .index
            .read_progress()
            .rooms
            .get(ROOM_ID)
            .is_some_and(|progress| !progress.history_complete)
    );

    first_index.index.close();
    drop(first_index);
    first_history.held.lock().clear();
    let first_client = client_of(&first_history, first_store).await;
    let first_index = shared_index(&first_dir);
    let mut first = Running::start(&first_client, &first_index, SyncState::Idle);
    first.until_complete().await;
    first.stop().await;
    assert_eq!(first_history.fetched(), ["p1", "p2"]);
    assert_eq!(hits(&first_index.index, ROOM_ID, "oldest"), ["$p2"]);
}

#[test]
fn work_in_the_foreground_only_holds_back_its_own_session() {
    let other = Session::other_for_tests();
    let others_work = subscribe_to_foreground_work(&other);
    let own_work = subscribe_to_foreground_work(&registry::running());
    let held = foreground_work();
    assert_eq!(*own_work.borrow(), 1);
    assert_eq!(*others_work.borrow(), 0);
    drop(held);
    assert_eq!(*own_work.borrow(), 0);
}

#[tokio::test]
async fn nothing_is_fetched_until_sync_is_up_to_date() {
    let history = History::of_three_pages();
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start(&client, &index, SyncState::Connecting);
    until_resting(&mut rests).await;
    assert!(history.fetched().is_empty());

    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;
    assert_eq!(history.fetched(), ["p0", "p1", "p2"]);
}

#[tokio::test]
async fn going_offline_stops_it_and_coming_back_resumes_it() {
    let history = History::of_three_pages();
    history.held.lock().push("p1".to_owned());
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let mut running = Running::start(&client, &index, SyncState::Idle);
    until_fetched(&history, "p1").await;
    running.set_sync(SyncState::Connecting);
    running.until_stopped().await;
    assert!(
        !index
            .coverage(the_room(&client).room_id())
            .await
            .backfilling
    );

    history.held.lock().clear();
    let fetched_while_offline = history.fetched();
    assert_eq!(fetched_while_offline, ["p0", "p1"]);
    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
}

#[tokio::test]
async fn a_room_that_fails_waits_for_sync_to_change_state() {
    let history = History::of_three_pages();
    history.refused.lock().push("p1".to_owned());
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let mut running = Running::start(&client, &index, SyncState::Idle);
    running.until_stopped().await;
    assert_eq!(history.fetched(), ["p0", "p1"]);

    history.refused.lock().clear();
    let mut rests = index.backfill_rests.subscribe();
    index.backfill_wake.notify_one();
    until_resting(&mut rests).await;
    assert_eq!(history.fetched(), ["p0", "p1"]);

    running.set_sync(SyncState::Connecting);
    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;
    assert_eq!(history.fetched(), ["p0", "p1", "p1", "p2"]);
}

#[tokio::test]
async fn searching_a_room_that_failed_tries_it_again() {
    let history = History::of_three_pages();
    history.refused.lock().push("p1".to_owned());
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let mut running = Running::start(&client, &index, SyncState::Idle);
    running.until_stopped().await;
    history.refused.lock().clear();

    index.prefer_for_backfill(room_id!("!room:localhost"));
    running.until_complete().await;
    running.stop().await;
    assert_eq!(history.fetched(), ["p0", "p1", "p1", "p2"]);
}

#[tokio::test]
async fn work_in_the_foreground_goes_first() {
    let history = History::of_three_pages();
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let held = foreground_work();
    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start(&client, &index, SyncState::Idle);
    until_resting(&mut rests).await;
    assert!(history.fetched().is_empty());

    drop(held);
    running.until_complete().await;
    running.stop().await;
}

#[tokio::test]
async fn sync_changing_state_ends_the_request_in_flight() {
    let history = History::of_three_pages();
    let client = client_of(&history, memory_store()).await;
    let room = the_room(&client);
    let timeline = real_timeline(&room).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);
    let held = history.hold("p1");

    let mut running = Running::start(&client, &index, SyncState::Idle);
    until_fetched(&history, "p1").await;
    running.set_sync(SyncState::Connecting);
    held.until_hung_up().await;
    running.until_stopped().await;
    held.release();
    assert!(find_event(&room, "$p1").await.is_none());
    assert!(hits(&index.index, ROOM_ID, "middle").is_empty());
    assert_eq!(walk_of(&index), Some("p1".to_owned()));

    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(history.fetched(), ["p0", "p1", "p1", "p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "middle"), ["$p1"]);
    assert_eq!(messages_of(&timeline).await, ["$latest"]);
}

/// Where the test room's walk through its history got to on disk.
fn walk_of(index: &AccountSearchIndex) -> Option<String> {
    next_page_on_disk(&index.index.read_progress())
}

fn next_page_on_disk(progress: &IndexProgress) -> Option<String> {
    progress
        .rooms
        .get(ROOM_ID)?
        .history_walks
        .first()
        .map(|walk| walk.from.clone())
}

#[tokio::test]
async fn leaving_idle_during_a_wait_for_the_foreground_fetches_nothing() {
    let history = History::of_three_pages();
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let held = foreground_work();
    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start(&client, &index, SyncState::Idle);
    until_resting(&mut rests).await;

    running.set_sync(SyncState::Connecting);
    running.until_stopped().await;
    drop(held);
    assert!(history.fetched().is_empty());

    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;
    assert_eq!(history.fetched(), ["p0", "p1", "p2"]);
}

#[tokio::test]
async fn opening_the_room_during_a_wait_for_the_foreground_leaves_its_timeline_alone() {
    let history = History::of_three_pages();
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let held = foreground_work();
    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start(&client, &index, SyncState::Idle);
    until_resting(&mut rests).await;

    let timeline = real_timeline(&the_room(&client)).await;
    assert!(history.fetched().is_empty());
    drop(held);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
    assert_eq!(messages_of(&timeline).await, ["$latest"]);
}

#[tokio::test]
async fn searching_during_a_wait_for_the_foreground_changes_the_room() {
    let history = History::with_pages([
        ("p0", vec![text_event("$p0", "own page", 30)], None),
        ("b0", vec![text_event("$b0", "other page", 30)], None),
    ]);
    let client = client_of(&history, memory_store()).await;
    join_other_room(&client, &history).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let held = foreground_work();
    index.prefer_for_backfill(room_id!("!room:localhost"));
    let mut rests = index.backfill_rests.subscribe();
    let running = Running::start(&client, &index, SyncState::Idle);
    until_resting(&mut rests).await;

    index.prefer_for_backfill(room_id!("!other:localhost"));
    drop(held);
    until_complete_on_disk(&index, 2).await;
    running.stop().await;
    assert_eq!(history.fetched(), ["b0", "p0"]);
}

#[tokio::test]
async fn a_search_puts_a_room_that_failed_next_after_the_current_page() {
    let history = History::with_pages([
        ("p0", vec![text_event("$p0", "own page", 30)], None),
        ("b0", vec![text_event("$b0", "first page", 30)], Some("b1")),
        ("b1", vec![text_event("$b1", "second page", 20)], Some("b2")),
        ("b2", vec![text_event("$b2", "third page", 10)], None),
    ]);
    history.refused.lock().push("p0".to_owned());
    let client = client_of(&history, memory_store()).await;
    join_other_room(&client, &history).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);
    let held = history.hold("b1");

    index.prefer_for_backfill(room_id!("!room:localhost"));
    let running = Running::start(&client, &index, SyncState::Idle);
    until_fetched(&history, "b1").await;
    history.refused.lock().clear();
    index.prefer_for_backfill(room_id!("!room:localhost"));
    held.release();
    until_complete_on_disk(&index, 2).await;
    running.stop().await;

    assert_eq!(history.fetched(), ["p0", "b0", "b1", "p0", "b2"]);
}

/// Starts a walk at `p0`, stops it, and has a timeline load the first two pages
/// so that the walk's gap has moved on to `p2` in the store.
async fn load_two_pages_past_a_walk(
    client: &Client,
    index: &Arc<AccountSearchIndex>,
    history: &History,
) {
    history.held.lock().push("p0".to_owned());
    let running = Running::start(client, index, SyncState::Idle);
    until_fetched(history, "p0").await;
    running.stop().await;
    history.held.lock().clear();

    let room = the_room(client);
    let timeline = real_timeline(&room).await;
    let Ok((cache, _drop_handles)) = room.event_cache().await else {
        panic!("the room has an event cache");
    };
    for _ in 0..2 {
        if let Err(error) = cache.pagination().run_backwards_once(1).await {
            panic!("paginating failed: {error}");
        }
    }
    drop(timeline);
    history.fetched.lock().clear();
}

#[tokio::test]
async fn a_walk_that_reaches_what_the_timeline_loaded_looks_for_the_gap_it_moved() {
    let history = History::of_three_pages();
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);
    load_two_pages_past_a_walk(&client, &index, &history).await;

    let mut running = Running::start(&client, &index, SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(history.fetched(), ["p0", "p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
}

#[tokio::test]
async fn looking_for_the_gap_a_walk_moved_goes_past_what_was_read_before() {
    let history = History::of_three_pages();
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);
    load_two_pages_past_a_walk(&client, &index, &history).await;
    if let Some(progress) = index.state.lock().await.progress.rooms.get_mut(ROOM_ID) {
        progress.add_gap("another".to_owned());
    }
    history.held.lock().push("another".to_owned());

    let running = Running::start(&client, &index, SyncState::Idle);
    until_fetched(&history, "another").await;
    running.stop().await;

    let saved = index.index.read_progress();
    let walks = saved.rooms.get(ROOM_ID).map(|room| &room.history_walks);
    let gaps: Vec<&str> = walks
        .into_iter()
        .flatten()
        .map(|walk| walk.gap.as_str())
        .collect();
    assert_eq!(gaps, ["another", "p2"]);
}

#[tokio::test]
async fn history_stays_out_of_memory() {
    let many: Vec<Value> = (0..300)
        .map(|number| text_event(&format!("$old{number}"), "filler", 10 + number))
        .collect();
    let history = History::with_pages([("p0", many, None)]);
    let client = client_of(&history, memory_store()).await;
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir);

    let mut running = Running::start(&client, &index, SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    let room = the_room(&client);
    let Ok((cache, _drop_handles)) = room.event_cache().await else {
        panic!("the room has an event cache");
    };
    let mut in_memory = 0;
    let counted = cache
        .rfind_map_event_in_memory_by(|_| {
            in_memory += 1;
            None::<()>
        })
        .await;
    assert!(counted.is_ok());
    assert_eq!(in_memory, 1);
}

/// Starts the session of the account in `dir` the way signing in does, and
/// its indexer with sync up to date.
fn run_account(client: &Client, dir: &Path, tasks: &SessionTasks) -> Arc<Session> {
    let client = Arc::new(client.clone());
    let account = AccountDir::at(dir.to_path_buf());
    let (_, session) = registry::replace(Some(client.clone()), Some(account));
    set_sync_state_for_tests(SyncState::Idle);
    spawn_search_indexer(client, session.clone(), tasks);
    session
}

async fn index_of(session: &Session) -> Arc<AccountSearchIndex> {
    match account_index(session).await {
        Some(index) => index,
        None => panic!("the session's index opens"),
    }
}

async fn until_complete_on_disk(index: &AccountSearchIndex, rooms: usize) {
    let complete = || {
        let progress = index.index.read_progress();
        let rooms_done = progress.rooms.values();
        rooms_done.filter(|room| room.history_complete).count()
    };
    while complete() < rooms {
        tokio::task::yield_now().await;
    }
}

fn announced_since(count: usize) -> Vec<Option<i64>> {
    posted_events_for_tests("search_index_coverage")
        .iter()
        .skip(count)
        .map(|event| event["oldestIndexed"].as_i64())
        .collect()
}

#[tokio::test]
async fn an_account_switch_takes_nothing_along_and_loses_nothing() {
    let app = scratch_dir("backfill-switch");
    let (first_dir, second_dir) = (app.join("first"), app.join("second"));
    let first_history = History::of_three_pages();
    let first_store = memory_store();
    let first_client = client_of(&first_history, first_store.clone()).await;
    let held_middle = first_history.hold("p1");
    let held_oldest = first_history.hold("p2");
    let first_tasks = SessionTasks::new();
    let first = run_account(&first_client, &first_dir, &first_tasks);
    until_fetched(&first_history, "p1").await;

    let second_history =
        History::with_pages([("p0", vec![text_event("$other", "second account", 5)], None)]);
    let second_client = client_of(&second_history, memory_store()).await;
    let second_tasks = SessionTasks::new();
    let announced = posted_events_for_tests("search_index_coverage").len();
    let second = run_account(&second_client, &second_dir, &second_tasks);

    // A page landing in the old session between the switch and its end still
    // goes to the old account, and none of it is heard of.
    held_middle.release();
    until_fetched(&first_history, "p2").await;
    first_tasks.end().await;
    held_oldest.until_hung_up().await;

    let second_index = index_of(&second).await;
    while !announced_since(announced).contains(&Some(5)) {
        tokio::task::yield_now().await;
    }
    let first_index = index_of(&first).await;
    assert_eq!(hits(&first_index.index, ROOM_ID, "middle"), ["$p1"]);
    assert!(hits(&first_index.index, ROOM_ID, "second").is_empty());
    assert!(hits(&second_index.index, ROOM_ID, "middle").is_empty());
    assert_eq!(hits(&second_index.index, ROOM_ID, "second"), ["$other"]);
    assert_eq!(walk_of(&first_index), Some("p2".to_owned()));
    assert!(!announced_since(announced).contains(&Some(20)));

    second_tasks.end().await;
    close_account_index(&first).await;
    close_account_index(&second).await;
    first_history.fetched.lock().clear();
    let first_client = client_of(&first_history, first_store).await;
    let again_tasks = SessionTasks::new();
    let again = run_account(&first_client, &first_dir, &again_tasks);
    let first_index = index_of(&again).await;
    until_complete_on_disk(&first_index, 1).await;
    again_tasks.end().await;

    assert_eq!(first_history.fetched(), ["p2"]);
    assert_eq!(hits(&first_index.index, ROOM_ID, "oldest"), ["$p2"]);
}

/// `body` encrypted for [`ROOM_ID`] by someone whose keys only the returned
/// export holds.
async fn encrypted_event(event_id: &str, body: &str, dir: &Path) -> (Value, std::path::PathBuf) {
    let Ok(room_id) = RoomId::parse(ROOM_ID) else {
        panic!("the test room's id is valid");
    };
    let machine = OlmMachine::new(user_id!("@friend:localhost"), device_id!("FRIEND")).await;
    if let Err(error) = machine
        .share_room_key(&room_id, std::iter::empty(), EncryptionSettings::default())
        .await
    {
        panic!("creating the session failed: {error}");
    }
    let encrypted = machine
        .encrypt_room_event_raw(
            &room_id,
            "m.room.message",
            &matrix_sdk::ruma::serde::Raw::new(&json!({ "msgtype": "m.text", "body": body }))
                .map(|raw| raw.cast_unchecked())
                .unwrap_or_else(|error| panic!("the content is JSON: {error}")),
        )
        .await;
    let encrypted = match encrypted {
        Ok(encrypted) => encrypted,
        Err(error) => panic!("encrypting failed: {error}"),
    };
    let keys = match machine.store().export_room_keys(|_| true).await {
        Ok(keys) => keys,
        Err(error) => panic!("exporting the key failed: {error}"),
    };
    let export = match encrypt_room_key_export(&keys, "passphrase", 10) {
        Ok(export) => export,
        Err(error) => panic!("encrypting the export failed: {error}"),
    };
    let path = dir.join("keys.txt");
    if let Err(error) = std::fs::write(&path, export) {
        panic!("writing the export failed: {error}");
    }
    let event = json!({
        "type": "m.room.encrypted",
        "sender": "@friend:localhost",
        "event_id": event_id,
        "origin_server_ts": 15,
        "content": encrypted.content,
    });
    (event, path)
}

#[tokio::test]
async fn a_message_is_indexed_when_its_key_arrives_later() {
    let dir = scratch_dir("backfill");
    let (late, keys) = encrypted_event("$late", "secret from long ago", &dir).await;
    let history = History::with_pages([("p0", vec![late], None)]);
    let client = client_of(&history, memory_store()).await;
    let index = shared_index(&dir.join("index"));

    let mut running = Running::start(&client, &index, SyncState::Idle);
    running.until_complete().await;
    running.until_stopped().await;
    assert!(hits(&index.index, ROOM_ID, "secret").is_empty());
    assert!(
        index
            .index
            .read_progress()
            .rooms
            .get(ROOM_ID)
            .is_some_and(|progress| progress.undecrypted.contains("$late"))
    );

    let (_sync, sync_states) = watch::channel(SyncState::Idle);
    let following = SessionTasks::new();
    let updates = client.event_cache().subscribe_to_room_generic_updates();
    let followed = client.clone();
    let following_index = index.clone();
    let started = Arc::new(Notify::new());
    let reports_open = started.clone();
    following.spawn(async move {
        let reports = followed.event_cache().subscribe_to_decryption_reports();
        reports_open.notify_one();
        follow_event_cache(&followed, &following_index, updates, reports, sync_states).await;
    });
    started.notified().await;

    if let Err(error) = client
        .encryption()
        .import_room_keys(keys, "passphrase")
        .await
    {
        panic!("importing the key failed: {error}");
    }
    let is_settled = || {
        index
            .index
            .read_progress()
            .rooms
            .get(ROOM_ID)
            .is_some_and(|progress| progress.undecrypted.is_empty())
    };
    while !is_settled() {
        tokio::task::yield_now().await;
    }
    following.end().await;
    running.stop().await;

    assert_eq!(hits(&index.index, ROOM_ID, "secret"), ["$late"]);
}
