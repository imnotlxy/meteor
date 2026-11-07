//! Settles previews the stored events can't: a room with nothing to show in
//! what is stored while older history exists, or whose latest event edits a
//! message that is not stored. The original of an edit is asked for by its ID,
//! which then has the same checks to pass as any other. Otherwise one walk
//! back through `/messages` finds a message or the start of the room, and
//! that is the end of it. Rooms that failed are for the caller to pass again,
//! when sync next recovers.

use super::{RoomsModel, event_log, preview};
use futures_util::{StreamExt, stream};
use meteor_store::{ChunkRow, PreviewStatus, ReadTx, StoreError};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId, events::AnySyncTimelineEvent, serde::Raw};
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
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
#[derive(Debug, Default)]
pub struct Backfilled {
    /// Rooms that are still to do.
    pub failed: BTreeSet<OwnedRoomId>,
    /// Stored events whose copies in the history showed them redacted, for
    /// the timelines showing them.
    pub redacted: BTreeMap<OwnedRoomId, Vec<OwnedEventId>>,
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
    redacted: &mut Vec<OwnedEventId>,
) -> Result<(), BackfillError> {
    let found = history
        .event(room_id, &target)
        .await
        .map_err(BackfillError::History)?
        .and_then(|raw| event_log::stored_event(room_id, &raw))
        .filter(|event| event.event_id == target);
    let write_room = room_id.to_owned();
    let own_user = model.user_id.clone();
    let copy_was_redacted = model
        .write_and_publish(room_id.to_owned(), move |tx| match found {
            Some(event) => event_log::store_unplaced(tx, &event, &own_user),
            None => preview::note_original_unavailable(tx, &write_room).map(|()| false),
        })
        .await?;
    if copy_was_redacted {
        redacted.push(target);
    }
    Ok(())
}

async fn backfill_room(
    model: &RoomsModel,
    history: &impl RoomHistory,
    room_id: &RoomId,
    redacted: &mut Vec<OwnedEventId>,
) -> Result<(), BackfillError> {
    loop {
        let turn = model.gap_turn(room_id).await;
        let owned_room_id = room_id.to_owned();
        let next = model
            .store()
            .read(move |tx| wanted(tx, &owned_room_id))
            .await?;
        match next {
            Wanted::Nothing => return Ok(()),
            Wanted::Original(target) => {
                drop(turn);
                fetch_original(model, history, room_id, target, redacted).await?;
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
                redacted.extend(filled.redacted);
            }
        }
    }
}

/// Works through the rooms.
pub async fn backfill_previews(
    model: &RoomsModel,
    history: &impl RoomHistory,
    rooms: Vec<OwnedRoomId>,
) -> Backfilled {
    stream::iter(rooms)
        .map(|room_id| async move {
            let mut redacted = Vec::new();
            let result = backfill_room(model, history, &room_id, &mut redacted).await;
            (room_id, result, redacted)
        })
        .buffer_unordered(CONCURRENT_BACKFILLS)
        .fold(
            Backfilled::default(),
            |mut outcome, (room_id, result, redacted)| async move {
                if !redacted.is_empty() {
                    outcome.redacted.insert(room_id.clone(), redacted);
                }
                if result.is_err() {
                    outcome.failed.insert(room_id);
                }
                outcome
            },
        )
        .await
}
