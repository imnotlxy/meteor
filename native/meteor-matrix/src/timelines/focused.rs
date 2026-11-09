//! Timelines around one event: fetched with a single `/context`, however old
//! the event, and paged by tokens rather than from the stored chain.

use super::{
    Paging, Timelines, lock,
    pagination::{Page, ids_of, store_error},
    target::TimelineTarget,
};
use crate::crypto::KeyRequest;
use crate::rooms::event_log;
use meteor_dto::{ErrorCode, HubError, HubResult};
use meteor_net::NetError;
use ruma::{
    EventId, OwnedEventId, RoomId,
    api::Direction,
    api::client::context::get_context,
    api::client::relations::get_relating_events_with_rel_type,
    api::client::room::get_room_event,
    events::{AnySyncTimelineEvent, relation::RelationType},
    serde::Raw,
};

/// As many events as Dart gets on each side of the event.
const FOCUSED_TIMELINE_CONTEXT_EVENTS: u32 = 20;

/// What Dart needs to find the timeline it opened.
pub struct FocusedOpening {
    /// The thread the event turned out to sit in: its timeline is under the
    /// thread's key, as the main view doesn't show the event.
    pub thread_root: Option<OwnedEventId>,
}

impl Timelines {
    pub(super) async fn store_events(
        &self,
        room_id: &RoomId,
        events: &[Raw<AnySyncTimelineEvent>],
    ) -> HubResult<()> {
        self.store_events_for(room_id, events, KeyRequest::History)
            .await
    }

    /// Stores an event fetched by its ID, unplaced, for those who read it
    /// from the store: it is decrypted, or its key asked for and the event
    /// decrypted once that comes, as any other.
    pub(crate) async fn store_fetched(
        &self,
        room_id: &RoomId,
        event: Raw<AnySyncTimelineEvent>,
    ) -> HubResult<()> {
        self.store_events(room_id, &[event]).await
    }

    async fn store_events_for(
        &self,
        room_id: &RoomId,
        events: &[Raw<AnySyncTimelineEvent>],
        request: KeyRequest,
    ) -> HubResult<()> {
        let redacted = self.store_unplaced(room_id, events).await?;
        self.decrypt_page(room_id, events, request).await;
        self.note_page(room_id, events, &redacted);
        if !redacted.is_empty() {
            self.show_rewritten(room_id, redacted).await;
        }
        Ok(())
    }

    /// Stores a page that only the index wants, which hears of it from its
    /// caller: nothing that shows changes, and history is no reason to look
    /// at the room list again.
    pub(super) async fn store_history(
        &self,
        room_id: &RoomId,
        events: &[Raw<AnySyncTimelineEvent>],
    ) -> HubResult<()> {
        let redacted = self.store_unplaced(room_id, events).await?;
        let ids = super::pagination::ids_of(room_id, events);
        self.decrypt_history_page(room_id, ids).await;
        if !redacted.is_empty() {
            self.show_rewritten(room_id, redacted).await;
        }
        Ok(())
    }

    async fn store_unplaced(
        &self,
        room_id: &RoomId,
        events: &[Raw<AnySyncTimelineEvent>],
    ) -> HubResult<Vec<OwnedEventId>> {
        let stored: Vec<_> = events
            .iter()
            .filter_map(|raw| event_log::stored_event(room_id, raw))
            .collect();
        let own_user = self.inner.own_user_id.clone();
        self.inner
            .store
            .write_replayable(move |tx| {
                let mut redacted = Vec::new();
                for event in &stored {
                    if event_log::store_unplaced(tx, event, &own_user)? {
                        redacted.push(event.event_id.clone());
                    }
                }
                Ok(redacted)
            })
            .await
            .map_err(store_error)
    }

    /// Fetches an event the store doesn't hold. Not getting it is no failure
    /// for those who merely hoped to show it.
    pub(super) async fn fetch_event_if_missing(&self, room_id: &RoomId, event_id: &EventId) {
        let (owned_room, owned_event) = (room_id.to_owned(), event_id.to_owned());
        let stored = self
            .inner
            .store
            .read(move |tx| tx.event(&owned_room, &owned_event))
            .await;
        if matches!(stored, Ok(Some(_))) {
            return;
        }
        if let Err(error) = self.fetch_event(room_id, event_id).await {
            eprintln!("meteor: fetching an event failed: {}", error.message);
        }
    }

    pub(super) async fn fetch_event(&self, room_id: &RoomId, event_id: &EventId) -> HubResult<()> {
        let event = self
            .request_event(room_id, event_id)
            .await
            .map_err(|error| error.to_hub("Failed to load the event"))?;
        self.store_events(room_id, &[event]).await
    }

    pub(super) async fn request_event(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Raw<AnySyncTimelineEvent>, NetError> {
        let request = get_room_event::v3::Request::new(room_id.to_owned(), event_id.to_owned());
        let response = self.inner.net.send(request).await?;
        Ok(response.event.cast_unchecked())
    }

    /// Loads the timeline around the event.
    pub async fn open_focused(&self, target: &TimelineTarget) -> HubResult<FocusedOpening> {
        let room_id = target.room_id.clone();
        let Some(focused) = target.focused.clone() else {
            return Err(HubError::invalid("No event to focus on"));
        };
        let mut request = get_context::v3::Request::new(room_id.clone(), focused.clone());
        request.limit = FOCUSED_TIMELINE_CONTEXT_EVENTS.into();
        let response = self
            .inner
            .net
            .send(request)
            .await
            .map_err(|error| error.to_hub("Failed to load the event's surroundings"))?;
        let Some(event) = response.event else {
            return Err(HubError::new(
                ErrorCode::Unknown,
                "The server sent no event",
            ));
        };
        let mut newest_first: Vec<Raw<AnySyncTimelineEvent>> = response
            .events_after
            .into_iter()
            .rev()
            .map(Raw::cast_unchecked)
            .collect();
        newest_first.push(event.cast_unchecked());
        newest_first.extend(response.events_before.into_iter().map(Raw::cast_unchecked));
        self.store_events_for(&room_id, &newest_first, KeyRequest::RoomOpened)
            .await?;

        let wanted_room = room_id.clone();
        let wanted_event = focused.clone();
        let thread_root = self
            .inner
            .store
            .read(move |tx| {
                Ok(tx
                    .event(&wanted_room, &wanted_event)?
                    .and_then(|event| event.thread_root))
            })
            .await
            .map_err(store_error)?;

        let rehomed = TimelineTarget {
            thread_root: target.thread_root.clone().or_else(|| thread_root.clone()),
            ..target.clone()
        };
        let key = rehomed.key();
        *self.paging_of(&key).paging.lock().await = Paging {
            before: response.start,
            after: response.end,
            ..Paging::default()
        };
        let ids = self
            .in_view(&rehomed, ids_of(&room_id, &newest_first))
            .await?;
        let opened = rehomed.clone();
        self.with_core(&room_id, move |core, tx, sink| {
            core.open_focused(tx, opened, ids, sink)
        })
        .await?;
        Ok(FocusedOpening {
            thread_root: rehomed.thread_root.filter(|_| target.thread_root.is_none()),
        })
    }

    /// Of `ids`, what a thread's timeline shows: only the thread. A main view
    /// keeps everything, and hides what is in threads.
    async fn in_view(
        &self,
        target: &TimelineTarget,
        ids: Vec<OwnedEventId>,
    ) -> HubResult<Vec<OwnedEventId>> {
        let Some(root) = target.thread_root.clone() else {
            return Ok(ids);
        };
        let room_id = target.room_id.clone();
        self.inner
            .store
            .read(move |tx| {
                let mut kept = Vec::with_capacity(ids.len());
                for id in ids {
                    let event = tx.event(&room_id, &id)?;
                    if id == root
                        || event.is_some_and(|event| event.thread_root.as_ref() == Some(&root))
                    {
                        kept.push(id);
                    }
                }
                Ok(kept)
            })
            .await
            .map_err(store_error)
    }

    /// Goes on from a token of a focused timeline. Returns whether that end
    /// is reached.
    pub(super) async fn page_focused(
        &self,
        target: &TimelineTarget,
        paging: &mut Paging,
        limit: usize,
        direction: Direction,
    ) -> HubResult<bool> {
        let forwards = matches!(direction, Direction::Forward);
        let token = if forwards {
            paging.after.clone()
        } else {
            paging.before.clone()
        };
        let Some(token) = token else {
            return Ok(true);
        };
        let asked = u32::try_from(limit).unwrap_or(u32::MAX);
        let Page { events, end } = self
            .messages(&target.room_id, Some(&token), direction, asked)
            .await?;
        self.store_events(&target.room_id, &events).await?;
        let reached = end.is_none();
        if forwards {
            paging.after = end;
            paging.reached_end = reached;
        } else {
            paging.before = end;
            paging.reached_start = reached;
        }
        let ids = self
            .in_view(target, ids_of(&target.room_id, &events))
            .await?;
        let key = target.key();
        self.with_core(&target.room_id, move |core, tx, sink| {
            core.extend_view(tx, &key, ids, forwards, sink)
        })
        .await?;
        Ok(reached)
    }

    /// Goes further back in a thread, through `/relations`.
    pub(super) async fn page_thread(
        &self,
        target: &TimelineTarget,
        paging: &mut Paging,
        limit: usize,
    ) -> HubResult<bool> {
        let Some(root) = target.thread_root.clone() else {
            return Ok(true);
        };
        if paging.reached_start {
            return Ok(true);
        }
        let mut request = get_relating_events_with_rel_type::v1::Request::new(
            target.room_id.clone(),
            root,
            RelationType::Thread,
        );
        request.from = paging.before.clone();
        request.dir = Direction::Backward;
        request.limit = Some(u32::try_from(limit).unwrap_or(u32::MAX).into());
        let response = self
            .inner
            .net
            .send(request)
            .await
            .map_err(|error| error.to_hub("Failed to load the thread"))?;
        let events: Vec<_> = response
            .chunk
            .into_iter()
            .map(Raw::cast_unchecked)
            .collect();
        self.store_events(&target.room_id, &events).await?;
        paging.before = response.next_batch;
        paging.reached_start = paging.before.is_none();
        let key = target.key();
        self.with_core(&target.room_id, move |core, tx, sink| {
            core.reload_thread(tx, &key, sink)
        })
        .await?;
        Ok(paging.reached_start)
    }

    /// Goes forward in a focused timeline. A live one has nothing to fetch.
    pub async fn load_next(&self, target: &TimelineTarget, limit: u32) -> HubResult<bool> {
        if target.focused.is_none() {
            return Ok(true);
        }
        let limit = usize::try_from(limit).unwrap_or(100).clamp(1, 100);
        self.with_paging(&target.key(), async |paging| {
            self.page_focused(target, paging, limit, Direction::Forward)
                .await
        })
        .await
    }

    /// Fetches the message a reply of an open timeline quotes. Returns whether
    /// the timeline holds the reply.
    pub async fn fetch_reply_details(
        &self,
        target: &TimelineTarget,
        event_id: &EventId,
    ) -> HubResult<bool> {
        let key = target.key();
        let reply = event_id.to_owned();
        let core = self.core_of(&target.room_id);
        let quoted = {
            let core = lock(&core);
            if !core.holds_reply(&key, &reply) {
                return Ok(false);
            }
            core.item(&reply)
                .and_then(|item| item.reply_to)
                .and_then(|quoted| EventId::parse(quoted).ok())
        };
        let Some(quoted) = quoted else {
            return Ok(true);
        };
        let pending = quoted.clone();
        self.with_core(&target.room_id, move |core, tx, sink| {
            core.set_reply_fetch(tx, &pending, Some(super::room::ReplyFetch::Pending), sink)
        })
        .await?;
        let fetched = self.fetch_event(&target.room_id, &quoted).await;
        let outcome = fetched.is_err().then_some(super::room::ReplyFetch::Failed);
        self.with_core(&target.room_id, move |core, tx, sink| {
            core.set_reply_fetch(tx, &quoted, outcome, sink)
        })
        .await?;
        Ok(true)
    }
}
