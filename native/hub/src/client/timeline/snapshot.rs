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

use crate::client::session::registry;
use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use crate::dto::ChatMessageData;
use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

static SNAPSHOTS: SessionLocal<parking_lot::RwLock<HashMap<String, Arc<TimelineSnapshot>>>> =
    SessionLocal::new(|| parking_lot::RwLock::new(HashMap::new()));
/// Process-wide, so that a snapshot of the next session never reuses a
/// revision Dart has already seen.
static NEXT_REVISION: AtomicU64 = AtomicU64::new(1);

pub struct TimelineSnapshot {
    pub revision: u64,
    pub items: Vec<Arc<SnapshotItem>>,
    /// The index in `items` of the oldest unread message, which the SDK's
    /// `m.fully_read` marker precedes.
    pub read_marker_index: Option<usize>,
}

pub struct SnapshotItem {
    pub revision: u64,
    pub message_id: String,
    pub encoded: Vec<u8>,
}

/// Position-based edit to the visible message list.
pub(in crate::client) enum MessageListDiff {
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

pub fn current(timeline_key: &str) -> Option<Arc<TimelineSnapshot>> {
    read_snapshots().get(timeline_key).cloned()
}

pub(in crate::client) fn remove(timeline_key: &str) {
    write_snapshots().remove(timeline_key);
}

pub(in crate::client) fn keys() -> Vec<String> {
    read_snapshots().keys().cloned().collect()
}

pub(in crate::client) fn clear(ended: &Session) {
    SNAPSHOTS.of(ended).write().clear();
}

#[cfg(test)]
impl TimelineSnapshot {
    pub(in crate::client) fn has_message(&self, message_id: &str) -> bool {
        self.items.iter().any(|item| item.message_id == message_id)
    }
}

/// Mutable working copy owned by a room's timeline task.
pub(in crate::client) struct SnapshotItems {
    items: Vec<Arc<SnapshotItem>>,
    /// Shown after `items`, which timeline diffs and the read marker address
    /// without knowing of these.
    pending: Vec<Arc<SnapshotItem>>,
    read_marker_index: Option<usize>,
}

impl SnapshotItems {
    pub(in crate::client) fn from_messages(messages: &[ChatMessageData]) -> Self {
        Self {
            items: messages.iter().map(encode_item).collect(),
            pending: Vec::new(),
            read_marker_index: None,
        }
    }

    /// Starts from the snapshot published under `timeline_key`, so messages it
    /// already holds keep their stamps, e.g. when a timeline is rebuilt.
    pub(in crate::client) fn continuing(timeline_key: &str, messages: &[ChatMessageData]) -> Self {
        let mut items = Self {
            items: current(timeline_key)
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
    pub(in crate::client) fn apply(&mut self, offset: usize, diff: &MessageListDiff) {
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
    pub(in crate::client) fn set_read_marker(&mut self, index: Option<usize>) -> bool {
        let moved = self.read_marker_index != index;
        self.read_marker_index = index;
        moved
    }

    /// Replaces the uploads shown below the timeline's messages. Returns
    /// whether that changed anything, which only takes publishing to show.
    pub(in crate::client) fn set_pending(&mut self, messages: &[ChatMessageData]) -> bool {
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

    /// Stores the current items as the timeline's snapshot and notifies Dart,
    /// first that the timeline was `replaced` if so, unless it is `closed`.
    /// That is checked under the lock [`remove`] takes, and Dart is notified
    /// under it too, so once a closed timeline's snapshot is removed, nothing
    /// of it reappears or reaches Dart.
    pub(in crate::client) fn publish(
        &self,
        timeline_key: &str,
        closed: &CancellationToken,
        replaced: bool,
    ) {
        let snapshot = Arc::new(TimelineSnapshot {
            revision: next_revision(),
            items: self.items.iter().chain(&self.pending).cloned().collect(),
            read_marker_index: self.read_marker_index,
        });
        let revision = snapshot.revision;
        let mut snapshots = write_snapshots();
        if closed.is_cancelled() {
            return;
        }
        snapshots.insert(timeline_key.to_owned(), snapshot);
        if replaced {
            crate::ffi::events::timeline_replaced(&registry::running(), timeline_key);
        }
        crate::ffi::events::timeline_changed(&registry::running(), timeline_key, revision);
    }

    /// Rebuilds from scratch while keeping stamps of byte-identical items, so a
    /// `Reset` (e.g. poll recomputation) does not invalidate Dart's whole cache.
    pub(in crate::client) fn reset(&mut self, messages: &[ChatMessageData]) {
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

fn next_revision() -> u64 {
    NEXT_REVISION.fetch_add(1, Ordering::Relaxed)
}

fn read_snapshots()
-> parking_lot::ArcRwLockReadGuard<parking_lot::RawRwLock, HashMap<String, Arc<TimelineSnapshot>>> {
    SNAPSHOTS.current().read_arc()
}

fn write_snapshots()
-> parking_lot::ArcRwLockWriteGuard<parking_lot::RawRwLock, HashMap<String, Arc<TimelineSnapshot>>>
{
    SNAPSHOTS.current().write_arc()
}
