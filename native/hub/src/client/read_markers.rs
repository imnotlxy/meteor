//! Where the user stopped reading a room, kept in its `m.fully_read` marker,
//! which the timeline shows as the SDK's read marker item.

use super::{
    rooms::mark_room_as_read,
    timeline::{TimelineTarget, ensure_timeline},
    timeline_projection::timeline_item_is_read_marker,
};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Room,
    ruma::{
        OwnedEventId, api::client::receipt::create_receipt::v3::ReceiptType,
        events::fully_read::FullyReadEventContent,
    },
};

/// The event `m.fully_read` names when unread messages follow it but the
/// room's live timeline has not loaded it, so the read marker is missing
/// there. A room its own receipts count as read has nothing to show: its
/// marker may just have been left behind by a client that only sends those.
pub async fn unloaded_fully_read_event(room_id: &str) -> HubResult<Option<String>> {
    let room_timeline = ensure_timeline(TimelineTarget::room(room_id)).await?;
    let room = room_timeline.timeline.room();
    if room.num_unread_messages() == 0 {
        return Ok(None);
    }
    let Some(fully_read) = fully_read_event_id(room).await else {
        return Ok(None);
    };
    let is_loaded = room_timeline.timeline.items().await.iter().any(|item| {
        timeline_item_is_read_marker(item)
            || item
                .as_event()
                .and_then(|event| event.event_id())
                .is_some_and(|event_id| event_id == fully_read)
    });
    Ok((!is_loaded).then(|| fully_read.to_string()))
}

async fn fully_read_event_id(room: &Room) -> Option<OwnedEventId> {
    let raw = room
        .account_data_static::<FullyReadEventContent>()
        .await
        .ok()??;
    Some(raw.deserialize().ok()?.content.event_id)
}

/// Moves the read marker and the read receipt up to `event_id`, the newest
/// message the user has seen. Once that is the newest one the room holds
/// (`reached_latest`), the room counts as read as a whole, see
/// [`mark_room_as_read`]. Neither moves backwards.
pub async fn mark_room_read_up_to(
    room_id: &str,
    event_id: &str,
    reached_latest: bool,
) -> HubResult<()> {
    let event_id = OwnedEventId::try_from(event_id)
        .map_err(|error| HubError::sdk("Invalid event id", &error))?;
    let room_timeline = ensure_timeline(TimelineTarget::room(room_id)).await?;
    // One after the other: the SDK refuses concurrent receipt requests of a
    // room with an opaque error.
    let fully_read = room_timeline
        .timeline
        .send_single_receipt(ReceiptType::FullyRead, event_id.clone())
        .await
        .map(drop)
        .map_err(|error| HubError::sdk("Failed to move the read marker", &error));
    let read = if reached_latest {
        mark_room_as_read(room_id).await
    } else {
        room_timeline
            .timeline
            .send_single_receipt(ReceiptType::Read, event_id)
            .await
            .map(drop)
            .map_err(|error| HubError::sdk("Failed to send read receipt", &error))
    };
    read.and(fully_read)
}
