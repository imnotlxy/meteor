//! What the search index is built from: the account's store as the timelines
//! keep it, and pages of history that go straight there.

use super::Timelines;
use crate::rooms::event_log::{
    effective_raw, effective_type, is_undecrypted, place_history_page, redaction_target,
};
use crate::rooms::{RoomRules, is_known_encrypted};
use crate::search::{
    ChunkContent, EncryptedRoom, EventEffect, IndexSource, MessageState, SourceChunk, SourceError,
    SourceEvent, SourcePage,
};
use async_trait::async_trait;
use meteor_store::{ChunkRow, ReadTx, StoreError, StoredEvent};
use meteor_timeline::project::search_result_to_chat_message;
use ruma::{
    OwnedEventId, RoomId, UserId,
    api::Direction,
    events::{
        AnySyncTimelineEvent, TimelineEventType, relation::RelationType,
        room::member::MembershipState,
    },
    serde::Raw,
};
use serde_json::Value;
use std::collections::HashSet;

pub(super) fn effect_of(event: &StoredEvent) -> EventEffect {
    // What a redacted copy says of itself no longer holds.
    if event.redacted {
        return EventEffect::Redacts(event.event_id.clone());
    }
    if is_undecrypted(event) {
        return EventEffect::Undecrypted;
    }
    if let Some(target) = redaction_target(event) {
        return EventEffect::Redacts(target);
    }
    if effective_type(event) != TimelineEventType::RoomMessage {
        return EventEffect::None;
    }
    match (&event.rel_type, &event.relates_to) {
        (Some(RelationType::Replacement), Some(target)) => EventEffect::Replaces(target.clone()),
        _ => EventEffect::Message,
    }
}

fn source_event(event: &StoredEvent) -> SourceEvent {
    SourceEvent {
        event_id: event.event_id.clone(),
        effect: effect_of(event),
    }
}

fn source_chunk(tx: &ReadTx<'_>, row: ChunkRow) -> Result<SourceChunk, StoreError> {
    let content = match row.gap_token.clone() {
        Some(_) if tx.is_old_history_gap(&row)? => ChunkContent::BridgedGap,
        Some(token) => ChunkContent::Gap(token),
        None => {
            let page = tx.chunk_events_newest_first(&row.room_id, row.chunk_id, None, u32::MAX)?;
            ChunkContent::Events(
                page.iter()
                    .rev()
                    .map(|(_, event)| source_event(event))
                    .collect(),
            )
        }
    };
    Ok(SourceChunk {
        id: row.chunk_id.cast_unsigned(),
        content,
    })
}

/// `message` with the content of `edit`, as if it had been sent that way.
fn with_edit(
    message: &StoredEvent,
    edit: Option<&StoredEvent>,
) -> Option<Raw<AnySyncTimelineEvent>> {
    let original = effective_raw(message);
    let Some(edit) = edit else {
        return Some(original.clone());
    };
    let new_content = effective_raw(edit)
        .get_field::<Value>("content")
        .ok()??
        .get("m.new_content")?
        .clone();
    let mut event: Value = original.deserialize_as_unchecked().ok()?;
    *event.get_mut("content")? = new_content;
    Raw::from_json_string(event.to_string()).ok()
}

/// The edits of the message that stand, decrypted or not.
pub(super) fn standing_edits(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    message: &StoredEvent,
) -> Result<Vec<StoredEvent>, StoreError> {
    let mut edits = Vec::new();
    let related =
        tx.related_events(room_id, &message.event_id, Some(&RelationType::Replacement))?;
    for edit in related {
        if tx.event_stands(room_id, &edit.event_id)? {
            edits.push(edit);
        }
    }
    Ok(edits)
}

/// The message as it reads now, going by the same choice of edit as the
/// timeline's.
pub(super) fn latest_version(
    rules: &RoomRules,
    message: &StoredEvent,
    edits: &[StoredEvent],
) -> Option<Raw<AnySyncTimelineEvent>> {
    let readable = edits.iter().filter(|edit| !is_undecrypted(edit));
    with_edit(message, rules.latest_edit(message, readable))
}

fn message_state(
    tx: &ReadTx<'_>,
    rules: &RoomRules,
    own_user_id: &UserId,
    message: &StoredEvent,
) -> Result<MessageState, StoreError> {
    let room_id = &message.room_id;
    if message.redacted || !tx.event_stands(room_id, &message.event_id)? {
        return Ok(MessageState::Gone);
    }
    if is_undecrypted(message) {
        return Ok(MessageState::Undecrypted);
    }
    let edits = standing_edits(tx, room_id, message)?;
    let shown = latest_version(rules, message, &edits).and_then(|latest| {
        search_result_to_chat_message(&latest, String::new(), None, own_user_id)
    });
    let Some(shown) = shown else {
        return Ok(MessageState::Gone);
    };
    Ok(MessageState::Readable {
        timestamp: i64::from(message.ts.get()),
        texts: std::iter::once(shown.body)
            .chain(shown.content.file().map(|file| file.name.clone()))
            .collect(),
        edits: edits.iter().map(|edit| edit.event_id.to_string()).collect(),
    })
}

#[async_trait]
impl IndexSource for Timelines {
    async fn encrypted_rooms(&self) -> Result<Vec<EncryptedRoom>, SourceError> {
        Ok(self
            .inner
            .store
            .read(|tx| {
                let bridging: HashSet<_> = tx.rooms_with_old_history_gap()?.into_iter().collect();
                let mut encrypted = Vec::new();
                for room in tx.rooms()? {
                    if room.membership == MembershipState::Join
                        && is_known_encrypted(tx, &room.room_id)?
                    {
                        encrypted.push(EncryptedRoom {
                            is_bridging: bridging.contains(&room.room_id),
                            room_id: room.room_id,
                            recency: room.bump_stamp,
                        });
                    }
                }
                Ok(encrypted)
            })
            .await?)
    }

    async fn is_encrypted(&self, room_id: &RoomId) -> Result<bool, SourceError> {
        let wanted = room_id.to_owned();
        Ok(self
            .inner
            .store
            .read(move |tx| is_known_encrypted(tx, &wanted))
            .await?)
    }

    async fn newest_chunk(&self, room_id: &RoomId) -> Result<Option<SourceChunk>, SourceError> {
        let wanted = room_id.to_owned();
        Ok(self
            .inner
            .store
            .read(move |tx| {
                tx.last_chunk(&wanted)?
                    .map(|row| source_chunk(tx, row))
                    .transpose()
            })
            .await?)
    }

    async fn chunk_before(
        &self,
        room_id: &RoomId,
        chunk: u64,
    ) -> Result<Option<SourceChunk>, SourceError> {
        let wanted = room_id.to_owned();
        Ok(self
            .inner
            .store
            .read(move |tx| {
                let row = tx.chunk(&wanted, chunk.cast_signed())?;
                let previous = match row.and_then(|row| row.prev) {
                    Some(previous) => tx.chunk(&wanted, previous)?,
                    None => None,
                };
                previous.map(|row| source_chunk(tx, row)).transpose()
            })
            .await?)
    }

    async fn chunk_of(
        &self,
        room_id: &RoomId,
        event_id: OwnedEventId,
    ) -> Result<Option<u64>, SourceError> {
        let wanted = room_id.to_owned();
        Ok(self
            .inner
            .store
            .read(move |tx| {
                let position = tx.event_position(&wanted, &event_id)?;
                Ok(position.map(|position| position.chunk_id.cast_unsigned()))
            })
            .await?)
    }

    async fn any_in_order(
        &self,
        room_id: &RoomId,
        events: Vec<OwnedEventId>,
    ) -> Result<bool, SourceError> {
        let wanted = room_id.to_owned();
        Ok(self
            .inner
            .store
            .read(move |tx| {
                for event_id in &events {
                    if tx.event_position(&wanted, event_id)?.is_some() {
                        return Ok(true);
                    }
                }
                Ok(false)
            })
            .await?)
    }

    async fn events(
        &self,
        room_id: &RoomId,
        events: Vec<OwnedEventId>,
    ) -> Result<Vec<SourceEvent>, SourceError> {
        let wanted = room_id.to_owned();
        Ok(self
            .inner
            .store
            .read(move |tx| {
                let mut found = Vec::with_capacity(events.len());
                for event_id in &events {
                    found.extend(tx.event(&wanted, event_id)?.as_ref().map(source_event));
                }
                Ok(found)
            })
            .await?)
    }

    async fn messages(
        &self,
        room_id: &RoomId,
        messages: Vec<OwnedEventId>,
    ) -> Result<Vec<(OwnedEventId, MessageState)>, SourceError> {
        let wanted = room_id.to_owned();
        let rules = self.inner.rooms.rules();
        let own_user_id = self.inner.own_user_id.clone();
        Ok(self
            .inner
            .store
            .read(move |tx| {
                let mut states = Vec::with_capacity(messages.len());
                for event_id in messages {
                    if let Some(message) = tx.event(&wanted, &event_id)? {
                        let state = message_state(tx, &rules, &own_user_id, &message)?;
                        states.push((event_id, state));
                    }
                }
                Ok(states)
            })
            .await?)
    }

    /// Tried once, as what to do about a failure is the backfill's to tell:
    /// the turn it takes this in is for others too.
    async fn history_page(
        &self,
        room_id: &RoomId,
        from: Option<&str>,
        limit: u16,
    ) -> Result<SourcePage, SourceError> {
        let page = self
            .messages_answer(room_id, from, Direction::Backward, limit.into())
            .await?;
        self.store_history(room_id, &page.events)
            .await
            .map_err(|error| SourceError::Local(error.message))?;
        let placed = self
            .place_history(room_id, from, page.events.clone(), page.end.clone())
            .await?;
        let mut ids = super::pagination::ids_of(room_id, &page.events);
        ids.reverse();
        Ok(SourcePage {
            events: self.events(room_id, ids).await?,
            end: page.end,
            placed,
        })
    }
}

impl Timelines {
    /// Puts a page the backfill fetched where the timeline would have put it,
    /// if it fits there, so that the timeline doesn't fetch it again. An open
    /// timeline reads its window anew, as after closing a gap itself: the gap
    /// may have been inside it, and whoever was to close that finds it gone.
    async fn place_history(
        &self,
        room_id: &RoomId,
        from: Option<&str>,
        events: Vec<Raw<AnySyncTimelineEvent>>,
        end: Option<String>,
    ) -> Result<Vec<OwnedEventId>, SourceError> {
        let room_id = room_id.to_owned();
        let from = from.map(str::to_owned);
        let own_user = self.inner.own_user_id.clone();
        let placing_room = room_id.clone();
        let placed = self
            .inner
            .store
            .write_replayable(move |tx| {
                place_history_page(
                    tx,
                    &placing_room,
                    from.as_deref(),
                    &events,
                    end.as_deref(),
                    &own_user,
                )
            })
            .await?;
        if !placed.is_empty() {
            self.reload_main_view(&room_id)
                .await
                .map_err(|error| SourceError::Local(error.message))?;
        }
        Ok(placed)
    }
}
