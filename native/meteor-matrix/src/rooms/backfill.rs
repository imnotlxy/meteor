//! Settles previews the stored events can't: a room with nothing to show in
//! what is stored while older history exists, or whose latest event edits or
//! reacts to a message that is not stored. Such a message is asked for by its
//! ID, and then has the same checks to pass as any other. Otherwise one walk
//! back through `/messages` finds a message or the start of the room, and
//! that is the end of it. Rooms that failed are for the caller to pass again,
//! when sync next recovers.

use super::{RoomsModel, event_log, preview};
use futures_util::{StreamExt, stream::FuturesUnordered};
use meteor_store::{ChunkRow, PreviewStatus, ReadTx, StoreError};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId, events::AnySyncTimelineEvent, serde::Raw};
#[cfg(test)]
use std::collections::BTreeMap;
use std::{
    collections::{BTreeSet, VecDeque},
    future::Future,
    pin::Pin,
};

const PAGE_SIZE: u16 = 20;
/// An ignore list change hits every room at once, which must not become as
/// many requests at once.
const CONCURRENT_BACKFILLS: usize = 4;

/// A page of `/messages`, newest first.
#[derive(Debug, Default)]
pub struct HistoryPage {
    pub events: Vec<Raw<AnySyncTimelineEvent>>,
    /// Leads further back; `None` at the start of the room.
    pub end: Option<String>,
}

/// The request failed; asking again later may succeed.
#[derive(Debug)]
pub struct HistoryUnavailable;

/// How a run over the rooms ended.
#[cfg(test)]
#[derive(Debug, Default)]
pub struct Backfilled {
    /// Rooms that are still to do.
    pub failed: BTreeSet<OwnedRoomId>,
    /// Stored events whose copies in the history showed them redacted, for
    /// the timelines showing them.
    pub redacted: BTreeMap<OwnedRoomId, Vec<OwnedEventId>>,
}

/// What a page or a fetched event turned up.
#[derive(Debug, Default)]
pub struct FoundInHistory {
    /// Stored events whose copies showed them redacted, for the timelines
    /// showing them.
    pub redacted: Vec<OwnedEventId>,
    /// Events that are new to the store. They arrive encrypted, and only
    /// decrypting them tells whether they are messages at all.
    pub stored: Vec<OwnedEventId>,
}

/// Takes what history turned up. The room's walk goes on after this returns,
/// so what comes of it counts for the next step.
pub trait BackfillSink: Sync {
    fn take(&self, room_id: &RoomId, found: FoundInHistory) -> impl Future<Output = ()> + Send;
}

/// `GET /rooms/{room_id}/messages` going backwards.
pub trait RoomHistory: Send + Sync {
    fn page(
        &self,
        room_id: &RoomId,
        from: &str,
        limit: u16,
    ) -> impl Future<Output = Result<HistoryPage, HistoryUnavailable>> + Send;

    /// `GET /rooms/{room_id}/event/{event_id}`; `None` when the server says
    /// there is no such event for this user.
    fn event(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> impl Future<Output = Result<Option<Raw<AnySyncTimelineEvent>>, HistoryUnavailable>> + Send;
}

#[derive(Debug)]
pub enum BackfillError {
    History(HistoryUnavailable),
    Store(StoreError),
}

impl From<StoreError> for BackfillError {
    fn from(error: StoreError) -> Self {
        Self::Store(error)
    }
}

/// What a room's preview waits for next.
enum Wanted {
    Nothing,
    Original(OwnedEventId),
    History { gap: ChunkRow, token: String },
}

fn wanted(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<Wanted, StoreError> {
    let Some(room) = tx.room(room_id)? else {
        return Ok(Wanted::Nothing);
    };
    if room.preview_status != PreviewStatus::NeedsBackfill {
        return Ok(Wanted::Nothing);
    }
    if let Some(original) = preview::awaited_original(&room) {
        return Ok(Wanted::Original(original));
    }
    let Some(gap) = event_log::oldest_gap(tx, room_id)? else {
        return Ok(Wanted::Nothing);
    };
    Ok(match gap.gap_token.clone() {
        Some(token) => Wanted::History { gap, token },
        None => Wanted::Nothing,
    })
}

/// The server may answer with whatever it likes, so only an event with the ID
/// asked for counts as having been found.
async fn fetch_original(
    model: &RoomsModel,
    history: &impl RoomHistory,
    room_id: &RoomId,
    target: OwnedEventId,
) -> Result<FoundInHistory, BackfillError> {
    let found = history
        .event(room_id, &target)
        .await
        .map_err(BackfillError::History)?
        .and_then(|raw| event_log::stored_event(room_id, &raw))
        .filter(|event| event.event_id == target);
    let was_found = found.is_some();
    let write_room = room_id.to_owned();
    let missing = target.clone();
    let own_user = model.user_id.clone();
    let copy_was_redacted = model
        .write_and_publish(room_id.to_owned(), move |tx| match found {
            Some(event) => event_log::store_unplaced(tx, &event, &own_user),
            None => preview::note_original_unavailable(tx, &write_room, &missing).map(|()| false),
        })
        .await?;
    let mut found_in_history = FoundInHistory::default();
    if was_found {
        found_in_history.stored.push(target.clone());
    }
    if copy_was_redacted {
        found_in_history.redacted.push(target);
    }
    Ok(found_in_history)
}

async fn backfill_room(
    model: &RoomsModel,
    history: &impl RoomHistory,
    sink: &impl BackfillSink,
    room_id: &RoomId,
) -> Result<(), BackfillError> {
    loop {
        let turn = model.gap_turn(room_id).await;
        let owned_room_id = room_id.to_owned();
        let next = model
            .store()
            .read(move |tx| wanted(tx, &owned_room_id))
            .await?;
        let found = match next {
            Wanted::Nothing => return Ok(()),
            Wanted::Original(target) => {
                drop(turn);
                fetch_original(model, history, room_id, target).await?
            }
            Wanted::History { gap, token } => {
                let page = history
                    .page(room_id, &token, PAGE_SIZE)
                    .await
                    .map_err(BackfillError::History)?;
                let own_user = model.user_id.clone();
                let filled = model
                    .write_and_publish(room_id.to_owned(), move |tx| {
                        event_log::fill_gap(tx, &gap, &page.events, page.end.as_deref(), &own_user)
                    })
                    .await?;
                drop(turn);
                FoundInHistory {
                    redacted: filled.redacted,
                    stored: filled.placed,
                }
            }
        };
        sink.take(room_id, found).await;
    }
}

type Running<'a> = Pin<Box<dyn Future<Output = OwnedRoomId> + Send + 'a>>;

/// Works through rooms as they come up, a few at a time. Each room goes on
/// until its preview is settled or the server fails it, and none waits for
/// another to finish before it shows.
pub struct Backfills<'a, H, S> {
    model: &'a RoomsModel,
    history: &'a H,
    sink: &'a S,
    running: FuturesUnordered<Running<'a>>,
    busy: BTreeSet<OwnedRoomId>,
    /// Came up again while busy, maybe too late for the walk to see it.
    again: BTreeSet<OwnedRoomId>,
    waiting: VecDeque<OwnedRoomId>,
}

impl<'a, H: RoomHistory, S: BackfillSink> Backfills<'a, H, S> {
    pub fn new(model: &'a RoomsModel, history: &'a H, sink: &'a S) -> Self {
        Self {
            model,
            history,
            sink,
            running: FuturesUnordered::new(),
            busy: BTreeSet::new(),
            again: BTreeSet::new(),
            waiting: VecDeque::new(),
        }
    }

    pub fn is_busy(&self) -> bool {
        !self.running.is_empty()
    }

    pub fn want(&mut self, rooms: Vec<OwnedRoomId>) {
        for room_id in rooms {
            if self.busy.contains(&room_id) {
                self.again.insert(room_id);
            } else if !self.waiting.contains(&room_id) {
                self.waiting.push_back(room_id);
            }
        }
        self.start_waiting();
    }

    /// Never returns when nothing is running, which
    /// [`Self::is_busy`] tells.
    pub async fn next_finished(&mut self) {
        let Some(room_id) = self.running.next().await else {
            return;
        };
        self.busy.remove(&room_id);
        if self.again.remove(&room_id) {
            self.waiting.push_back(room_id);
        }
        self.start_waiting();
    }

    fn start_waiting(&mut self) {
        while self.running.len() < CONCURRENT_BACKFILLS {
            let Some(room_id) = self.waiting.pop_front() else {
                return;
            };
            self.busy.insert(room_id.clone());
            let (model, history, sink) = (self.model, self.history, self.sink);
            self.running.push(Box::pin(async move {
                if let Err(BackfillError::Store(error)) =
                    backfill_room(model, history, sink, &room_id).await
                {
                    eprintln!("meteor: settling the preview of {room_id} failed: {error}");
                }
                room_id
            }));
        }
    }
}

/// Works through the rooms and tells how that went.
#[cfg(test)]
pub async fn backfill_previews(
    model: &RoomsModel,
    history: &impl RoomHistory,
    rooms: Vec<OwnedRoomId>,
) -> Backfilled {
    #[derive(Default)]
    struct Collected(std::sync::Mutex<BTreeMap<OwnedRoomId, Vec<OwnedEventId>>>);
    impl BackfillSink for Collected {
        async fn take(&self, room_id: &RoomId, found: FoundInHistory) {
            if !found.redacted.is_empty()
                && let Ok(mut redacted) = self.0.lock()
            {
                redacted
                    .entry(room_id.to_owned())
                    .or_default()
                    .extend(found.redacted);
            }
        }
    }
    let collected = Collected::default();
    let mut failed = BTreeSet::new();
    for room_id in rooms {
        if backfill_room(model, history, &collected, &room_id)
            .await
            .is_err()
        {
            failed.insert(room_id);
        }
    }
    Backfilled {
        failed,
        redacted: collected.0.into_inner().unwrap_or_default(),
    }
}
