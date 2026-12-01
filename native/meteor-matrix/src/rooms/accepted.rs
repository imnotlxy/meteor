//! Writes the server took and the answer of sync that does not know them yet:
//! a request sent before a write can be answered after it, with what was true
//! before. Stored as is, that answer takes the write back, and an edit that
//! starts from the store misses it.

use super::{
    own_state::take_in_state,
    row,
    tags::{change_tag, tags_in},
};
use meteor_store::{ReplayableTx, StateRow, StoreError};
use meteor_sync::RoomBatch;
use ruma::{
    OwnedEventId, OwnedRoomId, RoomId,
    events::{AnyRoomAccountDataEvent, RoomAccountDataEventType, room::member::MembershipState},
    serde::Raw,
};
use serde_json::{Map, Value};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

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
pub struct AcceptedWrites(Mutex<Writes>);

#[derive(Debug, Default)]
struct Writes {
    accepted: Vec<(OwnedRoomId, AcceptedWrite)>,
    sent_tags: Vec<SentTag>,
    next_sent: u64,
}

/// A tag write the server has not answered yet. An answer of sync can bring it
/// back before the server tells it took it, and the requests after that answer
/// leave knowing the write already: their answers are newer than it, and so is
/// whatever another device did to the tag since.
#[derive(Debug)]
struct SentTag {
    id: u64,
    room_id: OwnedRoomId,
    name: String,
    tag: Option<Map<String, Value>>,
    came_back: bool,
}

/// A tag write on its way to the server, from before it leaves until the server
/// took it or it was given up on.
#[derive(Debug)]
pub struct TagWrite {
    writes: Arc<AcceptedWrites>,
    id: u64,
}

impl Drop for TagWrite {
    fn drop(&mut self) {
        self.writes
            .lock()
            .sent_tags
            .retain(|sent| sent.id != self.id);
    }
}

impl AcceptedWrites {
    fn lock(&self) -> MutexGuard<'_, Writes> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(super) fn note(&self, room_id: &RoomId, write: AcceptedWrite) {
        self.lock().accepted.push((room_id.to_owned(), write));
    }

    pub(super) fn forget_all(&self) {
        self.lock().accepted.clear();
    }

    pub(super) fn tag_leaves(
        self: &Arc<Self>,
        room_id: &RoomId,
        name: String,
        tag: Option<Map<String, Value>>,
    ) -> TagWrite {
        let mut writes = self.lock();
        let id = writes.next_sent;
        writes.next_sent += 1;
        writes.sent_tags.push(SentTag {
            id,
            room_id: room_id.to_owned(),
            name,
            tag,
            came_back: false,
        });
        TagWrite {
            writes: self.clone(),
            id,
        }
    }

    /// Notes the write the server took, unless sync brought it back already:
    /// what was stored since is newer, and nothing to cover then.
    pub(super) fn tag_accepted(&self, write: &TagWrite) -> Option<(OwnedRoomId, AcceptedWrite)> {
        let mut writes = self.lock();
        let at = writes
            .sent_tags
            .iter()
            .position(|sent| sent.id == write.id)?;
        let sent = writes.sent_tags.remove(at);
        if sent.came_back {
            return None;
        }
        let accepted = AcceptedWrite::Tag {
            name: sent.name,
            tag: sent.tag,
        };
        writes
            .accepted
            .push((sent.room_id.clone(), accepted.clone()));
        Some((sent.room_id, accepted))
    }

    /// Tells the tag writes on their way which of them the room's answer shows.
    pub(super) fn answered(&self, room_id: &RoomId, batch: &RoomBatch) {
        let Some(tags) = batch.account_data.iter().rev().find_map(tags_in) else {
            return;
        };
        for sent in &mut self.lock().sent_tags {
            if sent.room_id == room_id {
                let ours = sent.tag.clone().map(Value::Object);
                sent.came_back |= tags.get(&sent.name) == ours.as_ref();
            }
        }
    }

    /// Whether there is anything to [`Self::restore`] of the room.
    pub(super) fn covers(&self, room_id: &RoomId) -> bool {
        let writes = self.lock();
        writes.accepted.iter().any(|(room, _)| room == room_id)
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
            .accepted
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
