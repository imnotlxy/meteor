//! Locks taken per room or per user, kept only while someone holds them, and
//! turns taken in the order writes are issued.

use std::{
    borrow::Borrow,
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex, PoisonError, Weak},
};

/// One lock per key. Locks nobody holds or waits for any more are dropped on
/// the way, so only the keys in use are remembered.
pub struct KeyedLocks<K>(Mutex<BTreeMap<K, Weak<tokio::sync::Mutex<()>>>>);

impl<K> Default for KeyedLocks<K> {
    fn default() -> Self {
        Self(Mutex::default())
    }
}

impl<K: Ord> KeyedLocks<K> {
    pub(crate) fn of<Q>(&self, key: &Q) -> Arc<tokio::sync::Mutex<()>>
    where
        K: Borrow<Q>,
        Q: Ord + ToOwned<Owned = K> + ?Sized,
    {
        let mut locks = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        locks.retain(|_, lock| lock.strong_count() > 0);
        if let Some(lock) = locks.get(key).and_then(Weak::upgrade) {
            return lock;
        }
        let lock = Arc::default();
        locks.insert(key.to_owned(), Arc::downgrade(&lock));
        lock
    }

    #[cfg(test)]
    pub(super) fn remembered(&self) -> usize {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).len()
    }
}

/// Runs writes one after the other in the order they were issued, which
/// a lock taken once the write has started can't promise: commands start on
/// whichever worker is free. A write takes its [`Turn`] as it is issued and
/// waits for it before reading what it changes.
#[derive(Default)]
pub struct IssueOrder(Arc<tokio::sync::watch::Sender<Queue>>);

#[derive(Default)]
struct Queue {
    next: u64,
    /// Issued and neither done nor given up.
    waiting: BTreeSet<u64>,
}

/// A place in an [`IssueOrder`], given up when dropped, whether or not its
/// turn came.
pub struct Turn {
    id: u64,
    queue: Arc<tokio::sync::watch::Sender<Queue>>,
}

impl IssueOrder {
    pub fn take_turn(&self) -> Turn {
        let mut id = 0;
        self.0.send_modify(|queue| {
            id = queue.next;
            queue.next += 1;
            queue.waiting.insert(id);
        });
        Turn {
            id,
            queue: self.0.clone(),
        }
    }
}

impl Turn {
    /// Returns once every turn issued before this one is over.
    pub async fn wait(&self) {
        let mut queue = self.queue.subscribe();
        // The sender is in `self`, so the channel can't close.
        let _ = queue
            .wait_for(|queue| queue.waiting.first() == Some(&self.id))
            .await;
    }
}

impl Drop for Turn {
    fn drop(&mut self) {
        self.queue.send_modify(|queue| {
            queue.waiting.remove(&self.id);
        });
    }
}

#[cfg(test)]
#[path = "locks_tests.rs"]
mod tests;
