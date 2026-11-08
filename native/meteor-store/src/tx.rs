//! The transactions callers work in. Queries live in `queries/`, as methods
//! on these types.

use crate::StoreError;
use meteor_faults::crash_point;
use rusqlite::{Connection, Transaction, TransactionBehavior};
use std::ops::{Deref, DerefMut};

/// One consistent snapshot of the database. Everything read through the same
/// `ReadTx` sees the same commit, whatever the writer does meanwhile.
pub struct ReadTx<'c> {
    pub(crate) connection: &'c Connection,
}

/// A write transaction for data the homeserver can give again, which a power
/// cut may take back after the commit together with the `pos` it came with.
/// It reads through `Deref` and sees its own writes.
///
/// Only such data can be written here. What exists nowhere else takes a
/// [`DurableTx`], and the compiler holds callers to that:
///
/// ```compile_fail
/// # async fn save(store: meteor_store::Store) {
/// store
///     .write_replayable(|tx| {
///         tx.remove_room(ruma::room_id!("!room:server"))
///     })
///     .await;
/// # }
/// ```
///
/// ```no_run
/// # async fn save(store: meteor_store::Store) {
/// store
///     .write_durable(|tx| {
///         tx.remove_room(ruma::room_id!("!room:server"))
///     })
///     .await;
/// # }
/// ```
pub struct ReplayableTx<'c> {
    read: ReadTx<'c>,
}

/// A write transaction whose commit is on disk before the caller hears of it,
/// for what no server can give back: drafts and the send queue. It can do all
/// a [`ReplayableTx`] can, and the commit makes every earlier commit durable
/// too, because the WAL is synced up to it.
pub struct DurableTx<'c> {
    replayable: ReplayableTx<'c>,
}

impl<'c> Deref for ReplayableTx<'c> {
    type Target = ReadTx<'c>;

    fn deref(&self) -> &Self::Target {
        &self.read
    }
}

impl<'c> Deref for DurableTx<'c> {
    type Target = ReplayableTx<'c>;

    fn deref(&self) -> &Self::Target {
        &self.replayable
    }
}

impl DerefMut for DurableTx<'_> {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.replayable
    }
}

impl ReplayableTx<'_> {
    /// Runs `work` as a part of this transaction that stays whole or not at
    /// all: when it fails, what it wrote is taken back and the rest of the
    /// transaction goes on without it. It is a savepoint, issued by hand as
    /// the transaction only borrows its connection.
    pub fn all_or_nothing<T>(
        &mut self,
        work: impl FnOnce(&mut Self) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.read
            .connection
            .execute_batch("SAVEPOINT all_or_nothing")?;
        let done = work(self);
        let end = match done {
            Ok(_) => "RELEASE all_or_nothing",
            Err(_) => "ROLLBACK TO all_or_nothing; RELEASE all_or_nothing",
        };
        self.read.connection.execute_batch(end)?;
        done
    }
}

/// Every write of the app passes here, so these two points cover every commit
/// without anyone instrumenting a call site.
fn commit(transaction: Transaction<'_>) -> Result<(), StoreError> {
    crash_point!("store.commit.before");
    transaction.commit()?;
    crash_point!("store.commit.after");
    Ok(())
}

pub(crate) fn run_replayable<T>(
    connection: &Connection,
    work: impl FnOnce(&mut ReplayableTx<'_>) -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    let transaction = Transaction::new_unchecked(connection, TransactionBehavior::Immediate)?;
    let value = work(&mut ReplayableTx {
        read: ReadTx { connection },
    })?;
    commit(transaction)?;
    Ok(value)
}

pub(crate) fn run_durable<T>(
    connection: &Connection,
    work: impl FnOnce(&mut DurableTx<'_>) -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    run_replayable(connection, |replayable| {
        let read = ReadTx {
            connection: replayable.connection,
        };
        work(&mut DurableTx {
            replayable: ReplayableTx { read },
        })
    })
}

pub(crate) fn run_read<T>(
    connection: &Connection,
    work: impl FnOnce(&ReadTx<'_>) -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    let snapshot = Transaction::new_unchecked(connection, TransactionBehavior::Deferred)?;
    let value = work(&ReadTx { connection })?;
    snapshot.rollback()?;
    Ok(value)
}
