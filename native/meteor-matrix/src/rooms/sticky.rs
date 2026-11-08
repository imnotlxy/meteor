//! Sticky events of a response into the store, in its transaction. They come
//! from the sticky events extension and, when the server leaves them out of
//! it for being in the timeline already, from the timeline.

use super::event_log::raw_redaction_target;
use meteor_store::{ReplayableTx, StickyEventRow, StoreError};
use meteor_sync::{
    RoomBatch,
    sticky::{Arrival, StickyEvent},
};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, RoomId, events::AnySyncTimelineEvent, serde::Raw,
};
use serde::Deserialize;

/// Whether the room's sticky events changed.
pub(super) fn apply_sticky_events(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    batch: &RoomBatch,
    received_at: MilliSecondsSinceUnixEpoch,
) -> Result<bool, StoreError> {
    let extension = batch
        .sticky_events
        .iter()
        .map(|raw| (raw, Arrival::StickyEvents));
    let timeline = batch
        .room
        .iter()
        .flat_map(|room| room.timeline.iter())
        .map(|raw| (raw, Arrival::Elsewhere));
    let mut changed = false;
    for (raw, arrival) in extension.chain(timeline) {
        if let Some(target) = raw_redaction_target(raw) {
            changed |= tx.remove_sticky_event(room_id, &target)?;
            continue;
        }
        // A copy redacted since may come without the redaction, as after a gap.
        if let Some(redacted) = redacted_copy(raw) {
            changed |= tx.remove_sticky_event(room_id, &redacted)?;
            continue;
        }
        let Some(event) = StickyEvent::parse(raw, received_at, arrival) else {
            continue;
        };
        if !event.is_sticky_at(received_at) {
            continue;
        }
        changed |= tx.put_sticky_event(&StickyEventRow {
            room_id: room_id.to_owned(),
            event_id: event.event_id,
            sender: event.sender,
            event_type: event.event_type,
            sticky_key: event.sticky_key,
            origin_server_ts: event.origin_server_ts,
            duration_ms: event.duration_ms,
            expires_at: event.expires_at,
            raw: raw.clone(),
            clear: None,
        })?;
    }
    Ok(changed)
}

#[derive(Deserialize)]
struct RedactedHead {
    event_id: OwnedEventId,
    #[serde(default)]
    unsigned: RedactedUnsigned,
}

#[derive(Default, Deserialize)]
struct RedactedUnsigned {
    redacted_because: Option<serde::de::IgnoredAny>,
}

/// The ID of `raw` if it is the copy of a redacted event.
fn redacted_copy(raw: &Raw<AnySyncTimelineEvent>) -> Option<OwnedEventId> {
    let head = raw.deserialize_as_unchecked::<RedactedHead>().ok()?;
    head.unsigned.redacted_because.map(|_| head.event_id)
}
