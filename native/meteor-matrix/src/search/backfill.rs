//! Fetches the history of encrypted rooms that this device never saw, so that
//! a search finds it too.
//!
//! The pages stay out of memory: they go to the store, which is where late
//! keys find them. A page that continues the history behind one of the
//! timeline's gaps takes its place there, so that paginating there later
//! needs no request of its own; the others are stored without a place in the
//! room's order, and their gap stays until pagination gets there.
//!
//! A room's history is walked gap by gap: each gap in the store is a token to
//! start from, and a walk ends where it arrives at events the store holds in
//! order, or at the start of the room. `progress.json` keeps where every walk
//! is, so a restart carries on from there.
//!
//! One room at a time, one page at a time, and only while there is nothing
//! better to do:
//! - Nothing is requested unless sync is up to date. Sync changing state ends a
//!   request in flight, and nothing but sync changing state starts it again.
//! - A room that fails waits as [`Setbacks`] tells, while the others go on.
//! - Each page takes a turn, which all accounts share, see [`super::turns`].

use super::indexer::{AccountSearchIndex, IndexingError};
use super::setbacks::Setbacks;
use super::source::EncryptedRoom;
use super::turns::BackfillSeat;
use meteor_dto::{SearchIndexCoverageData, SyncState};
use ruma::{OwnedRoomId, RoomId};
use std::cmp::Reverse;
use tokio::{sync::watch, time::Instant};

/// As many as a server hands out in one go without taking long over it.
const PAGE_EVENTS: u16 = 100;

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
    index: &AccountSearchIndex,
    mut sync_states: watch::Receiver<SyncState>,
    mut reachable: watch::Receiver<u64>,
    seat: &BackfillSeat,
    announce: impl Fn(&RoomId, &SearchIndexCoverageData),
) {
    let mut setbacks = Setbacks::default();
    let mut turn = None;
    let mut current: Option<OwnedRoomId> = None;
    loop {
        if let Some(searched) = index.searched_anew.lock().take() {
            setbacks.forget_room(&searched);
        }
        if reachable.has_changed().unwrap_or(false) {
            reachable.mark_unchanged();
            setbacks.server_answered();
        }
        let next = if sync_is_up(&mut sync_states) && !setbacks.is_rate_limited() {
            next_room(index, current.as_deref(), &setbacks).await
        } else {
            None
        };
        if current != next {
            if let Some(room_id) = current.take() {
                *index.backfilling.lock() = None;
                announce(&room_id, &index.coverage(&room_id).await);
            }
            if let Some(room_id) = &next {
                *index.backfilling.lock() = Some(room_id.clone());
                announce(room_id, &index.coverage(room_id).await);
            }
            current = next;
        }
        let Some(room_id) = &current else {
            turn = None;
            seat.wants_no_turns();
            tokio::select! {
                biased;
                changed = sync_states.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    setbacks.sync_changed();
                }
                () = index.backfill_wake.notified() => {}
                alive = reachable.changed(), if setbacks.waits_for_server() => {
                    if alive.is_err() {
                        return;
                    }
                    setbacks.server_answered();
                }
                () = until(setbacks.next_wake()) => {}
                () = rest(index) => {}
            }
            continue;
        };

        // Anything can have happened by the end of this wait, so it goes back
        // to the top to look at the state of things again.
        seat.wants_turns();
        if turn.is_none() {
            tokio::select! {
                biased;
                changed = sync_states.changed() => {
                    if changed.is_err() {
                        return;
                    }
                    setbacks.sync_changed();
                }
                taken = seat.turn() => turn = Some(taken),
                () = rest(index) => {}
            }
            continue;
        }

        match fetch_page(room_id, index, &mut sync_states).await {
            Ok(PageResult::Committed) => setbacks.page_arrived(room_id),
            Ok(PageResult::SyncChanged) => {
                if sync_states.has_changed().is_err() {
                    return;
                }
                setbacks.sync_changed();
            }
            Err(error) => {
                eprintln!("meteor: fetching the history of {room_id} failed: {error}");
                setbacks.take_failure(room_id, error.net());
            }
        }
        turn = None;
        announce(room_id, &index.coverage(room_id).await);
    }
}

/// Tells the search page of history the index took in beside the backfill
/// in the room it is at, such as what sync brought while a page is on its
/// way, and of rooms a read of the store found complete, which the backfill
/// never gets to. The backfill announces everything else it changes itself.
pub(super) async fn announce_coverage_changes(
    index: &AccountSearchIndex,
    announce: impl Fn(&RoomId, &SearchIndexCoverageData),
) {
    loop {
        index.coverage_wake.notified().await;
        let reached_further = std::mem::take(&mut *index.coverage_changed.lock());
        let mut rooms = std::mem::take(&mut *index.completeness_changed.lock());
        let backfilled = index.backfilling.lock().clone();
        rooms.extend(
            reached_further
                .into_iter()
                .filter(|room_id| Some(room_id) == backfilled.as_ref()),
        );
        for room_id in rooms {
            announce(&room_id, &index.coverage(&room_id).await);
        }
    }
}

async fn until(wake: Option<Instant>) {
    match wake {
        Some(wake) => tokio::time::sleep_until(wake).await,
        None => std::future::pending().await,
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
    index: &AccountSearchIndex,
    current: Option<&RoomId>,
    setbacks: &Setbacks,
) -> Option<OwnedRoomId> {
    let rooms = match index.source.encrypted_rooms().await {
        Ok(rooms) => rooms,
        Err(error) => {
            eprintln!("meteor: listing the rooms to fetch failed: {error}");
            return None;
        }
    };
    let searched = index.searched.lock().clone();
    let state = index.state.lock().await;
    let mut candidates: Vec<EncryptedRoom> = rooms
        .into_iter()
        .filter(|room| !setbacks.holds_back(&room.room_id))
        .filter(|room| {
            !state
                .progress
                .rooms
                .get(room.room_id.as_str())
                .is_some_and(|progress| progress.history_complete)
        })
        .collect();
    drop(state);
    candidates.sort_by_key(|room| {
        (
            searched.as_deref() != Some(&room.room_id),
            current != Some(&room.room_id),
            Reverse(room.recency),
        )
    });
    candidates.into_iter().next().map(|room| room.room_id)
}

/// Only the request can be cut short by sync: a page that made it here is
/// committed, as dropping that half way would only mean doing it again.
async fn fetch_page(
    room_id: &RoomId,
    index: &AccountSearchIndex,
    sync_states: &mut watch::Receiver<SyncState>,
) -> Result<PageResult, IndexingError> {
    index.catch_up(room_id).await?;
    let asked_at = index.store_version(room_id).await;
    let Some(from) = index.next_history_page(room_id).await else {
        return Ok(PageResult::Committed);
    };
    let page = tokio::select! {
        biased;
        _ = sync_states.changed() => return Ok(PageResult::SyncChanged),
        page = index.source.history_page(room_id, from.as_deref(), PAGE_EVENTS) => page,
    };
    index
        .take_history_page(room_id, from, page?, asked_at)
        .await?;
    Ok(PageResult::Committed)
}
