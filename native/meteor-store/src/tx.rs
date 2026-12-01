//! The transactions callers work in. Queries live in `queries/`, as methods
//! on these types.

use crate::StoreError;
use meteor_faults::crash_point;
use ruma::{OwnedRoomId, RoomId};
use rusqlite::{Connection, Transaction, TransactionBehavior};
use std::{
    collections::BTreeSet,
    ops::{Deref, DerefMut},
};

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
    listing: Listing,
}

/// What this transaction did to the rooms whose list rows the store keeps
/// (`rooms.summary` and the columns worked out from a room's events, state
/// and receipts): a row is only as good as what it comes from, so a room
/// written to without its row following is marked stale when the transaction
/// commits, as far as what was written reaches.
#[derive(Clone, Default)]
pub(crate) struct Listing {
    /// Rooms written to since their summary was last stored.
    unlisted: BTreeSet<OwnedRoomId>,
    /// Rooms whose row comes from something written here, which nobody has
    /// answered for since: neither was the row worked out, nor did who wrote
    /// say that the row is right as it stands.
    unanswered: BTreeSet<OwnedRoomId>,
    /// Of the unlisted, rooms an event of which was redacted: the stored
    /// summary may hold its words, which are to leave the disk with the
    /// event's.
    scrubbed: BTreeSet<OwnedRoomId>,
    /// Rooms whose row was worked out whole here, and whose mark as waiting
    /// for that is yet to be taken off: the write of their summary does it,
    /// or else the commit.
    worked_out: BTreeSet<OwnedRoomId>,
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
    /// Notes a write to what only the room's summary is encoded from, such
    /// as a draft: what the row holds stands.
    pub(crate) fn wrote_beside(&mut self, room_id: &RoomId) {
        if !self.listing.unlisted.contains(room_id) {
            self.listing.unlisted.insert(room_id.to_owned());
        }
    }

    /// Notes a write to what the room's row is worked out from.
    pub(crate) fn wrote_of(&mut self, room_id: &RoomId) {
        self.wrote_beside(room_id);
        if !self.listing.unanswered.contains(room_id) {
            self.listing.unanswered.insert(room_id.to_owned());
        }
    }

    /// [`Self::wrote_of`] for a redaction.
    pub(crate) fn redacted_in(&mut self, room_id: &RoomId) {
        self.wrote_of(room_id);
        if !self.listing.scrubbed.contains(room_id) {
            self.listing.scrubbed.insert(room_id.to_owned());
        }
    }

    /// The room's summary was stored as of now. Tells whether the row was
    /// worked out whole in this transaction, which that write is to record.
    pub(crate) fn listed(&mut self, room_id: &RoomId) -> bool {
        self.listing.unlisted.remove(room_id);
        self.listing.scrubbed.remove(room_id);
        self.listing.worked_out.remove(room_id)
    }

    /// The room's row was worked out whole from what this transaction sees,
    /// so it no longer waits for that, and answers for what was written here
    /// ([`Self::row_follows_writes`]). Its summary is yet to be stored.
    pub fn row_worked_out(&mut self, room_id: &RoomId) {
        self.row_follows_writes(room_id);
        if !self.listing.worked_out.contains(room_id) {
            self.listing.worked_out.insert(room_id.to_owned());
        }
    }

    /// Whether this transaction wrote to what the room's row is worked out
    /// from, with nobody answering for the row since.
    pub fn row_is_behind(&self, room_id: &RoomId) -> bool {
        self.listing.unanswered.contains(room_id)
    }

    /// Whoever wrote to the room in this transaction answers for its row: it
    /// took the writes in, or was written by hand to go with them. Without
    /// this the commit marks the row as to be worked out again
    /// ([`Staleness::Row`](crate::Staleness::Row)). A mark the row came into
    /// this transaction with stays.
    pub fn row_follows_writes(&mut self, room_id: &RoomId) {
        self.listing.unanswered.remove(room_id);
    }

    fn mark_rows_left_behind(&mut self) -> Result<(), StoreError> {
        let Listing {
            unlisted,
            unanswered,
            scrubbed,
            worked_out,
        } = std::mem::take(&mut self.listing);
        for room_id in &worked_out {
            self.read
                .connection
                .prepare_cached("UPDATE rooms SET stale = 1 WHERE room_id = ?1 AND stale = 2")?
                .execute([room_id.as_str()])?;
        }
        for room_id in &unlisted {
            let sql = match (unanswered.contains(room_id), scrubbed.contains(room_id)) {
                (true, true) => "UPDATE rooms SET summary = NULL, stale = 2 WHERE room_id = ?1",
                (true, false) => "UPDATE rooms SET stale = 2 WHERE room_id = ?1 AND stale < 2",
                (false, true) => {
                    "UPDATE rooms SET summary = NULL, stale = MAX(stale, 1) WHERE room_id = ?1"
                }
                (false, false) => "UPDATE rooms SET stale = 1 WHERE room_id = ?1 AND stale = 0",
            };
            self.read
                .connection
                .prepare_cached(sql)?
                .execute([room_id.as_str()])?;
        }
        for room_id in unanswered.difference(&unlisted) {
            self.read
                .connection
                .prepare_cached("UPDATE rooms SET stale = 2 WHERE room_id = ?1 AND stale < 2")?
                .execute([room_id.as_str()])?;
        }
        Ok(())
    }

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
        let listing = self.listing.clone();
        let done = work(self);
        let end = match done {
            Ok(_) => "RELEASE all_or_nothing",
            Err(_) => {
                // The rows it stored are taken back with the rest.
                self.listing = listing;
                "ROLLBACK TO all_or_nothing; RELEASE all_or_nothing"
            }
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
    let mut replayable = ReplayableTx {
        read: ReadTx { connection },
        listing: Listing::default(),
    };
    let value = work(&mut replayable)?;
    replayable.mark_rows_left_behind()?;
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
        let mut durable = DurableTx {
            replayable: ReplayableTx {
                read,
                listing: std::mem::take(&mut replayable.listing),
            },
        };
        let value = work(&mut durable);
        replayable.listing = durable.replayable.listing;
        value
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
