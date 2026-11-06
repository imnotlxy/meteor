//! Writes the server took and the answer of sync that does not know them yet:
//! a request sent before a write can be answered after it, with what was true
//! before. Stored as is, that answer takes the write back, and an edit that
//! starts from the store misses it.

use super::{own_state::take_in_state, row, tags::change_tag};
use meteor_store::{ReplayableTx, StateRow, StoreError};
use ruma::{
    OwnedEventId, OwnedRoomId, RoomId,
    events::{AnyRoomAccountDataEvent, RoomAccountDataEventType, room::member::MembershipState},
    serde::Raw,
};
use serde_json::{Map, Value};
use std::sync::{Mutex, MutexGuard, PoisonError};

#[derive(Clone, Debug)]
pub(super) enum AcceptedWrite {
    /// One tag of the room's `m.tag`, the rest of which is not this write's.
    Tag {
        name: String,
        tag: Option<Map<String, Value>>,
    },
    Event {
        event_type: RoomAccountDataEventType,
        raw: Raw<AnyRoomAccountDataEvent>,
    },
    /// Has an event id, which tells an answer that lacks it from one that
    /// already went past it: only `replaced` is older for sure.
    State {
        row: StateRow,
        replaced: Option<OwnedEventId>,
    },
    /// Like state, only `replaced` is older for sure: anything else is what
    /// happened to the user since, such as being kicked.
    Membership {
        membership: MembershipState,
        replaced: MembershipState,
    },
}

impl AcceptedWrite {
    /// Whether this put a membership back that an answer had changed.
    pub(super) fn store(
        &self,
        tx: &mut ReplayableTx<'_>,
        room_id: &RoomId,
    ) -> Result<bool, StoreError> {
        match self {
            Self::Tag { name, tag } => change_tag(tx, room_id, name, tag.clone())?,
            Self::Event { event_type, raw } => {
                tx.put_room_account_data(room_id, event_type, raw)?
            }
            Self::State { row, replaced } => {
                take_in_state(tx, row, replaced)?;
            }
            Self::Membership {
                membership,
                replaced,
            } => return put_back_membership(tx, room_id, membership, replaced),
        }
        Ok(false)
    }
}

fn put_back_membership(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    membership: &MembershipState,
    replaced: &MembershipState,
) -> Result<bool, StoreError> {
    let Some(mut room) = tx.room(room_id)? else {
        return Ok(false);
    };
    if room.membership != *replaced {
        return Ok(false);
    }
    if *membership == MembershipState::Join {
        row::entered_room(&mut room);
    } else {
        room.membership = membership.clone();
        room.members_complete = false;
    }
    tx.put_room(&room)?;
    Ok(true)
}

/// The writes the sync request in flight may not have seen. There is one such
/// request at a time, and the next one leaves after all of these were
/// answered, so that its answer knows them.
#[derive(Debug, Default)]
pub struct AcceptedWrites(Mutex<Vec<(OwnedRoomId, AcceptedWrite)>>);

impl AcceptedWrites {
    fn lock(&self) -> MutexGuard<'_, Vec<(OwnedRoomId, AcceptedWrite)>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(super) fn note(&self, room_id: &RoomId, write: AcceptedWrite) {
        self.lock().push((room_id.to_owned(), write));
    }

    pub(super) fn forget_all(&self) {
        self.lock().clear();
    }

    /// Stores again what an answer just gave the room may have lacked, in the
    /// order the server took it. Tells if the membership the answer brought
    /// was taken back, which makes it no change at all.
    pub(super) fn restore(
        &self,
        tx: &mut ReplayableTx<'_>,
        room_id: &RoomId,
    ) -> Result<bool, StoreError> {
        let writes: Vec<AcceptedWrite> = self
            .lock()
            .iter()
            .filter(|(room, _)| room == room_id)
            .map(|(_, write)| write.clone())
            .collect();
        let mut membership_kept = false;
        for write in &writes {
            membership_kept |= write.store(tx, room_id)?;
        }
        Ok(membership_kept)
    }
}
