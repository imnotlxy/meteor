//! Room image packs as sync tells of them: sync never asks for pack state, but
//! the timeline shows every edit and redaction of it. The store takes those in
//! with the sync position, so that a later start without the server shows the
//! packs as they last were.

use super::event_log::{raw_redaction_target, state_head};
use meteor_store::{ReplayableTx, StateRow, StoreError};
use ruma::{OwnedRoomId, RoomId, events::StateEventType, serde::Raw};
use std::{
    collections::BTreeMap,
    sync::{Mutex, PoisonError},
};

pub const ROOM_EMOTES: &str = "im.ponies.room_emotes";

/// Counts what sync took in that may change a room's packs. It moves on inside
/// the transaction, and the store runs one at a time: a transaction that finds
/// the count unchanged knows no such sync was committed before it.
#[derive(Debug, Default)]
pub struct PackRevisions(Mutex<BTreeMap<OwnedRoomId, u64>>);

impl PackRevisions {
    pub fn of(&self, room_id: &RoomId) -> u64 {
        let revisions = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        revisions.get(room_id).copied().unwrap_or_default()
    }

    fn advance(&self, room_id: &RoomId) {
        let mut revisions = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        *revisions.entry(room_id.to_owned()).or_default() += 1;
    }
}

/// Whether the room's stored packs changed. A redaction may be of a pack a
/// request on its way is about to bring, so each one counts as a revision
/// whatever the store holds.
pub(super) fn apply_timeline_packs<T>(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    timeline: &[Raw<T>],
    revisions: &PackRevisions,
) -> Result<bool, StoreError> {
    let event_type = StateEventType::from(ROOM_EMOTES);
    let mut changed = false;
    for raw in timeline {
        if let Some(target) = raw_redaction_target(raw) {
            revisions.advance(room_id);
            for row in tx.state_events_of_type(room_id, &event_type)? {
                if row.event_id == target {
                    tx.remove_state_event(room_id, &event_type, &row.state_key)?;
                    changed = true;
                }
            }
            continue;
        }
        let Some((head_type, state_key, event_id)) = state_head(raw) else {
            continue;
        };
        if head_type == event_type {
            revisions.advance(room_id);
            tx.put_state_event(&StateRow {
                room_id: room_id.to_owned(),
                event_type: head_type,
                state_key,
                event_id,
                raw: raw.clone().cast_unchecked(),
            })?;
            changed = true;
        }
    }
    Ok(changed)
}
