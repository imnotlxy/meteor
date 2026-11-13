//! Reading the room's history out of the store's chunk chain, and loading
//! what it doesn't hold from the server, a gap at a time.

use super::{Timelines, room::Revealed, target::TimelineTarget};
use crate::crypto::KeyRequest;
use crate::rooms::event_log;
use crate::search::BackfillSeat;
use meteor_dto::{HubError, HubResult, SyncState};
use meteor_net::NetError;
use meteor_store::{ChunkRow, ReadTx, StoreError, StoredEvent};
use ruma::{
    EventId, OwnedEventId, RoomId,
    api::{Direction, client::message::get_message_events},
    events::AnySyncTimelineEvent,
    serde::Raw,
};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;

/// The most a page asks for, whatever Dart wants.
const MAX_PAGE_EVENTS: usize = 100;
/// Pages to close a gap in the middle of a timeline with, which no one waits
/// for page by page.
pub(super) const CARRIED_HISTORY_BATCH: u32 = 100;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) enum OlderEnd {
    /// There is more right behind.
    #[default]
    Limit,
    /// History goes on at the server. `None` when nothing is stored at all.
    Gap(Option<ChunkRow>),
    /// There is nothing older.
    Start,
}

/// Events from the stored past, newest first.
pub(super) struct Older {
    pub(super) events: Vec<StoredEvent>,
    pub(super) end: OlderEnd,
}

/// Reads up to `limit` events older than `before`, or the newest ones. Stops
/// at a gap, since what lies beyond it isn't connected to what the view shows.
/// Imported history stays in view across the gap behind it, which closes by
/// itself, see [`Timelines::bridge_old_history`].
pub(super) fn read_older(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    before: Option<&EventId>,
    limit: usize,
) -> Result<Older, StoreError> {
    let position = before
        .map(|event_id| tx.event_position(room_id, event_id))
        .transpose()?
        .flatten();
    let (mut chunk, mut cursor) = match position {
        Some(position) => (
            tx.chunk(room_id, position.chunk_id)?,
            Some(position.position),
        ),
        None => (tx.last_chunk(room_id)?, None),
    };
    let mut events = Vec::new();
    if chunk.is_none() {
        return Ok(Older {
            events,
            end: OlderEnd::Gap(None),
        });
    }
    while let Some(row) = chunk {
        if row.gap_token.is_some() && !tx.is_old_history_gap(&row)? {
            return Ok(Older {
                events,
                end: OlderEnd::Gap(Some(row)),
            });
        }
        let wanted = limit - events.len();
        let page = tx.chunk_events_newest_first(
            room_id,
            row.chunk_id,
            cursor,
            u32::try_from(wanted).unwrap_or(u32::MAX),
        )?;
        cursor = page.last().map(|(position, _)| *position).or(cursor);
        let is_last_page = page.len() < wanted;
        events.extend(page.into_iter().map(|(_, event)| event));
        if events.len() == limit {
            return Ok(Older {
                events,
                end: OlderEnd::Limit,
            });
        }
        chunk = match (is_last_page, row.prev) {
            (false, _) => Some(row),
            (true, Some(prev)) => {
                cursor = None;
                tx.chunk(room_id, prev)?
            }
            (true, None) => None,
        };
    }
    Ok(Older {
        events,
        end: OlderEnd::Start,
    })
}

/// Everything stored from `oldest` on, gaps or not, oldest first.
pub(super) fn window_after(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    oldest: &EventId,
) -> Result<Vec<StoredEvent>, StoreError> {
    let mut events = Vec::new();
    let mut chunk = tx.last_chunk(room_id)?;
    let reached = tx.event_position(room_id, oldest)?;
    while let Some(row) = chunk {
        let mut page = tx.chunk_events_newest_first(room_id, row.chunk_id, None, u32::MAX)?;
        if reached.is_some_and(|position| position.chunk_id == row.chunk_id) {
            page.retain(|(_, event)| {
                reached.is_some_and(|reached| {
                    tx.event_position(room_id, &event.event_id)
                        .ok()
                        .flatten()
                        .is_some_and(|position| position.position >= reached.position)
                })
            });
            events.extend(page.into_iter().map(|(_, event)| event));
            break;
        }
        events.extend(page.into_iter().map(|(_, event)| event));
        chunk = match row.prev {
            Some(prev) => tx.chunk(room_id, prev)?,
            None => None,
        };
    }
    events.reverse();
    Ok(events)
}

/// The newest gap within the range from `oldest` on that takes a view to
/// close.
fn newest_gap_after(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    oldest: &EventId,
) -> Result<Option<ChunkRow>, StoreError> {
    let Some(reached) = tx.event_position(room_id, oldest)? else {
        return Ok(None);
    };
    let mut chunk = tx.last_chunk(room_id)?;
    while let Some(row) = chunk {
        if row.chunk_id == reached.chunk_id {
            return Ok(None);
        }
        if row.gap_token.is_some() && !tx.is_old_history_gap(&row)? {
            return Ok(Some(row));
        }
        chunk = match row.prev {
            Some(prev) => tx.chunk(room_id, prev)?,
            None => None,
        };
    }
    Ok(None)
}

/// A page of `/messages`, newest first when going back.
pub(super) struct Page {
    pub(super) events: Vec<Raw<AnySyncTimelineEvent>>,
    pub(super) end: Option<String>,
}

impl Timelines {
    pub(super) async fn messages(
        &self,
        room_id: &RoomId,
        from: Option<&str>,
        direction: Direction,
        limit: u32,
    ) -> HubResult<Page> {
        self.messages_answer(room_id, from, direction, limit)
            .await
            .map_err(|error| error.to_hub("Failed to load messages"))
    }

    pub(super) async fn messages_answer(
        &self,
        room_id: &RoomId,
        from: Option<&str>,
        direction: Direction,
        limit: u32,
    ) -> Result<Page, NetError> {
        let mut request = match direction {
            Direction::Backward => get_message_events::v3::Request::backward(room_id.to_owned()),
            Direction::Forward => get_message_events::v3::Request::forward(room_id.to_owned()),
        };
        request.from = from.map(str::to_owned);
        request.limit = limit.into();
        let response = self.inner.net.send(request).await?;
        // A server that has nothing further answers with where it started.
        let end = response.end.filter(|end| Some(end.as_str()) != from);
        Ok(Page {
            events: response
                .chunk
                .into_iter()
                .map(Raw::cast_unchecked)
                .collect(),
            end,
        })
    }

    /// Fetches the page behind `gap` into the chain. Whoever went first may
    /// have closed it by the time it is this one's turn, and sync may change
    /// what is around it during the request: the page is then left unused,
    /// and those going on read the chain anew.
    pub(super) async fn fill(
        &self,
        room_id: &RoomId,
        gap: Option<ChunkRow>,
        limit: u32,
    ) -> HubResult<()> {
        let turn = self.inner.rooms.gap_turn(room_id).await;
        let (read_room, read_gap) = (room_id.to_owned(), gap.clone());
        let stands = self
            .inner
            .store
            .read(move |tx| event_log::gap_stands(tx, &read_room, read_gap.as_ref()))
            .await
            .map_err(store_error)?;
        if !stands {
            return Ok(());
        }
        let from = gap.as_ref().and_then(|gap| gap.gap_token.clone());
        let from = from.filter(|token| !token.is_empty());
        let page = self
            .messages(room_id, from.as_deref(), Direction::Backward, limit)
            .await?;
        let owned_room = room_id.to_owned();
        let page_events = page.events.clone();
        let own_user = self.inner.own_user_id.clone();
        let filled = self
            .inner
            .store
            .write_replayable(move |tx| {
                let gap = match gap {
                    Some(gap) => gap,
                    None if event_log::gap_stands(tx, &owned_room, None)? => {
                        event_log::gap_of_empty_log(tx, &owned_room)?
                    }
                    None => return Ok(event_log::FilledGap::default()),
                };
                event_log::fill_gap(tx, &gap, &page_events, page.end.as_deref(), &own_user)
            })
            .await
            .map_err(store_error)?;
        drop(turn);
        self.decrypt_page(room_id, &page.events, KeyRequest::History)
            .await;
        self.note_page(room_id, &page.events, &filled.redacted);
        if !filled.redacted.is_empty() {
            self.show_rewritten(room_id, filled.redacted).await;
        }
        Ok(())
    }

    /// Tells the index of a stored page: `redacted` are the events of the
    /// store that its copies showed to be redacted.
    pub(super) fn note_page(
        &self,
        room_id: &RoomId,
        events: &[Raw<AnySyncTimelineEvent>],
        redacted: &[OwnedEventId],
    ) {
        let inbox = &self.inner.search_inbox;
        inbox.note_events(room_id, ids_of(room_id, events));
        inbox.note_events(room_id, redacted.iter().cloned());
        self.inner
            .call_log
            .rooms_changed(std::collections::BTreeSet::from([room_id.to_owned()]));
    }

    /// Goes back further in a timeline. Returns whether its start is reached.
    pub async fn load_previous(&self, target: &TimelineTarget, limit: u32) -> HubResult<bool> {
        let _foreground = self.foreground_work();
        let limit = usize::try_from(limit)
            .unwrap_or(MAX_PAGE_EVENTS)
            .clamp(1, MAX_PAGE_EVENTS);
        self.with_paging(&target.key(), async |paging| {
            if target.focused.is_some() {
                self.page_focused(target, paging, limit, Direction::Backward)
                    .await
            } else if target.thread_root.is_some() {
                self.page_thread(target, paging, limit).await
            } else {
                self.page_live(target, limit).await
            }
        })
        .await
    }

    async fn page_live(&self, target: &TimelineTarget, limit: usize) -> HubResult<bool> {
        self.close_gaps_of(target).await?;
        // A page of what doesn't show, such as reactions alone, is no reason
        // for the user to find nothing happened.
        loop {
            let revealed = self.reveal(target, limit).await?;
            if revealed.any_shows {
                return Ok(revealed.end == OlderEnd::Start);
            }
            match revealed.end {
                OlderEnd::Start => return Ok(true),
                OlderEnd::Limit => return Ok(false),
                OlderEnd::Gap(gap) => {
                    let room_id = target.room_id.clone();
                    let asked = u32::try_from(limit).unwrap_or(u32::MAX);
                    self.fill(&room_id, gap, asked).await?;
                }
            }
        }
    }

    pub(super) async fn reveal(
        &self,
        target: &TimelineTarget,
        limit: usize,
    ) -> HubResult<Revealed> {
        let key = target.key();
        let revealed = self
            .with_core(&target.room_id, move |core, tx, sink| {
                core.reveal_older(tx, &key, limit, sink)
            })
            .await?;
        self.inner.security.request_room_keys(
            &target.room_id,
            &revealed.lacking,
            KeyRequest::History,
        );
        Ok(revealed)
    }

    /// Closes the gaps within a live main timeline's range: what a limited
    /// sync response left between what it shows and what came after. Dart
    /// hears how that went by itself.
    pub(super) async fn close_gaps_of(&self, target: &TimelineTarget) -> HubResult<()> {
        let key = target.key();
        loop {
            let room_id = target.room_id.clone();
            let gap_key = key.clone();
            let gap = self
                .with_core(&target.room_id, move |core, tx, _| {
                    let oldest = core
                        .views
                        .get(&gap_key)
                        .and_then(|entry| entry.view.oldest_event().cloned());
                    match oldest {
                        Some(oldest) => newest_gap_after(tx, &room_id, &oldest),
                        None => Ok(None),
                    }
                })
                .await?;
            let Some(gap) = gap else {
                return Ok(());
            };
            self.fill(&target.room_id, Some(gap), CARRIED_HISTORY_BATCH)
                .await?;
            let reload_key = key.clone();
            self.with_core(&target.room_id, move |core, tx, sink| {
                core.reload_window(tx, &reload_key, None, sink)
            })
            .await?;
        }
    }

    /// Connects imported history to what came after it, page by page until
    /// the two meet or the room's start is reached, whoever is looking.
    pub(crate) async fn bridge_old_history(
        &self,
        seat: &BackfillSeat,
        sync_states: &watch::Receiver<SyncState>,
    ) -> HubResult<()> {
        let rooms = self
            .inner
            .store
            .read(|tx| tx.rooms_with_old_history_gap())
            .await
            .map_err(store_error)?;
        let mut outcome = Ok(());
        for room_id in rooms {
            let bridged = self.bridge_room(&room_id, seat, sync_states.clone()).await;
            outcome = outcome.and(bridged);
        }
        seat.wants_no_turns();
        outcome
    }

    async fn bridge_room(
        &self,
        room_id: &RoomId,
        seat: &BackfillSeat,
        mut sync_states: watch::Receiver<SyncState>,
    ) -> HubResult<()> {
        loop {
            // Waiting in line would hold up those that can go on.
            seat.wants_no_turns();
            if sync_states
                .wait_for(|state| *state == SyncState::Idle)
                .await
                .is_err()
            {
                return Ok(());
            }
            seat.wants_turns();
            let turn = seat.turn().await;
            if *sync_states.borrow() != SyncState::Idle {
                continue;
            }
            let read_room = room_id.to_owned();
            let gap = self
                .inner
                .store
                .read(move |tx| tx.old_history_gap(&read_room))
                .await
                .map_err(store_error)?;
            let Some(gap) = gap else {
                break;
            };
            self.fill(room_id, Some(gap), CARRIED_HISTORY_BATCH).await?;
            drop(turn);
            self.reload_main_view(room_id).await?;
        }
        // The rest of the room's history is for the search index to look at
        // again, now that it can see all of the way down.
        self.inner.search_inbox.note_gap(room_id);
        self.inner
            .rooms
            .write_and_publish(room_id.to_owned(), |_| Ok(()))
            .await
            .map_err(store_error)
    }

    pub(super) async fn reload_main_view(&self, room_id: &RoomId) -> HubResult<()> {
        let Some(core) = self.existing_core(room_id) else {
            return Ok(());
        };
        let key = TimelineTarget::room(room_id).key();
        self.run_on(core, move |core, tx, sink| {
            core.reload_window(tx, &key, None, sink)
        })
        .await
        .map_err(store_error)
    }

    /// Closes what `close_gaps_of` closes on its own time, tries again with
    /// the next recovery of sync, and tells Dart.
    pub(super) fn close_gaps_in_background(&self, target: TimelineTarget) {
        let this = self.clone();
        let cancel: CancellationToken = self.inner.cancel.child_token();
        self.inner.tasks.spawn(async move {
            let mut recoveries = this.inner.sync.subscribe_to_recoveries();
            loop {
                let closed = tokio::select! {
                    closed = this.close_gaps_of(&target) => closed,
                    () = cancel.cancelled() => return,
                };
                this.note_gap(&target, closed.is_ok());
                if closed.is_ok() {
                    return;
                }
                tokio::select! {
                    recovered = recoveries.changed() => if recovered.is_err() { return },
                    () = cancel.cancelled() => return,
                }
            }
        });
    }
}

pub(super) fn store_error(error: StoreError) -> HubError {
    HubError::new(meteor_dto::ErrorCode::Unknown, error.to_string())
}

/// What a page of history holds that is new, by id.
pub(super) fn ids_of(room_id: &RoomId, events: &[Raw<AnySyncTimelineEvent>]) -> Vec<OwnedEventId> {
    events
        .iter()
        .filter_map(|raw| event_log::stored_event(room_id, raw))
        .map(|event| event.event_id)
        .collect()
}
