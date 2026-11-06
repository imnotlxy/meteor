//! Unsent composer drafts, kept per room and thread in the account's store, so
//! they survive restarts and go with the store on logout.
//!
//! Like Telegram, every room and thread has two independent drafts: the
//! message being written and an uncommitted edit. Starting an edit therefore
//! never touches the message the user was writing.

use super::events::hub_failure;
use super::queue::SendQueue;
use meteor_dto::{ComposerDraftData, ComposerDraftSlotData, ComposerDraftTargetData, HubError};
use meteor_store::{DraftKind, DraftRow};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId};
use std::collections::BTreeSet;

/// Room list previews only show one line, so long drafts are cut short
/// instead of resending them with every summary update.
const DRAFT_PREVIEW_MAX_CHARS: usize = 160;

fn kind_of(slot: ComposerDraftSlotData) -> DraftKind {
    match slot {
        ComposerDraftSlotData::Message => DraftKind::Message,
        ComposerDraftSlotData::Edit => DraftKind::Edit,
    }
}

fn is_event_id(event_id: &str) -> bool {
    EventId::parse(event_id).is_ok()
}

/// An edit in the message slot is no message being written, and an unreadable
/// draft is like no draft rather than blocking the composer: the next save
/// replaces it.
fn readable(slot: ComposerDraftSlotData, stored: &[u8]) -> Option<ComposerDraftData> {
    let data: ComposerDraftData = serde_json::from_slice(stored).ok()?;
    let fits = match (slot, &data.target) {
        (ComposerDraftSlotData::Message, None) => true,
        (ComposerDraftSlotData::Message, Some(ComposerDraftTargetData::Reply { event_id })) => {
            is_event_id(event_id)
        }
        (ComposerDraftSlotData::Edit, Some(ComposerDraftTargetData::Edit { event_id })) => {
            is_event_id(event_id) && !data.plain_text.trim().is_empty()
        }
        _ => false,
    };
    fits.then_some(data)
}

fn parse_event_id(event_id: &str) -> Result<OwnedEventId, HubError> {
    EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))
}

/// The row of a draft that comes from an older build, if it is one this build
/// would have stored.
pub(crate) fn imported_draft(
    room_id: OwnedRoomId,
    thread: Option<OwnedEventId>,
    slot: ComposerDraftSlotData,
    data: ComposerDraftData,
) -> Option<DraftRow> {
    Some(DraftRow {
        room_id,
        thread,
        kind: kind_of(slot),
        body: encoded(slot, data).ok()??,
    })
}

/// The bytes to store for `data`, or `None` for an empty composer, whose draft
/// is removed rather than stored.
fn encoded(
    slot: ComposerDraftSlotData,
    data: ComposerDraftData,
) -> Result<Option<Vec<u8>>, HubError> {
    if data.plain_text.trim().is_empty() {
        return Ok(None);
    }
    match (slot, &data.target) {
        (ComposerDraftSlotData::Message, None) => {}
        (ComposerDraftSlotData::Message, Some(ComposerDraftTargetData::Reply { event_id }))
        | (ComposerDraftSlotData::Edit, Some(ComposerDraftTargetData::Edit { event_id })) => {
            parse_event_id(event_id)?;
        }
        (ComposerDraftSlotData::Message, Some(ComposerDraftTargetData::Edit { .. })) => {
            return Err(HubError::invalid("Edits are stored in the edit draft"));
        }
        (ComposerDraftSlotData::Edit, _) => {
            return Err(HubError::invalid("An edit draft needs the edited message"));
        }
    }
    let data = ComposerDraftData {
        html_text: data.html_text.filter(|html| !html.trim().is_empty()),
        ..data
    };
    serde_json::to_vec(&data)
        .map(Some)
        .map_err(|error| HubError::invalid(format!("Invalid draft: {error}")))
}

fn preview_of(plain_text: &str) -> Option<String> {
    let line = plain_text.split_whitespace().collect::<Vec<_>>().join(" ");
    if line.is_empty() {
        return None;
    }
    Some(line.chars().take(DRAFT_PREVIEW_MAX_CHARS).collect())
}

/// The main timeline's draft as shown in the room list.
pub fn draft_wording(stored: &[u8]) -> Option<String> {
    preview_of(&readable(ComposerDraftSlotData::Message, stored)?.plain_text)
}

impl SendQueue {
    pub async fn load_draft(
        &self,
        room_id: &RoomId,
        thread: Option<&EventId>,
        slot: ComposerDraftSlotData,
    ) -> Result<Option<ComposerDraftData>, HubError> {
        let (room_id, thread) = (room_id.to_owned(), thread.map(ToOwned::to_owned));
        let stored = self
            .store()
            .read(move |tx| tx.draft(&room_id, thread.as_deref(), kind_of(slot)))
            .await
            .map_err(hub_failure)?;
        Ok(stored.and_then(|stored| readable(slot, &stored)))
    }

    /// Stores `draft` in `slot`, or removes the stored one when the composer
    /// is empty.
    ///
    /// Unchanged drafts are not rewritten, so a debounced save that finds
    /// nothing new doesn't rebuild the room's summary.
    pub async fn save_draft(
        &self,
        room_id: &RoomId,
        thread: Option<&EventId>,
        slot: ComposerDraftSlotData,
        draft: ComposerDraftData,
    ) -> Result<(), HubError> {
        let body = encoded(slot, draft)?;
        let write_room = room_id.to_owned();
        let write_thread = thread.map(ToOwned::to_owned);
        let changed = self
            .store()
            .write_durable(move |tx| {
                let kind = kind_of(slot);
                let thread = write_thread.as_deref();
                if tx.draft(&write_room, thread, kind)? == body {
                    return Ok(false);
                }
                match body {
                    Some(body) => tx.put_draft(&DraftRow {
                        room_id: write_room,
                        thread: write_thread,
                        kind,
                        body,
                    })?,
                    None => tx.remove_draft(&write_room, thread, kind)?,
                }
                Ok(true)
            })
            .await
            .map_err(hub_failure)?;
        if changed && thread.is_none() && slot == ComposerDraftSlotData::Message {
            let rooms = BTreeSet::from([room_id.to_owned()]);
            self.rooms().refresh(rooms).await.map_err(hub_failure)?;
        }
        Ok(())
    }
}

#[cfg(test)]
#[path = "drafts_tests.rs"]
mod tests;
