//! The published message-list snapshots of one account, which Dart reads
//! synchronously: readers take a brief read lock to clone the `Arc`, then walk
//! the snapshot without any lock.

use std::{
    collections::HashMap,
    sync::{Arc, PoisonError, RwLock},
};

pub struct TimelineSnapshot {
    pub revision: u64,
    pub items: Vec<Arc<SnapshotItem>>,
    /// The index in `items` of the oldest unread message.
    pub read_marker_index: Option<usize>,
}

pub struct SnapshotItem {
    /// Equal stamps guarantee equal payloads, so Dart can skip decoding.
    pub revision: u64,
    pub message_id: String,
    /// JSON of the `ChatMessageData`.
    pub encoded: Vec<u8>,
}

/// At most one snapshot per timeline, under its key: a room ID, or the key of
/// a thread timeline.
#[derive(Default)]
pub struct TimelineSnapshots(RwLock<HashMap<String, Arc<TimelineSnapshot>>>);

impl TimelineSnapshots {
    pub fn current(&self, timeline_key: &str) -> Option<Arc<TimelineSnapshot>> {
        self.0
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .get(timeline_key)
            .cloned()
    }

    pub fn publish(&self, timeline_key: String, snapshot: Arc<TimelineSnapshot>) {
        self.0
            .write()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(timeline_key, snapshot);
    }

    pub fn remove(&self, timeline_key: &str) {
        self.0
            .write()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(timeline_key);
    }

    pub fn keys(&self) -> Vec<String> {
        self.0
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .keys()
            .cloned()
            .collect()
    }

    pub(super) fn clear(&self) {
        self.0
            .write()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
    }
}
