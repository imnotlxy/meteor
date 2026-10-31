//! Which main timelines outlive their chat view.

use super::{
    is_main_timeline_key,
    registry::{ROOM_TIMELINES, RoomTimelineEntry},
};
use crate::client::timeline_snapshot;
use once_cell::sync::Lazy;
use std::{
    collections::{HashMap, VecDeque},
    sync::Mutex,
};

static MAIN_TIMELINE_RETENTION: Lazy<Mutex<MainTimelineRetention>> =
    Lazy::new(|| Mutex::new(MainTimelineRetention::default()));
/// Closed rooms whose main timeline is kept, see [`MainTimelineRetention`].
const MAX_RETAINED_MAIN_TIMELINES: usize = 10;

/// Main timelines outlive their chat view so the room list keeps exact
/// previews and reopening a room is instant, but each one holds its whole
/// backfilled history. Only rooms shown in a chat view and the most recently
/// opened ones keep theirs; the room list falls back to `room.latest_event()`
/// for the rest.
#[derive(Default)]
pub(super) struct MainTimelineRetention {
    /// The session generation `recent` and `open_views` belong to.
    session: u64,
    /// Most recently opened first.
    recent: VecDeque<String>,
    /// Opens minus closes of chat views per room. Each command runs as its own
    /// task, so a view's close can overtake its open; the balance then dips
    /// below zero until the open arrives instead of leaking the open. Views
    /// of a replaced session never get their opens and closes counted
    /// against the next session's: commands issued in another session than
    /// the current one are ignored, so stale commands cannot leave a balance
    /// behind that no close will ever settle.
    open_views: HashMap<String, i64>,
}

impl MainTimelineRetention {
    pub(super) fn lock() -> std::sync::MutexGuard<'static, Self> {
        MAIN_TIMELINE_RETENTION
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Opens and closes are counted only if issued in the `current`
    /// session, read while holding the lock so a session switch cannot slip
    /// in between the check and the count.
    pub(super) fn open(&mut self, room_id: &str, issued_in: u64, current: u64) {
        if !self.counts_views_of(issued_in, current) {
            return;
        }
        self.adjust_open_views(room_id, 1);
        self.recent.retain(|recent| recent != room_id);
        self.recent.push_front(room_id.to_owned());
        self.recent.truncate(MAX_RETAINED_MAIN_TIMELINES);
    }

    pub(super) fn close(&mut self, room_id: &str, issued_in: u64, current: u64) {
        if self.counts_views_of(issued_in, current) {
            self.adjust_open_views(room_id, -1);
        }
    }

    /// Session teardown clears the timelines before the next session is
    /// installed, so whatever is counted in between is reset here once the
    /// first view of the next session arrives.
    fn counts_views_of(&mut self, issued_in: u64, current: u64) -> bool {
        if issued_in != current {
            return false;
        }
        if self.session != current {
            self.clear(current);
        }
        true
    }

    fn adjust_open_views(&mut self, room_id: &str, delta: i64) {
        let balance = self.open_views.entry(room_id.to_owned()).or_default();
        *balance += delta;
        if *balance == 0 {
            self.open_views.remove(room_id);
        }
    }

    pub(super) fn is_shown(&self, room_id: &str) -> bool {
        self.open_views
            .get(room_id)
            .is_some_and(|balance| *balance > 0)
    }

    pub(super) fn forget(&mut self, room_id: &str) {
        self.recent.retain(|recent| recent != room_id);
    }

    /// Drops the balances too: the old session's views can no longer settle
    /// them, since their closes are ignored once the session is replaced.
    pub(super) fn clear(&mut self, session: u64) {
        *self = Self {
            session,
            ..Self::default()
        };
    }

    /// Main timeline keys among `keys` that are neither shown nor recent.
    /// Timelines that other commands created for rooms never opened, e.g.
    /// to send a read receipt from the room list, are evictable right away.
    pub(super) fn evictable<'a>(&self, keys: impl Iterator<Item = &'a String>) -> Vec<String> {
        keys.filter(|key| {
            is_main_timeline_key(key) && !self.is_shown(key) && !self.recent.contains(key)
        })
        .cloned()
        .collect()
    }
}

pub(super) async fn evict_stale_main_timelines() {
    let evicted = {
        let mut timelines = ROOM_TIMELINES.write().await;
        let keys = MainTimelineRetention::lock().evictable(timelines.keys());
        let mut evicted = Vec::new();
        for key in keys {
            // Timelines still being created are left to finish; the next
            // open evicts them if they are still stale.
            if matches!(timelines.get(&key), Some(RoomTimelineEntry::Ready(_)))
                && let Some(RoomTimelineEntry::Ready(timeline)) = timelines.remove(&key)
            {
                timeline.abort_subscriptions();
                evicted.push(key);
            }
        }
        evicted
    };
    for key in evicted {
        timeline_snapshot::remove(&key);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::timeline::TimelineTarget;

    const ROOM: &str = "!room:localhost";
    const ROOT: &str = "$root";
    const OTHER_ROOM: &str = "!other:localhost";
    const SESSION: u64 = 0;

    fn room_ids(count: usize) -> Vec<String> {
        (0..count)
            .map(|index| format!("!room{index}:localhost"))
            .collect()
    }

    #[test]
    fn retention_keeps_shown_and_recently_opened_main_timelines() {
        let rooms = room_ids(MAX_RETAINED_MAIN_TIMELINES + 2);
        let mut retention = MainTimelineRetention::default();
        for room in &rooms {
            retention.open(room, SESSION, SESSION);
            retention.close(room, SESSION, SESSION);
        }
        let shown = &rooms[0];
        retention.open(shown, SESSION, SESSION);
        for room in &rooms[2..] {
            retention.open(room, SESSION, SESSION);
            retention.close(room, SESSION, SESSION);
        }

        let thread_key = TimelineTarget::thread(&rooms[1], ROOT).key();
        let keys = rooms
            .iter()
            .cloned()
            .chain([thread_key])
            .collect::<Vec<_>>();
        assert_eq!(retention.evictable(keys.iter()), vec![rooms[1].clone()]);

        retention.close(shown, SESSION, SESSION);
        let never_opened = "!other:localhost".to_owned();
        let keys = [shown.clone(), never_opened.clone()];
        assert_eq!(retention.evictable(keys.iter()), keys.to_vec());
        assert!(retention.open_views.is_empty());
    }

    #[test]
    fn retention_counts_every_view_of_a_room() {
        let mut retention = MainTimelineRetention::default();
        let room = ROOM.to_owned();
        retention.open(ROOM, SESSION, SESSION);
        retention.open(ROOM, SESSION, SESSION);
        retention.close(ROOM, SESSION, SESSION);
        retention.forget(ROOM);
        assert!(retention.evictable([room.clone()].iter()).is_empty());

        retention.close(ROOM, SESSION, SESSION);
        assert_eq!(retention.evictable([room.clone()].iter()), vec![room]);
    }

    #[test]
    fn retention_pairs_a_close_that_overtakes_its_open() {
        let mut retention = MainTimelineRetention::default();
        let room = ROOM.to_owned();
        retention.close(ROOM, SESSION, SESSION);
        retention.open(ROOM, SESSION, SESSION);
        assert!(retention.open_views.is_empty());

        retention.close(ROOM, SESSION, SESSION);
        retention.open(ROOM, SESSION, SESSION);
        retention.open(ROOM, SESSION, SESSION);
        assert!(retention.evictable([room.clone()].iter()).is_empty());
        retention.close(ROOM, SESSION, SESSION);
        assert!(retention.open_views.is_empty());
    }

    #[test]
    fn retention_ignores_views_of_a_replaced_session() {
        const NEXT: u64 = SESSION + 1;
        let mut retention = MainTimelineRetention::default();
        let room = ROOM.to_owned();
        retention.open(ROOM, SESSION, SESSION);
        retention.clear(NEXT);
        retention.close(ROOM, SESSION, NEXT);
        retention.open(ROOM, NEXT, NEXT);
        retention.close(ROOM, NEXT, NEXT);
        assert!(retention.open_views.is_empty());
        retention.forget(ROOM);
        assert_eq!(retention.evictable([room.clone()].iter()), vec![room]);
    }

    #[test]
    fn retention_drops_balances_counted_before_the_next_session_is_installed() {
        const NEXT: u64 = SESSION + 1;
        let mut retention = MainTimelineRetention::default();
        retention.clear(SESSION);
        retention.open(ROOM, SESSION, SESSION);
        retention.open(OTHER_ROOM, NEXT, NEXT);
        assert!(!retention.is_shown(ROOM));
        assert!(!retention.recent.contains(&ROOM.to_owned()));
        assert!(retention.is_shown(OTHER_ROOM));
    }

    #[test]
    fn retention_ignores_a_stale_open() {
        const NEXT: u64 = SESSION + 1;
        let mut retention = MainTimelineRetention::default();
        retention.clear(NEXT);
        retention.open(ROOM, SESSION, NEXT);
        assert!(retention.open_views.is_empty());
        assert!(retention.recent.is_empty());

        retention.open(ROOM, NEXT, NEXT);
        retention.close(ROOM, SESSION, NEXT);
        assert!(retention.is_shown(ROOM));
    }

    #[test]
    fn retention_pairs_a_close_that_overtakes_its_open_after_a_session_switch() {
        const NEXT: u64 = SESSION + 1;
        let mut retention = MainTimelineRetention::default();
        retention.open(ROOM, SESSION, SESSION);
        retention.clear(NEXT);
        retention.close(ROOM, NEXT, NEXT);
        retention.open(ROOM, NEXT, NEXT);
        assert!(retention.open_views.is_empty());
    }
}
