//! Fetches the history of encrypted rooms that this device never saw, so that
//! a search finds it too.
//!
//! The pages come from [`Room::messages`] and not from the event cache's own
//! pagination. That one runs in a task of the cache's, shared with the timeline
//! and out of reach for whoever wants it to stop, while this request ends with
//! its future. The messages also stay out of the timeline and out of memory:
//! they only go to the cache's store, which is where late keys find them.
//!
//! A room's history is walked gap by gap: each gap in the cache's store is a
//! token to start from, and a walk ends where it arrives at events that store
//! holds in order, or at the start of the room. `progress.json` keeps where
//! every walk is, so a restart carries on from there.
//!
//! One room at a time, one page at a time, and only while there is nothing
//! better to do:
//! - Nothing is requested unless sync is up to date. Sync changing state ends a
//!   request in flight, and nothing but sync changing state starts it again.
//! - A room that fails is left alone until sync next changes state, the user
//!   searches it or the next session, while the others go on.
//! - Commands the user waits for go first, see [`foreground_work`].

use super::{AccountSearchIndex, IndexingError, SessionLocal};
use crate::client::session::registry::{self, Session};
use crate::dto::{SearchIndexCoverageData, SyncState};
use matrix_sdk::{
    Client, Room,
    room::MessagesOptions,
    ruma::{OwnedRoomId, RoomId},
};
use std::{cmp::Reverse, collections::HashSet, sync::Arc};
use tokio::sync::watch;

/// As many as a server hands out in one go without taking long over it.
const PAGE_EVENTS: u16 = 100;

/// How many commands the user waits for are running.
static FOREGROUND_WORK: SessionLocal<watch::Sender<usize>> =
    SessionLocal::new(|| watch::channel(0).0);

/// Holds the backfill back for as long as it lives.
pub(in crate::client) struct ForegroundWork(Arc<watch::Sender<usize>>);

/// To hold on to while the user waits for something the backfill would slow
/// down, such as a room opening or older messages loading.
pub(in crate::client) fn foreground_work() -> ForegroundWork {
    let count = FOREGROUND_WORK.of(&registry::running());
    count.send_modify(|count| *count += 1);
    ForegroundWork(count)
}

impl Drop for ForegroundWork {
    fn drop(&mut self) {
        self.0.send_modify(|count| *count -= 1);
    }
}

pub(super) fn subscribe_to_foreground_work(session: &Session) -> watch::Receiver<usize> {
    FOREGROUND_WORK.of(session).subscribe()
}

pub(super) fn sync_is_up(sync_states: &mut watch::Receiver<SyncState>) -> bool {
    *sync_states.borrow_and_update() == SyncState::Idle
}

/// How the attempt at a page ended.
#[derive(Debug, PartialEq)]
enum PageResult {
    Committed,
    /// Sync changed state, and the request went with it.
    SyncChanged,
}

/// The work of one session, ending with it. Stops by being dropped, which is
/// safe at any await: what was committed counts, and the rest gets done again.
pub(super) async fn run_backfill(
    client: &Client,
    index: &AccountSearchIndex,
    mut sync_states: watch::Receiver<SyncState>,
    mut foreground: watch::Receiver<usize>,
    announce: impl Fn(&RoomId, &SearchIndexCoverageData),
) {
    let mut left_alone = HashSet::new();
    let mut current: Option<Room> = None;
    loop {
        if let Some(searched) = index.searched_anew.lock().take() {
            left_alone.remove(&searched);
        }
        let next = if sync_is_up(&mut sync_states) {
            next_room(client, index, current.as_ref(), &left_alone).await
        } else {
            None
        };
        if current.as_ref().map(|room| room.room_id()) != next.as_ref().map(|room| room.room_id()) {
            if let Some(room) = current.take() {
                *index.backfilling.lock() = None;
                announce(room.room_id(), &index.coverage(room.room_id()).await);
            }
            if let Some(room) = &next {
                *index.backfilling.lock() = Some(room.room_id().to_owned());
                announce(room.room_id(), &index.coverage(room.room_id()).await);
            }
            current = next;
        }
        let Some(room) = &current else {
            tokio::select! {
                biased;
                changed = sync_states.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    left_alone.clear();
                }
                () = index.backfill_wake.notified() => {}
                () = rest(index) => {}
            }
            continue;
        };

        // Anything can have happened by the end of this wait, so it goes back
        // to the top to look at the state of things again.
        if *foreground.borrow_and_update() > 0 {
            tokio::select! {
                biased;
                changed = sync_states.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    left_alone.clear();
                }
                free = foreground.wait_for(|count| *count == 0) => {
                    if free.is_err() {
                        return;
                    }
                }
                () = rest(index) => {}
            }
            continue;
        }

        match fetch_page(room, index, &mut sync_states).await {
            Ok(PageResult::Committed) => {}
            Ok(PageResult::SyncChanged) => {
                if sync_states.has_changed().is_err() {
                    return;
                }
                left_alone.clear();
            }
            Err(error) => {
                eprintln!(
                    "meteor: fetching the history of {room_id} failed: {error}",
                    room_id = room.room_id()
                );
                left_alone.insert(room.room_id().to_owned());
            }
        }
        announce(room.room_id(), &index.coverage(room.room_id()).await);
    }
}

/// Tells a test that the backfill got held up, which it only is if this gets
/// to run.
async fn rest(_index: &AccountSearchIndex) {
    #[cfg(test)]
    _index.backfill_rests.send_modify(|rests| *rests += 1);
    std::future::pending().await
}

/// The room to work on: the one searched in, or else the current one so as to
/// finish it, or else the most recently active one.
async fn next_room(
    client: &Client,
    index: &AccountSearchIndex,
    current: Option<&Room>,
    left_alone: &HashSet<OwnedRoomId>,
) -> Option<Room> {
    let searched = index.searched.lock().clone();
    let state = index.state.lock().await;
    let mut candidates: Vec<Room> = client
        .joined_rooms()
        .into_iter()
        .filter(|room| room.encryption_state().is_encrypted())
        .filter(|room| !left_alone.contains(room.room_id()))
        .filter(|room| {
            !state
                .progress
                .rooms
                .get(room.room_id().as_str())
                .is_some_and(|progress| progress.history_complete)
        })
        .collect();
    drop(state);
    candidates.sort_by_key(|room| {
        (
            searched.as_deref() != Some(room.room_id()),
            current.is_none_or(|current| current.room_id() != room.room_id()),
            Reverse(room.recency_stamp().map(u64::from)),
        )
    });
    candidates.into_iter().next()
}

/// Only the request can be cut short by sync: a page that made it here is
/// committed, as dropping that half way would only mean doing it again.
async fn fetch_page(
    room: &Room,
    index: &AccountSearchIndex,
    sync_states: &mut watch::Receiver<SyncState>,
) -> Result<PageResult, IndexingError> {
    index.catch_up(room).await?;
    let Some(from) = index.next_history_page(room.room_id()).await else {
        return Ok(PageResult::Committed);
    };
    let mut options = MessagesOptions::backward().from(from.as_deref());
    options.limit = PAGE_EVENTS.into();
    let page = tokio::select! {
        biased;
        _ = sync_states.changed() => return Ok(PageResult::SyncChanged),
        page = room.messages(options) => page.map_err(IndexingError::Server)?,
    };
    index.take_history_page(room, from, page).await?;
    Ok(PageResult::Committed)
}
