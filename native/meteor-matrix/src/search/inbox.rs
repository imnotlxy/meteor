//! Tells the index what changed. Whoever writes events only leaves a note here
//! and goes on, and notes of the same room add up instead of queueing, so
//! nothing is lost however far the index is behind. A crash loses what is not
//! indexed yet only until the next session's read of the store.

use ruma::{OwnedEventId, OwnedRoomId, RoomId};
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::Deref,
    sync::{Mutex, MutexGuard, PoisonError},
};
use tokio::sync::Notify;

/// What the store changed of a room since the index last looked.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct RoomNotes {
    /// Events that are new or read differently now.
    pub(crate) events: BTreeSet<OwnedEventId>,
    /// A gap opened in the room's history.
    pub(crate) gap_added: bool,
}

#[derive(Default)]
struct Notes {
    rooms: BTreeMap<OwnedRoomId, RoomNotes>,
    /// There is no index to read the notes.
    closed: bool,
}

/// See the module's introduction.
#[derive(Default)]
pub(crate) struct IndexInbox {
    notes: Mutex<Notes>,
    arrived: Notify,
}

impl IndexInbox {
    fn locked(&self) -> MutexGuard<'_, Notes> {
        self.notes.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn note_events(
        &self,
        room_id: &RoomId,
        events: impl IntoIterator<Item = OwnedEventId>,
    ) {
        self.note(room_id, |notes| notes.events.extend(events));
    }

    pub(crate) fn note_gap(&self, room_id: &RoomId) {
        self.note(room_id, |notes| notes.gap_added = true);
    }

    fn note(&self, room_id: &RoomId, write: impl FnOnce(&mut RoomNotes)) {
        let mut notes = self.locked();
        if notes.closed {
            return;
        }
        write(notes.rooms.entry(room_id.to_owned()).or_default());
        drop(notes);
        self.arrived.notify_one();
    }

    /// Returns once something was noted since the last time.
    pub(super) async fn arrived(&self) {
        self.arrived.notified().await;
    }

    /// The rooms that have notes.
    pub(super) fn rooms(&self) -> Vec<OwnedRoomId> {
        self.locked().rooms.keys().cloned().collect()
    }

    /// Takes the notes of a room, which come back unless they get
    /// [`TakenNotes::done`]: the one who took them may fail or be dropped.
    pub(super) fn take_room<'a>(&'a self, room_id: &RoomId) -> Option<TakenNotes<'a>> {
        let notes = self.locked().rooms.remove(room_id)?;
        Some(TakenNotes {
            inbox: self,
            room_id: room_id.to_owned(),
            notes: Some(notes),
        })
    }

    fn put_back(&self, room_id: OwnedRoomId, returned: RoomNotes) {
        let mut notes = self.locked();
        if notes.closed {
            return;
        }
        let room = notes.rooms.entry(room_id).or_default();
        room.events.extend(returned.events);
        room.gap_added |= returned.gap_added;
    }

    /// Nothing will read further notes, so they are not kept.
    pub(super) fn close(&self) {
        let mut notes = self.locked();
        notes.closed = true;
        notes.rooms.clear();
    }
}

/// See [`IndexInbox::take_room`].
pub(super) struct TakenNotes<'a> {
    inbox: &'a IndexInbox,
    room_id: OwnedRoomId,
    notes: Option<RoomNotes>,
}

impl TakenNotes<'_> {
    pub(super) fn done(mut self) {
        self.notes = None;
    }
}

impl Deref for TakenNotes<'_> {
    type Target = RoomNotes;

    fn deref(&self) -> &RoomNotes {
        static NOTHING: RoomNotes = RoomNotes {
            events: BTreeSet::new(),
            gap_added: false,
        };
        self.notes.as_ref().unwrap_or(&NOTHING)
    }
}

impl Drop for TakenNotes<'_> {
    fn drop(&mut self) {
        if let Some(notes) = self.notes.take() {
            self.inbox.put_back(self.room_id.clone(), notes);
        }
    }
}
