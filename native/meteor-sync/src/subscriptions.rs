//! Which rooms get a room subscription.

use crate::config::MAX_OPENED_ROOMS;
use ruma::{OwnedRoomId, RoomId};
use std::collections::{BTreeSet, VecDeque};

/// The union of every reason a room is subscribed for, so that opening a room
/// never drops one whose verification is still under way.
#[derive(Debug, Default)]
pub(crate) struct Subscriptions {
    /// Most recently opened first.
    opened: VecDeque<OwnedRoomId>,
    pinned: BTreeSet<OwnedRoomId>,
}

impl Subscriptions {
    pub(crate) fn open(&mut self, room_id: &RoomId) {
        self.opened.retain(|opened| opened != room_id);
        self.opened.push_front(room_id.to_owned());
        self.opened.truncate(MAX_OPENED_ROOMS);
    }

    pub(crate) fn set_pinned(&mut self, rooms: BTreeSet<OwnedRoomId>) {
        self.pinned = rooms;
    }

    pub(crate) fn rooms(&self) -> BTreeSet<OwnedRoomId> {
        self.opened.iter().chain(&self.pinned).cloned().collect()
    }
}
