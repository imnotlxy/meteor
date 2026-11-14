//! The backfill against a source whose server serves a room's history in pages.

use super::super::backfill::run_backfill;
use super::super::index::IndexProgress;
use super::super::indexer::AccountSearchIndex;
use super::super::source::{ChunkContent, SourcePage};
use super::super::{BackfillTurns, ForegroundWork, IndexInbox};
use super::{
    FakeSource, HeldRead, ROOM_ID, account_search_index, hits, indexed, message, other_room, room,
    undecrypted,
};
use crate::testing::{ScratchDir, scratch_dir};
use meteor_dto::{AccountId, SearchIndexCoverageData, SyncState};
use meteor_net::{NetError, Throttled};
use parking_lot::Mutex;
use ruma::{RoomId, api::error::RetryAfter};
use std::{
    path::Path,
    sync::{Arc, atomic::Ordering},
    time::{Duration, Instant},
};
use tokio::{
    sync::{mpsc, watch},
    task::JoinHandle,
};

/// A running backfill and what it tells the search page.
struct Running {
    sync: watch::Sender<SyncState>,
    reachable: watch::Sender<u64>,
    work: Mutex<Option<ForegroundWork>>,
    coverage: mpsc::UnboundedReceiver<SearchIndexCoverageData>,
    task: JoinHandle<()>,
}

impl Running {
    fn start(index: &Arc<AccountSearchIndex>, state: SyncState) -> Self {
        Self::start_of("own", &Arc::default(), index, state)
    }

    fn start_of(
        account: &str,
        turns: &Arc<BackfillTurns>,
        index: &Arc<AccountSearchIndex>,
        state: SyncState,
    ) -> Self {
        let (sync, sync_states) = watch::channel(state);
        let (reachable, signs_of_life) = watch::channel(0);
        let (announced, coverage) = mpsc::unbounded_channel();
        let index = index.clone();
        let seat = turns.seat(AccountId::new(account));
        let task = tokio::spawn(async move {
            let announce = |_: &RoomId, coverage: &SearchIndexCoverageData| {
                let _ = announced.send(coverage.clone());
            };
            run_backfill(&index, sync_states, signs_of_life, &seat, announce).await;
        });
        Self {
            sync,
            reachable,
            work: Mutex::default(),
            coverage,
            task,
        }
    }

    fn start_with_foreground(index: &Arc<AccountSearchIndex>, state: SyncState) -> Self {
        let turns = Arc::default();
        let work = BackfillTurns::foreground_work(&turns);
        let running = Self::start_of("own", &turns, index, state);
        *running.work.lock() = Some(work);
        running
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

    fn finish_foreground_work(&self) {
        *self.work.lock() = None;
    }

    async fn stop(self) {
        self.task.abort();
        let _ = self.task.await;
    }
}

fn shared_index(path: &Path, source: &Arc<FakeSource>) -> Arc<AccountSearchIndex> {
    account_search_index(path, source).0
}

/// Past this the backfill has looked for something to do and found nothing.
async fn until_resting(rests: &mut watch::Receiver<u64>) {
    if rests.changed().await.is_err() {
        panic!("the backfill's index went away");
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn history_this_device_never_saw_can_be_searched() {
    let source = FakeSource::of_three_pages();
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "middle"), ["$p1"]);
    assert_eq!(hits(&index.index, ROOM_ID, "newer"), ["$p0"]);
    assert_eq!(source.fetched(), ["p0", "p1", "p2"]);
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

/// A page the source put in the timeline's order is no sign of the walk
/// having arrived at what the store held in order: the walk goes on from the
/// page's end without reading the room again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn pages_the_source_puts_in_order_carry_the_walk_on() {
    let source = FakeSource::of_three_pages();
    source.places_pages.store(true, Ordering::Relaxed);
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(source.fetched(), ["p0", "p1", "p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
    // The first read only: below the latest message to the gap, and below
    // the gap to nothing.
    assert_eq!(source.reads_below.load(Ordering::Relaxed), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_next_session_goes_on_where_the_last_one_stopped() {
    let source = FakeSource::of_three_pages();
    source.hold("p1");
    let dir = scratch_dir("backfill");
    {
        let index = shared_index(&dir, &source);
        let running = Running::start(&index, SyncState::Idle);
        source.until_fetched("p1").await;
        running.stop().await;
        assert_eq!(hits(&index.index, ROOM_ID, "newer"), ["$p0"]);
        index.index.close();
    }

    source.release("p1");
    source.fetched.lock().clear();
    let index = shared_index(&dir, &source);
    let mut running = Running::start(&index, SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(source.fetched(), ["p1", "p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "newer"), ["$p0"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_with_all_of_its_history_is_not_fetched_again() {
    let source = FakeSource::of_three_pages();
    let dir = scratch_dir("backfill");
    {
        let index = shared_index(&dir, &source);
        let mut running = Running::start(&index, SyncState::Idle);
        running.until_complete().await;
        running.stop().await;
        index.index.close();
    }

    source.fetched.lock().clear();
    let index = shared_index(&dir, &source);
    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start(&index, SyncState::Idle);
    until_resting(&mut rests).await;
    assert!(running.coverage.try_recv().is_err());
    running.stop().await;

    assert!(source.fetched().is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn switching_accounts_leaves_the_old_accounts_work_behind() {
    let first_source = FakeSource::of_three_pages();
    first_source.hold("p1");
    let first_dir = scratch_dir("backfill-first");
    let first_index = shared_index(&first_dir, &first_source);
    let first = Running::start(&first_index, SyncState::Idle);
    first_source.until_fetched("p1").await;
    first.stop().await;

    let second_source =
        FakeSource::with_room_and_pages(vec![("p0", message("$other", "second account", 5), None)]);
    let second_dir = scratch_dir("backfill-second");
    let second_index = shared_index(&second_dir, &second_source);
    first_source.fetched.lock().clear();
    let mut second = Running::start(&second_index, SyncState::Idle);
    second.until_complete().await;
    second.stop().await;

    assert!(first_source.fetched().is_empty());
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
    first_source.release("p1");
    let first_index = shared_index(&first_dir, &first_source);
    let mut first = Running::start(&first_index, SyncState::Idle);
    first.until_complete().await;
    first.stop().await;
    assert_eq!(first_source.fetched(), ["p1", "p2"]);
    assert_eq!(hits(&first_index.index, ROOM_ID, "oldest"), ["$p2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_is_fetched_until_sync_is_up_to_date() {
    let source = FakeSource::of_three_pages();
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start(&index, SyncState::Connecting);
    until_resting(&mut rests).await;
    assert!(source.fetched().is_empty());

    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;
    assert_eq!(source.fetched(), ["p0", "p1", "p2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn going_offline_stops_it_and_coming_back_resumes_it() {
    let source = FakeSource::of_three_pages();
    source.hold("p1");
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    source.until_fetched("p1").await;
    running.set_sync(SyncState::Connecting);
    running.until_stopped().await;
    assert!(!index.coverage(room()).await.backfilling);

    source.release("p1");
    assert_eq!(source.fetched(), ["p0", "p1"]);
    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_that_fails_waits_for_sync_to_change_state() {
    let source = FakeSource::of_three_pages();
    source.refused.lock().insert("p1".to_owned());
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    running.until_stopped().await;
    assert_eq!(source.fetched(), ["p0", "p1"]);

    source.refused.lock().clear();
    let mut rests = index.backfill_rests.subscribe();
    index.backfill_wake.notify_one();
    until_resting(&mut rests).await;
    assert_eq!(source.fetched(), ["p0", "p1"]);

    running.set_sync(SyncState::Connecting);
    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;
    assert_eq!(source.fetched(), ["p0", "p1", "p1", "p2"]);
}

/// Past this the backfill left the room without calling its history complete,
/// and waking it up fetches nothing.
async fn until_left_alone(running: &mut Running, index: &AccountSearchIndex, source: &FakeSource) {
    running.until_stopped().await;
    let fetched = source.fetched();
    let mut rests = index.backfill_rests.subscribe();
    index.backfill_wake.notify_one();
    until_resting(&mut rests).await;
    assert_eq!(source.fetched(), fetched);
    assert!(!index.coverage(room()).await.history_complete);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_empty_page_that_ends_where_it_began_stops_the_room_until_sync_changes_state() {
    let source = FakeSource::of_three_pages();
    source.answer("p1", vec![], Some("p1"));
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    until_left_alone(&mut running, &index, &source).await;
    assert_eq!(source.fetched(), ["p0", "p1"]);
    assert_eq!(walk_of(&index).as_deref(), Some("p1"));

    source.answer("p1", vec![message("$p1", "middle page", 20)], Some("p2"));
    running.set_sync(SyncState::Connecting);
    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;
    assert_eq!(source.fetched(), ["p0", "p1", "p1", "p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_of_messages_that_ends_where_it_began_is_indexed_and_stops_the_room() {
    let source = FakeSource::of_three_pages();
    source.answer("p1", vec![message("$p1", "middle page", 20)], Some("p1"));
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    until_left_alone(&mut running, &index, &source).await;
    running.stop().await;

    assert_eq!(source.fetched(), ["p0", "p1"]);
    assert_eq!(hits(&index.index, ROOM_ID, "middle"), ["$p1"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pages_that_lead_round_in_a_circle_stop_the_room_where_the_circle_closes() {
    let source = FakeSource::of_three_pages();
    source.answer("p2", vec![message("$p2", "oldest page", 10)], Some("p0"));
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    until_left_alone(&mut running, &index, &source).await;
    assert_eq!(source.fetched(), ["p0", "p1", "p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);

    running.set_sync(SyncState::Connecting);
    running.set_sync(SyncState::Idle);
    until_left_alone(&mut running, &index, &source).await;
    running.stop().await;
    assert_eq!(source.fetched(), ["p0", "p1", "p2", "p2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn searching_a_room_whose_pages_led_nowhere_tries_it_again() {
    let source = FakeSource::of_three_pages();
    source.answer("p1", vec![], Some("p1"));
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    until_left_alone(&mut running, &index, &source).await;
    source.answer("p1", vec![message("$p1", "middle page", 20)], Some("p2"));

    index.prefer_for_backfill(room());
    running.until_complete().await;
    running.stop().await;
    assert_eq!(source.fetched(), ["p0", "p1", "p1", "p2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn searching_a_room_that_failed_tries_it_again() {
    let source = FakeSource::of_three_pages();
    source.refused.lock().insert("p1".to_owned());
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    running.until_stopped().await;
    source.refused.lock().clear();

    index.prefer_for_backfill(room());
    running.until_complete().await;
    running.stop().await;
    assert_eq!(source.fetched(), ["p0", "p1", "p1", "p2"]);
}

fn unavailable() -> NetError {
    NetError::Throttled(Throttled {
        status: http::StatusCode::SERVICE_UNAVAILABLE,
        retry_after: None,
        matrix: None,
    })
}

fn lost_connection() -> NetError {
    match reqwest::Client::new().get("not a url").build() {
        Err(error) => error.into(),
        Ok(_) => panic!("that is no URL"),
    }
}

fn rate_limited(wait: Duration) -> NetError {
    NetError::Throttled(Throttled {
        status: http::StatusCode::TOO_MANY_REQUESTS,
        retry_after: Some(RetryAfter::Delay(wait)),
        matrix: None,
    })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_in_trouble_gets_asked_again_with_nothing_else_happening() {
    let source = FakeSource::of_three_pages();
    source.failing.lock().insert("p1".to_owned(), unavailable());
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    source.until_fetched("p1").await;
    source.failing.lock().clear();
    running.until_complete().await;
    running.stop().await;

    assert_eq!(source.fetched(), ["p0", "p1", "p1", "p2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_other_rooms_go_on_while_one_backs_off() {
    let source = two_rooms(vec![
        ("p0", message("$p0", "own page", 30), None),
        ("b0", message("$b0", "other page", 30), None),
    ]);
    source.failing.lock().insert("p0".to_owned(), unavailable());
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);
    index.prefer_for_backfill(room());

    let running = Running::start(&index, SyncState::Idle);
    source.until_fetched("b0").await;
    source.failing.lock().clear();
    until_complete_on_disk(&index, 2).await;
    running.stop().await;

    assert_eq!(source.fetched().first().map(String::as_str), Some("p0"));
}

/// A rate limit is the whole server's, whichever room ran into it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_holds_back_every_room_for_as_long_as_the_server_says() {
    let wait = Duration::from_millis(300);
    let source = two_rooms(vec![
        ("p0", message("$p0", "own page", 30), None),
        ("b0", message("$b0", "other page", 30), None),
    ]);
    source
        .failing
        .lock()
        .insert("p0".to_owned(), rate_limited(wait));
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);
    index.prefer_for_backfill(room());

    let started = Instant::now();
    let running = Running::start(&index, SyncState::Idle);
    source.until_fetched("p0").await;
    source.failing.lock().clear();
    source.until_fetched("b0").await;
    let waited = started.elapsed();
    until_complete_on_disk(&index, 2).await;
    running.stop().await;

    assert!(waited >= wait, "{waited:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn work_in_the_foreground_goes_first() {
    let source = FakeSource::of_three_pages();
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start_with_foreground(&index, SyncState::Idle);
    until_resting(&mut rests).await;
    assert!(source.fetched().is_empty());

    running.finish_foreground_work();
    running.until_complete().await;
    running.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sync_changing_state_ends_the_request_in_flight() {
    let source = FakeSource::of_three_pages();
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);
    source.hold("p1");

    let mut running = Running::start(&index, SyncState::Idle);
    source.until_fetched("p1").await;
    running.set_sync(SyncState::Connecting);
    source.until_hung_up().await;
    running.until_stopped().await;
    source.release("p1");
    assert!(hits(&index.index, ROOM_ID, "middle").is_empty());
    assert_eq!(walk_of(&index), Some("p1".to_owned()));

    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(source.fetched(), ["p0", "p1", "p1", "p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "middle"), ["$p1"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn leaving_idle_during_a_wait_for_the_foreground_fetches_nothing() {
    let source = FakeSource::of_three_pages();
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start_with_foreground(&index, SyncState::Idle);
    until_resting(&mut rests).await;

    running.set_sync(SyncState::Connecting);
    running.until_stopped().await;
    running.finish_foreground_work();
    assert!(source.fetched().is_empty());

    running.set_sync(SyncState::Idle);
    running.until_complete().await;
    running.stop().await;
    assert_eq!(source.fetched(), ["p0", "p1", "p2"]);
}

/// A room of each, with `p0` and `b0` the tokens of their histories.
fn two_rooms(pages: Vec<(&str, super::FakeEvent, Option<&str>)>) -> Arc<FakeSource> {
    let source = FakeSource::with_room_and_pages(pages);
    source.add_room(other_room(), "b0");
    source
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn searching_during_a_wait_for_the_foreground_changes_the_room() {
    let source = two_rooms(vec![
        ("p0", message("$p0", "own page", 30), None),
        ("b0", message("$b0", "other page", 30), None),
    ]);
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    index.prefer_for_backfill(room());
    let mut rests = index.backfill_rests.subscribe();
    let running = Running::start_with_foreground(&index, SyncState::Idle);
    until_resting(&mut rests).await;

    index.prefer_for_backfill(other_room());
    running.finish_foreground_work();
    until_complete_on_disk(&index, 2).await;
    running.stop().await;
    assert_eq!(source.fetched(), ["b0", "p0"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_search_puts_a_room_that_failed_next_after_the_current_page() {
    let source = two_rooms(vec![
        ("p0", message("$p0", "own page", 30), None),
        ("b0", message("$b0", "first page", 30), Some("b1")),
        ("b1", message("$b1", "second page", 20), Some("b2")),
        ("b2", message("$b2", "third page", 10), None),
    ]);
    source.refused.lock().insert("p0".to_owned());
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);
    source.hold("b1");

    index.prefer_for_backfill(room());
    let running = Running::start(&index, SyncState::Idle);
    source.until_fetched("b1").await;
    source.refused.lock().clear();
    index.prefer_for_backfill(room());
    source.release("b1");
    until_complete_on_disk(&index, 2).await;
    running.stop().await;

    assert_eq!(source.fetched(), ["p0", "b0", "b1", "p0", "b2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_room_with_the_latest_activity_goes_first() {
    let source = two_rooms(vec![
        ("p0", message("$p0", "own page", 30), None),
        ("b0", message("$b0", "other page", 30), None),
    ]);
    if let Some(fake) = source.rooms.lock().get_mut(room()) {
        fake.recency = Some(2);
    }
    if let Some(fake) = source.rooms.lock().get_mut(other_room()) {
        fake.recency = Some(1);
    }
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);

    let running = Running::start(&index, SyncState::Idle);
    until_complete_on_disk(&index, 2).await;
    running.stop().await;

    assert_eq!(source.fetched(), ["p0", "b0"]);
}

/// Starts a walk at `p0`, stops it, and has a timeline load the first two pages
/// so that the walk's gap has moved on to `p2` in the store.
async fn load_two_pages_past_a_walk(index: &Arc<AccountSearchIndex>, source: &FakeSource) {
    source.hold("p0");
    let running = Running::start(index, SyncState::Idle);
    source.until_fetched("p0").await;
    running.stop().await;
    source.release("p0");

    source.timeline_loaded(&["p0", "p1"], "p2");
    source.fetched.lock().clear();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_walk_that_reaches_what_the_timeline_loaded_looks_for_the_gap_it_moved() {
    let source = FakeSource::of_three_pages();
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);
    load_two_pages_past_a_walk(&index, &source).await;

    let mut running = Running::start(&index, SyncState::Idle);
    running.until_complete().await;
    running.stop().await;

    assert_eq!(source.fetched(), ["p0", "p2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "oldest"), ["$p2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn looking_for_the_gap_a_walk_moved_goes_past_what_was_read_before() {
    let source = FakeSource::of_three_pages();
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);
    load_two_pages_past_a_walk(&index, &source).await;
    if let Some(progress) = index.state.lock().await.progress.rooms.get_mut(ROOM_ID) {
        progress.add_gap("another".to_owned());
    }
    source.hold("another");

    let running = Running::start(&index, SyncState::Idle);
    source.until_fetched("another").await;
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_of_a_page_is_indexed_when_its_key_arrives_later() {
    let source = FakeSource::with_room_and_pages(vec![("p0", undecrypted("$late"), None)]);
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);

    let mut running = Running::start(&index, SyncState::Idle);
    running.until_complete().await;
    running.until_stopped().await;
    running.stop().await;
    assert!(
        index
            .index
            .read_progress()
            .rooms
            .get(ROOM_ID)
            .is_some_and(|progress| progress.undecrypted.contains("$late"))
    );

    source.replace(message("$late", "secret from long ago", 15));
    inbox.note_events(room(), [super::event_id("$late")]);
    super::indexed(&index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "secret"), ["$late"]);
    assert!(
        index
            .index
            .read_progress()
            .rooms
            .get(ROOM_ID)
            .is_some_and(|progress| progress.undecrypted.is_empty())
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_the_timelines_bridge_gets_no_walk_and_holds_the_room_back_until_it_closes() {
    let source = FakeSource::of_three_pages();
    source.set_oldest_chunk(ChunkContent::BridgedGap);
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);
    indexed(&index).await;

    let mut rests = index.backfill_rests.subscribe();
    let mut running = Running::start(&index, SyncState::Idle);
    until_resting(&mut rests).await;
    assert!(source.fetched().is_empty());
    assert_eq!(walk_of(&index), None);
    assert!(!index.coverage(room()).await.history_complete);

    source.set_oldest_chunk(ChunkContent::Gap("p1".to_owned()));
    inbox.note_gap(room());
    indexed(&index).await;
    running.until_complete().await;
    running.stop().await;

    assert_eq!(source.fetched(), ["p1", "p2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_whose_bridged_gap_closes_on_its_start_has_nothing_left_to_fetch() {
    let source = FakeSource::of_three_pages();
    source.set_oldest_chunk(ChunkContent::BridgedGap);
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);
    indexed(&index).await;

    source.set_oldest_chunk(ChunkContent::Events(Vec::new()));
    inbox.note_gap(room());
    indexed(&index).await;

    assert!(index.coverage(room()).await.history_complete);
    let mut rests = index.backfill_rests.subscribe();
    let running = Running::start(&index, SyncState::Idle);
    until_resting(&mut rests).await;
    running.stop().await;
    assert!(source.fetched().is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn history_called_complete_is_not_while_a_gap_is_being_bridged() {
    let source = FakeSource::of_three_pages();
    source.set_oldest_chunk(ChunkContent::Events(Vec::new()));
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);
    indexed(&index).await;
    assert!(index.coverage(room()).await.history_complete);

    source.deliver_past_a_bridged_gap(vec![message("$new", "new", 50)]);
    inbox.note_gap(room());
    indexed(&index).await;

    assert!(!index.coverage(room()).await.history_complete);
}

/// A room read to its start, and a read of it stopped as `hold` tells, short
/// of the gap that comes next.
async fn read_begun_before_a_gap(
    hold: impl FnOnce(&FakeSource) -> HeldRead,
) -> (
    Arc<FakeSource>,
    Arc<AccountSearchIndex>,
    Arc<IndexInbox>,
    JoinHandle<()>,
    HeldRead,
    ScratchDir,
) {
    let source = FakeSource::of_three_pages();
    source.set_oldest_chunk(ChunkContent::Events(Vec::new()));
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);
    let mut held = hold(&source);
    let reading = index.clone();
    let read = tokio::spawn(async move { indexed(&reading).await });
    held.until_arrived().await;
    source.deliver_past_a_bridged_gap(vec![message("$new", "new", 50)]);
    (source, index, inbox, read, held, dir)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_from_before_a_gap_does_not_undo_what_a_later_read_found() {
    let (_source, index, inbox, read, held, _dir) =
        read_begun_before_a_gap(FakeSource::hold_next_read).await;

    inbox.note_gap(room());
    indexed(&index).await;
    held.release();
    assert!(read.await.is_ok());

    assert!(!index.coverage(room()).await.history_complete);
    let state = index.state.lock().await;
    let progress = state.progress.rooms.get(ROOM_ID);
    assert_eq!(
        progress.and_then(|room| room.interrupted_read.clone()),
        None
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_that_was_forgotten_on_its_way_does_not_count_as_done() {
    let (_source, index, _inbox, read, held, _dir) =
        read_begun_before_a_gap(|source| source.hold_read_below(1)).await;

    index.forget_store_reads().await;
    held.release();
    assert!(read.await.is_ok());
    indexed(&index).await;

    assert!(!index.coverage(room()).await.history_complete);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_asked_for_before_a_gap_leaves_the_gap_to_be_fetched() {
    let source = FakeSource::with_chunks(Vec::new());
    source.hold("");
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);
    let mut running = Running::start(&index, SyncState::Idle);
    source.until_fetched("").await;

    let gap = ChunkContent::Gap("below-new".to_owned());
    source.deliver_past(gap, vec![message("$new", "new", 50)]);
    inbox.note_gap(room());
    indexed(&index).await;
    source.release("");
    source.until_fetched("below-new").await;
    running.until_complete().await;
    running.stop().await;

    assert_eq!(source.fetched(), ["", "below-new"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_that_came_up_during_a_walk_outlives_the_walk_reaching_the_start() {
    let source = FakeSource::of_three_pages();
    source.hold("p2");
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);
    let mut running = Running::start(&index, SyncState::Idle);
    source.until_fetched("p2").await;

    let gap = ChunkContent::Gap("below-new".to_owned());
    source.deliver_past(gap, vec![message("$new", "new", 50)]);
    inbox.note_gap(room());
    indexed(&index).await;
    source.release("p2");
    running.until_complete().await;
    running.stop().await;

    assert!(source.fetched().contains(&"below-new".to_owned()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_walk_ending_on_a_changed_store_leaves_no_read_of_before_to_have_the_last_word() {
    let source = FakeSource::of_three_pages();
    let dir = scratch_dir("backfill");
    let (index, _inbox) = account_search_index(&dir, &source);
    indexed(&index).await;
    let asked_at = index.store_version(room()).await;

    let mut held = source.hold_next_read();
    index.forget_store_reads().await;
    let reading = index.clone();
    let read = tokio::spawn(async move { indexed(&reading).await });
    held.until_arrived().await;
    let end = SourcePage::default();
    let taken = index
        .take_history_page(room(), Some("p0".to_owned()), end, asked_at)
        .await;
    assert!(taken.is_ok());
    held.release();
    assert!(read.await.is_ok());
    indexed(&index).await;

    assert!(index.coverage(room()).await.history_complete);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn gaps_coming_up_above_a_walk_do_not_keep_it_from_moving_on() {
    let source = FakeSource::of_three_pages();
    let pages = ["p0", "p1", "p2"];
    for page in pages {
        source.hold(page);
    }
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);
    let mut running = Running::start(&index, SyncState::Idle);

    for page in pages {
        source.until_fetched(page).await;
        let gap = ChunkContent::Gap(format!("above-{page}"));
        source.deliver_past(gap, vec![message(&format!("$above-{page}"), "new", 50)]);
        inbox.note_gap(room());
        indexed(&index).await;
        source.release(page);
    }
    running.until_complete().await;
    running.stop().await;

    assert_eq!(
        source.fetched(),
        ["p0", "p1", "p2", "above-p0", "above-p1", "above-p2"]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_walk_ending_past_a_bridged_gap_that_came_up_leaves_the_room_incomplete() {
    let source = FakeSource::of_three_pages();
    source.hold("p2");
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);
    let mut running = Running::start(&index, SyncState::Idle);
    source.until_fetched("p2").await;

    source.deliver_past_a_bridged_gap(vec![message("$new", "new", 50)]);
    inbox.note_gap(room());
    indexed(&index).await;
    source.release("p2");
    running.until_stopped().await;
    running.stop().await;

    assert!(!index.coverage(room()).await.history_complete);
}

/// From new to old: `$new`, a bridged gap, `$read` and `$oldest`, and a read
/// stopped with all but `$oldest` behind it.
async fn read_stopped_past_a_bridged_gap() -> (
    Arc<FakeSource>,
    Arc<AccountSearchIndex>,
    Arc<IndexInbox>,
    JoinHandle<()>,
    HeldRead,
    ScratchDir,
) {
    let oldest = vec![message("$oldest", "oldest", 10)];
    let read = vec![message("$read", "read", 20)];
    let source = FakeSource::with_chunks(vec![oldest, read]);
    source.deliver_past_a_bridged_gap(vec![message("$new", "new", 50)]);
    let dir = scratch_dir("backfill");
    let (index, inbox) = account_search_index(&dir, &source);
    let mut held = source.hold_read_below(1);
    let reading = index.clone();
    let read = tokio::spawn(async move { indexed(&reading).await });
    held.until_arrived().await;
    (source, index, inbox, read, held, dir)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_resuming_past_a_bridged_gap_knows_of_the_gap() {
    let (_source, index, _inbox, read, held, _dir) = read_stopped_past_a_bridged_gap().await;

    index.forget_store_reads().await;
    indexed(&index).await;
    assert!(!index.coverage(room()).await.history_complete);

    held.release();
    assert!(read.await.is_ok());
    assert!(!index.coverage(room()).await.history_complete);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_next_session_resuming_past_a_bridged_gap_knows_of_the_gap() {
    let (source, index, _inbox, read, _held, dir) = read_stopped_past_a_bridged_gap().await;
    read.abort();
    let _ = read.await;
    index.index.close();
    drop(index);

    let (index, _inbox) = account_search_index(&dir, &source);
    indexed(&index).await;

    assert!(!index.coverage(room()).await.history_complete);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_stopped_past_a_bridged_gap_that_closed_is_not_gone_on_with() {
    let (source, index, inbox, read, _held, _dir) = read_stopped_past_a_bridged_gap().await;
    read.abort();
    let _ = read.await;

    source.close_the_bridged_gap();
    inbox.note_gap(room());
    indexed(&index).await;

    assert!(index.coverage(room()).await.history_complete);
}

/// A backfill per account, each with a page or more of its own, sharing their
/// turns the way the accounts of an app do.
struct Accounts {
    turns: Arc<BackfillTurns>,
    journal: Arc<Mutex<Vec<String>>>,
    _dir: crate::testing::ScratchDir,
}

impl Accounts {
    fn new() -> Self {
        Self {
            turns: Arc::default(),
            journal: Arc::default(),
            _dir: scratch_dir("backfill-accounts"),
        }
    }

    fn with_pages(
        &self,
        name: &str,
        tokens: &[&str],
    ) -> (Arc<FakeSource>, Arc<AccountSearchIndex>) {
        let source = Arc::new(FakeSource::default());
        source.add_room(room(), tokens[0]);
        let pages = tokens.iter().enumerate().map(|(at, token)| {
            let id = format!("${token}");
            let page = message(&id, token, 30 - i64::try_from(at).unwrap_or_default());
            (*token, page, tokens.get(at + 1).copied())
        });
        source.add_pages(pages.collect());
        *source.journal.lock() = Some(self.journal.clone());
        let index = shared_index(&self._dir.join(name), &source);
        (source, index)
    }

    fn run(&self, name: &str, index: &Arc<AccountSearchIndex>) -> Running {
        Running::start_of(name, &self.turns, index, SyncState::Idle)
    }

    fn journal(&self) -> Vec<String> {
        self.journal.lock().clone()
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn two_jobs_of_an_account_take_turns_and_one_leaving_keeps_the_other_in_line() {
    let turns = Arc::<BackfillTurns>::default();
    let account = AccountId::new("own");
    let (first, second) = (turns.seat(account.clone()), turns.bridging_seat(account));
    first.wants_turns();
    second.wants_turns();

    drop(first.turn().await);
    drop(second.turn().await);
    drop(first.turn().await);
    first.wants_no_turns();

    drop(second.turn().await);
    turns.until_in_line(1).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_account_in_front_goes_first_and_then_the_others_take_turns() {
    let accounts = Accounts::new();
    let (_, front) = accounts.with_pages("front", &["f0", "f1"]);
    let (_, first) = accounts.with_pages("first", &["a0", "a1"]);
    let (_, second) = accounts.with_pages("second", &["b0", "b1"]);
    accounts
        .turns
        .set_foreground_account(Some(AccountId::new("front")));
    let held = accounts.turns.foreground_work();
    let mut rests = [&first, &second, &front].map(|index| index.backfill_rests.subscribe());

    let running = [
        accounts.run("first", &first),
        accounts.run("second", &second),
        accounts.run("front", &front),
    ];
    for rests in &mut rests {
        until_resting(rests).await;
    }
    assert!(accounts.journal().is_empty());
    drop(held);
    for index in [&first, &second, &front] {
        until_complete_on_disk(index, 1).await;
    }
    for backfill in running {
        backfill.stop().await;
    }

    assert_eq!(accounts.journal(), ["f0", "f1", "a0", "b0", "a1", "b1"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_one_account_fetches_at_a_time() {
    let accounts = Accounts::new();
    let (first_source, first) = accounts.with_pages("first", &["a0"]);
    let (_, second) = accounts.with_pages("second", &["b0"]);
    first_source.hold("a0");

    let first_running = accounts.run("first", &first);
    first_source.until_fetched("a0").await;
    let mut rests = second.backfill_rests.subscribe();
    let second_running = accounts.run("second", &second);
    until_resting(&mut rests).await;
    assert_eq!(accounts.journal(), ["a0"]);

    first_source.release("a0");
    until_complete_on_disk(&second, 1).await;
    first_running.stop().await;
    second_running.stop().await;
    assert_eq!(accounts.journal(), ["a0", "b0"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn work_in_any_account_stops_the_next_page_of_all_of_them() {
    let accounts = Accounts::new();
    let (first_source, first) = accounts.with_pages("first", &["a0", "a1"]);
    let (_, second) = accounts.with_pages("second", &["b0"]);
    first_source.hold("a0");
    let first_running = accounts.run("first", &first);
    let second_running = accounts.run("second", &second);
    first_source.until_fetched("a0").await;

    let held = accounts.turns.foreground_work();
    let mut rests = first.backfill_rests.subscribe();
    first_source.release("a0");
    until_resting(&mut rests).await;
    assert_eq!(accounts.journal(), ["a0"]);

    drop(held);
    for index in [&first, &second] {
        until_complete_on_disk(index, 1).await;
    }
    first_running.stop().await;
    second_running.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_held_back_by_its_server_holds_up_no_other() {
    let accounts = Accounts::new();
    let (front_source, front) = accounts.with_pages("front", &["f0"]);
    let (_, behind) = accounts.with_pages("behind", &["b0"]);
    front_source
        .failing
        .lock()
        .insert("f0".to_owned(), rate_limited(Duration::from_secs(3600)));
    accounts
        .turns
        .set_foreground_account(Some(AccountId::new("front")));

    let front_running = accounts.run("front", &front);
    front_source.until_fetched("f0").await;
    let behind_running = accounts.run("behind", &behind);
    until_complete_on_disk(&behind, 1).await;

    front_running.stop().await;
    behind_running.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_that_lost_the_connection_waits_for_a_sign_of_life() {
    let source = FakeSource::of_three_pages();
    source
        .failing
        .lock()
        .insert("p1".to_owned(), lost_connection());
    let dir = scratch_dir("backfill");
    let index = shared_index(&dir, &source);
    let mut rests = index.backfill_rests.subscribe();

    let mut running = Running::start(&index, SyncState::Idle);
    running.until_stopped().await;
    until_resting(&mut rests).await;
    source.failing.lock().clear();
    assert_eq!(source.fetched(), ["p0", "p1"]);

    let _ = running.reachable.send(1);
    running.until_complete().await;
    running.stop().await;
    assert_eq!(source.fetched(), ["p0", "p1", "p1", "p2"]);
}
