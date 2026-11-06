//! What keeps the backfill from a room for now, and what ends that. A room
//! never waits for a count or a sum of anything: it waits for the server's
//! word, a backoff, a sign of life from the server, or for someone to care.

use meteor_net::{NetError, Retry, RetryState};
use ruma::{OwnedRoomId, RoomId};
use std::collections::{HashMap, HashSet};
use tokio::time::Instant;

struct BackingOff {
    until: Instant,
    retry: RetryState,
}

/// See the module's introduction. The others go on meanwhile, except after a
/// rate limit, which goes for the whole server.
#[derive(Default)]
pub(super) struct Setbacks {
    /// Those with a failure that waiting does nothing about, until sync next
    /// changes state, the user searches them or the next session.
    left_alone: HashSet<OwnedRoomId>,
    /// Those that lost the connection on their request, until the server
    /// shows signs of life.
    unreachable: HashSet<OwnedRoomId>,
    /// Those the server had trouble with, each until it is tried again and
    /// from then on until a page of it arrives.
    backing_off: HashMap<OwnedRoomId, BackingOff>,
    rate_limited_until: Option<Instant>,
}

impl Setbacks {
    /// `failure` is what the server had to do with it, if anything.
    pub(super) fn take_failure(&mut self, room_id: &RoomId, failure: Option<&NetError>) {
        let Some(net) = failure else {
            self.left_alone.insert(room_id.to_owned());
            return;
        };
        let mut retry = self
            .backing_off
            .remove(room_id)
            .map_or_else(|| RetryState::new(Retry::UntilCancelled), |room| room.retry);
        if let Some(delay) = retry.delay_after(net) {
            let until = Instant::now() + delay;
            if net.is_rate_limit() {
                self.rate_limited_until = Some(until);
            }
            let room = BackingOff { until, retry };
            self.backing_off.insert(room_id.to_owned(), room);
        } else if net.is_transient() {
            self.unreachable.insert(room_id.to_owned());
        } else {
            self.left_alone.insert(room_id.to_owned());
        }
    }

    pub(super) fn page_arrived(&mut self, room_id: &RoomId) {
        self.backing_off.remove(room_id);
    }

    pub(super) fn forget_room(&mut self, room_id: &RoomId) {
        self.left_alone.remove(room_id);
        self.unreachable.remove(room_id);
        self.backing_off.remove(room_id);
    }

    /// What the server asked for still stands.
    pub(super) fn sync_changed(&mut self) {
        self.left_alone.clear();
        self.unreachable.clear();
        self.backing_off.clear();
    }

    pub(super) fn waits_for_server(&self) -> bool {
        !self.unreachable.is_empty()
    }

    pub(super) fn server_answered(&mut self) {
        self.unreachable.clear();
    }

    pub(super) fn is_rate_limited(&self) -> bool {
        self.rate_limited_until
            .is_some_and(|until| until > Instant::now())
    }

    pub(super) fn holds_back(&self, room_id: &RoomId) -> bool {
        self.left_alone.contains(room_id)
            || self.unreachable.contains(room_id)
            || self
                .backing_off
                .get(room_id)
                .is_some_and(|room| room.until > Instant::now())
    }

    /// When the next wait that time ends is over, if there is one.
    pub(super) fn next_wake(&self) -> Option<Instant> {
        let now = Instant::now();
        let backing_off = self.backing_off.values().map(|room| room.until);
        backing_off
            .chain(self.rate_limited_until)
            .filter(|until| *until > now)
            .min()
    }
}
