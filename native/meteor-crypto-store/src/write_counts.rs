//! What an open store wrote, for tests of what work costs in commits and in
//! syncs of the log.

use crate::{connections::Commit, error::Result};
use rusqlite::Connection;
use std::{
    ops::Sub,
    sync::atomic::{AtomicU64, Ordering},
};

const FULL: i64 = 2;

/// What a transaction about to commit is going to write.
pub(crate) struct Committing {
    changed: bool,
    synced: bool,
}

impl Committing {
    /// The level is asked of SQLite rather than taken from what the
    /// transaction was meant to run at.
    pub(crate) fn of(transaction: &Connection, changes_before: u64) -> Result<Self> {
        let level: i64 = transaction.pragma_query_value(None, "synchronous", |row| row.get(0))?;
        Ok(Self {
            changed: transaction.total_changes() != changes_before,
            synced: level == FULL,
        })
    }
}

/// The write transactions of one open store.
#[derive(Debug, Default)]
pub(crate) struct WriteCounts {
    transactions: AtomicU64,
    lease_commits: AtomicU64,
    data_commits: AtomicU64,
    synced_commits: AtomicU64,
    synced_lease_commits: AtomicU64,
}

/// What an open store wrote up to one moment, or between two, see
/// [`crate::OlmStore::write_cost`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct WriteCost {
    /// Write transactions that committed, with or without a change.
    pub transactions: u64,
    /// Commits that changed nothing but a lease.
    pub lease_commits: u64,
    /// Commits that changed anything else.
    pub data_commits: u64,
    /// Commits of either kind that synced the log, which a commit without a
    /// change never does.
    pub synced_commits: u64,
    /// Those of [`Self::synced_commits`] that only changed a lease.
    pub synced_lease_commits: u64,
}

impl Sub for WriteCost {
    type Output = Self;

    fn sub(self, earlier: Self) -> Self {
        Self {
            transactions: self.transactions - earlier.transactions,
            lease_commits: self.lease_commits - earlier.lease_commits,
            data_commits: self.data_commits - earlier.data_commits,
            synced_commits: self.synced_commits - earlier.synced_commits,
            synced_lease_commits: self.synced_lease_commits - earlier.synced_lease_commits,
        }
    }
}

impl WriteCounts {
    pub(crate) fn so_far(&self) -> WriteCost {
        WriteCost {
            transactions: self.transactions.load(Ordering::Relaxed),
            lease_commits: self.lease_commits.load(Ordering::Relaxed),
            data_commits: self.data_commits.load(Ordering::Relaxed),
            synced_commits: self.synced_commits.load(Ordering::Relaxed),
            synced_lease_commits: self.synced_lease_commits.load(Ordering::Relaxed),
        }
    }

    pub(crate) fn committed(&self, kind: Commit, committing: Committing) {
        self.transactions.fetch_add(1, Ordering::Relaxed);
        if !committing.changed {
            return;
        }
        let of_a_lease = kind == Commit::Unsynced;
        match of_a_lease {
            true => &self.lease_commits,
            false => &self.data_commits,
        }
        .fetch_add(1, Ordering::Relaxed);
        if committing.synced {
            self.synced_commits.fetch_add(1, Ordering::Relaxed);
            if of_a_lease {
                self.synced_lease_commits.fetch_add(1, Ordering::Relaxed);
            }
        }
    }
}
