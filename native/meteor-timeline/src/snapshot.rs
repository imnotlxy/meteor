//! Immutable, pre-encoded message-list snapshots that Dart reads synchronously.
//!
//! Each timeline (a room's main timeline or an open thread, see
//! `TimelineTarget::key`) has at most one published [`TimelineSnapshot`]. The timeline task
//! keeps a mutable [`SnapshotItems`] working copy, applies message diffs to it,
//! and publishes a fresh `Arc` snapshot after every batch. Readers (the Dart UI
//! thread via FFI) only take a brief `std::sync::RwLock` read to clone the
//! `Arc`, then walk the snapshot lock-free.
//!
//! Every item carries a `revision` stamp taken from a global monotonic counter.
//! Unchanged items keep their `Arc` (and stamp) across snapshots, so Dart can
//! reuse decoded objects by stamp alone and preserve object identity for
//! `identical()`-based stable-suffix detection in the list widget.

use meteor_dto::ChatMessageData;
use parking_lot::RwLock;
use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};

/// Process-wide, so that a snapshot of another account never reuses a
/// revision Dart has already seen.
static NEXT_REVISION: AtomicU64 = AtomicU64::new(1);

pub struct TimelineSnapshot {
    pub revision: u64,
    pub items: Vec<Arc<SnapshotItem>>,
    /// The index in `items` of the oldest unread message, which the
    /// `m.fully_read` marker precedes.
    pub read_marker_index: Option<usize>,
}

pub struct SnapshotItem {
    pub revision: u64,
    pub message_id: String,
    pub encoded: Vec<u8>,
}

/// A message id two items share. Dart keys its rows by id, and a list with
/// one key twice takes the whole timeline down.
#[derive(Debug, PartialEq, Eq)]
pub struct RepeatedId(pub String);

/// Position-based edit to the visible message list.
pub enum MessageListDiff {
    Reset(Vec<ChatMessageData>),
    Clear,
    Insert {
        index: usize,
        messages: Vec<ChatMessageData>,
    },
    Set {
        index: usize,
        message: Box<ChatMessageData>,
    },
    Remove {
        index: usize,
    },
    Truncate {
        length: usize,
    },
}

/// The published snapshots of one account, by timeline key.
#[derive(Default)]
pub struct SnapshotStore {
    snapshots: RwLock<HashMap<String, Arc<TimelineSnapshot>>>,
}

impl SnapshotStore {
    pub fn current(&self, timeline_key: &str) -> Option<Arc<TimelineSnapshot>> {
        self.snapshots.read().get(timeline_key).cloned()
    }

    pub fn remove(&self, timeline_key: &str) {
        self.snapshots.write().remove(timeline_key);
    }

    pub fn keys(&self) -> Vec<String> {
        self.snapshots.read().keys().cloned().collect()
    }

    pub fn clear(&self) {
        self.snapshots.write().clear();
    }
}

/// Mutable working copy owned by a room's timeline task.
pub struct SnapshotItems {
    items: Vec<Arc<SnapshotItem>>,
    /// Shown after `items`, which timeline diffs and the read marker address
    /// without knowing of these.
    pending: Vec<Arc<SnapshotItem>>,
    read_marker_index: Option<usize>,
}

impl SnapshotItems {
    pub fn from_messages(messages: &[ChatMessageData]) -> Self {
        Self {
            items: messages.iter().map(encode_item).collect(),
            pending: Vec::new(),
            read_marker_index: None,
        }
    }

    /// Starts from `published`, so messages it already holds keep their
    /// stamps, e.g. when a timeline is rebuilt.
    pub fn continuing(published: Option<&TimelineSnapshot>, messages: &[ChatMessageData]) -> Self {
        let mut items = Self {
            items: published
                .map(|snapshot| snapshot.items.clone())
                .unwrap_or_default(),
            pending: Vec::new(),
            read_marker_index: None,
        };
        items.reset(messages);
        items
    }

    /// Replays `diff` of messages shown after the first `offset` items, which
    /// it leaves alone. A `Reset` replaces everything, offset or not.
    pub fn apply(&mut self, offset: usize, diff: &MessageListDiff) {
        match diff {
            MessageListDiff::Reset(messages) => self.reset(messages),
            MessageListDiff::Clear => self.items.truncate(offset),
            MessageListDiff::Insert { index, messages } => {
                let index = (offset + *index).min(self.items.len());
                self.items
                    .splice(index..index, messages.iter().map(encode_item));
            }
            MessageListDiff::Set { index, message } => {
                if let Some(slot) = self.items.get_mut(offset + *index) {
                    *slot = encode_item(message);
                }
            }
            MessageListDiff::Remove { index } => {
                if offset + *index < self.items.len() {
                    self.items.remove(offset + *index);
                }
            }
            MessageListDiff::Truncate { length } => self.items.truncate(offset + *length),
        }
    }

    /// Moves the read marker in front of the item at `index`. Returns whether
    /// it moved, which only takes publishing to show.
    pub fn set_read_marker(&mut self, index: Option<usize>) -> bool {
        let moved = self.read_marker_index != index;
        self.read_marker_index = index;
        moved
    }

    /// Replaces the uploads shown below the timeline's messages. Returns
    /// whether that changed anything, which only takes publishing to show.
    pub fn set_pending(&mut self, messages: &[ChatMessageData]) -> bool {
        let pending: Vec<_> = messages.iter().map(encode_item).collect();
        let is_same = pending.len() == self.pending.len()
            && pending
                .iter()
                .zip(&self.pending)
                .all(|(new, old)| new.encoded == old.encoded);
        if !is_same {
            self.pending = pending;
        }
        !is_same
    }

    /// Stores the current items as the timeline's snapshot and hands its
    /// revision to `notify`, unless the timeline `is_closed`. Both happen
    /// under the lock [`SnapshotStore::remove`] takes, so once a closed
    /// timeline's snapshot is removed, nothing of it reappears or reaches
    /// Dart. Items that break what Dart relies on stay unpublished, which
    /// leaves the previous snapshot in place.
    pub fn publish(
        &self,
        store: &SnapshotStore,
        timeline_key: &str,
        is_closed: impl FnOnce() -> bool,
        notify: impl FnOnce(u64),
    ) -> Result<(), RepeatedId> {
        let snapshot = Arc::new(TimelineSnapshot {
            revision: next_revision(),
            items: self.items.iter().chain(&self.pending).cloned().collect(),
            read_marker_index: self.read_marker_index,
        });
        if let Some(id) = repeated_id(&snapshot.items) {
            return Err(RepeatedId(id.to_owned()));
        }
        let revision = snapshot.revision;
        let mut snapshots = store.snapshots.write();
        if is_closed() {
            return Ok(());
        }
        snapshots.insert(timeline_key.to_owned(), snapshot);
        notify(revision);
        Ok(())
    }

    /// Rebuilds from scratch while keeping stamps of byte-identical items, so a
    /// `Reset` (e.g. poll recomputation) does not invalidate Dart's whole cache.
    pub fn reset(&mut self, messages: &[ChatMessageData]) {
        let previous: HashMap<&str, &Arc<SnapshotItem>> = self
            .items
            .iter()
            .map(|item| (item.message_id.as_str(), item))
            .collect();
        self.items = messages
            .iter()
            .map(|message| {
                let fresh = encode_item(message);
                match previous.get(message.id.as_str()) {
                    Some(old) if old.encoded == fresh.encoded => Arc::clone(old),
                    _ => fresh,
                }
            })
            .collect();
    }
}

fn encode_item(message: &ChatMessageData) -> Arc<SnapshotItem> {
    Arc::new(SnapshotItem {
        revision: next_revision(),
        message_id: message.id.clone(),
        encoded: serde_json::to_vec(message).unwrap_or_default(),
    })
}

fn repeated_id(items: &[Arc<SnapshotItem>]) -> Option<&str> {
    let mut seen = std::collections::HashSet::with_capacity(items.len());
    items
        .iter()
        .map(|item| item.message_id.as_str())
        .find(|id| !seen.insert(*id))
}

fn next_revision() -> u64 {
    NEXT_REVISION.fetch_add(1, Ordering::Relaxed)
}

#[cfg(test)]
mod tests {
    use super::{MessageListDiff, RepeatedId, SnapshotItems, SnapshotStore, TimelineSnapshot};
    use meteor_dto::{ChatMessageData, plain_chat_message};
    use std::{cell::Cell, sync::Arc};

    fn message(id: &str, body: &str) -> ChatMessageData {
        ChatMessageData {
            id: id.to_owned(),
            ..plain_chat_message(
                None,
                "@a:localhost".to_owned(),
                "A".to_owned(),
                body.to_owned(),
            )
        }
    }

    fn published(items: &SnapshotItems) -> Arc<TimelineSnapshot> {
        let store = SnapshotStore::default();
        assert_eq!(items.publish(&store, "room", || false, |_| {}), Ok(()));
        match store.current("room") {
            Some(snapshot) => snapshot,
            None => panic!("publishing stores the snapshot"),
        }
    }

    fn ids(snapshot: &TimelineSnapshot) -> Vec<&str> {
        snapshot
            .items
            .iter()
            .map(|item| item.message_id.as_str())
            .collect()
    }

    #[test]
    fn diffs_replay_after_the_offset() {
        let mut items = SnapshotItems::from_messages(&[message("kept", "k"), message("a", "a")]);
        items.apply(
            1,
            &MessageListDiff::Insert {
                index: 1,
                messages: vec![message("b", "b")],
            },
        );
        items.apply(
            1,
            &MessageListDiff::Set {
                index: 0,
                message: Box::new(message("c", "c")),
            },
        );
        assert_eq!(ids(&published(&items)), ["kept", "c", "b"]);

        items.apply(1, &MessageListDiff::Remove { index: 0 });
        assert_eq!(ids(&published(&items)), ["kept", "b"]);
        items.apply(1, &MessageListDiff::Truncate { length: 0 });
        assert_eq!(ids(&published(&items)), ["kept"]);
        items.apply(1, &MessageListDiff::Clear);
        assert_eq!(ids(&published(&items)), ["kept"]);
    }

    #[test]
    fn a_diff_past_the_end_changes_nothing() {
        let mut items = SnapshotItems::from_messages(&[message("a", "a")]);
        items.apply(0, &MessageListDiff::Remove { index: 5 });
        items.apply(
            0,
            &MessageListDiff::Set {
                index: 5,
                message: Box::new(message("b", "b")),
            },
        );
        assert_eq!(ids(&published(&items)), ["a"]);
    }

    #[test]
    fn a_reset_keeps_the_stamps_of_unchanged_items_only() {
        let mut items = SnapshotItems::from_messages(&[message("a", "a"), message("b", "b")]);
        let before = published(&items);
        items.reset(&[message("a", "a"), message("b", "changed")]);
        let after = published(&items);

        assert!(Arc::ptr_eq(&before.items[0], &after.items[0]));
        assert_ne!(before.items[1].revision, after.items[1].revision);
        assert!(after.revision > before.revision);
    }

    #[test]
    fn a_rebuilt_timeline_continues_the_published_snapshot() {
        let before = published(&SnapshotItems::from_messages(&[message("a", "a")]));
        let items = SnapshotItems::continuing(Some(&before), &[message("a", "a")]);
        assert!(Arc::ptr_eq(&before.items[0], &published(&items).items[0]));
    }

    #[test]
    fn pending_uploads_follow_the_messages_and_only_real_changes_count() {
        let mut items = SnapshotItems::from_messages(&[message("a", "a")]);
        assert!(items.set_pending(&[message("upload", "u")]));
        assert!(!items.set_pending(&[message("upload", "u")]));
        assert_eq!(ids(&published(&items)), ["a", "upload"]);
    }

    #[test]
    fn a_repeated_id_keeps_the_previous_snapshot_and_tells_no_one() {
        let store = SnapshotStore::default();
        let good = SnapshotItems::from_messages(&[message("a", "a")]);
        assert_eq!(good.publish(&store, "room", || false, |_| {}), Ok(()));
        let before = store.current("room");

        let repeating = SnapshotItems::from_messages(&[message("a", "row"), message("a", "event")]);
        let notified = Cell::new(false);
        let published = repeating.publish(&store, "room", || false, |_| notified.set(true));

        assert_eq!(published, Err(RepeatedId("a".to_owned())));
        assert!(!notified.get());
        match (before, store.current("room")) {
            (Some(before), Some(after)) => assert!(Arc::ptr_eq(&before, &after)),
            _ => panic!("the previous snapshot stays"),
        }
    }

    #[test]
    fn only_a_moved_read_marker_counts() {
        let mut items = SnapshotItems::from_messages(&[message("a", "a")]);
        assert!(items.set_read_marker(Some(0)));
        assert!(!items.set_read_marker(Some(0)));
        assert_eq!(published(&items).read_marker_index, Some(0));
    }

    #[test]
    fn a_closed_timeline_publishes_nothing_and_notifies_no_one() {
        let store = SnapshotStore::default();
        let items = SnapshotItems::from_messages(&[message("a", "a")]);
        let notified = Cell::new(false);
        let closed = items.publish(&store, "room", || true, |_| notified.set(true));
        assert_eq!(closed, Ok(()));
        assert!(store.current("room").is_none());
        assert!(!notified.get());

        let open = items.publish(&store, "room", || false, |_| notified.set(true));
        assert_eq!(open, Ok(()));
        assert!(notified.get());
        assert_eq!(store.keys(), ["room"]);
        store.remove("room");
        assert!(store.current("room").is_none());
    }
}
