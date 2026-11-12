//! What keeps a process that lost the lease from writing to the crypto store.
//!
//! A lease lapses when its holder stops renewing, which a suspended process
//! can't notice: it wakes up with guards that look valid and a machine older
//! than the store. Looking at the lease before saving leaves the moment
//! between the look and the commit, in which it can be suspended all the same.
//! So the look is part of the commit: every write of the store runs in a
//! transaction that holds SQLite's write lock from the start, and rolls back
//! unless the lease row still names the turn this process took. Nobody can
//! take the lease between the look and the commit, as that takes the same
//! lock.
//!
//! Olm changes and the to-device token are one `save_changes`, so a refused
//! commit loses neither alone. The machine that made them is ahead of the
//! store by then, and only goes on after [`Fence::begin_turn`] replaced it.
//!
//! A lease that can't be read is neither held nor lost. Nothing is saved then
//! either, but the failure stays what it is instead of passing for a takeover.
//!
//! A process that never took the lease saves nothing either, however sure it
//! is that nobody else is at the store: what it would save is what it read
//! while the holder went on writing. Opening and upgrading the file is not
//! saving, and the machine of a lease holder is only built under the lease.
//! Only a store opened with [`crate::OlmStore::open_alone`], which no other
//! process opens, writes without one.

use crate::error::{LeaseFault, StoreError};
use rusqlite::{Connection, OptionalExtension};
use std::sync::{Mutex, MutexGuard, PoisonError};

/// The key of the lease on the store, the one `matrix-sdk` used, so what a
/// store from an earlier version holds stays valid.
pub const LOCK_KEY: &str = "cross_process_lock";

/// One lease taken under the holder's name, as the store numbers them.
#[derive(Debug)]
struct Turn {
    generation: u64,
    /// The store moved on from what this holder's machine knows.
    lost: bool,
    /// Why a commit of this turn was stopped without an answer from the lease,
    /// after which the machine is ahead of the store just the same.
    fault: Option<LeaseFault>,
}

/// The turn the holder of one open store took on it.
#[derive(Debug)]
pub struct Fence {
    holder: String,
    alone: bool,
    turn: Mutex<Option<Turn>>,
}

impl Fence {
    pub(crate) fn new(holder: &str) -> Self {
        Self {
            holder: holder.to_owned(),
            alone: false,
            turn: Mutex::default(),
        }
    }

    /// For a store no other process opens, which needs no lease.
    pub(crate) fn alone(holder: &str) -> Self {
        Self {
            alone: true,
            ..Self::new(holder)
        }
    }

    pub(crate) fn holder(&self) -> &str {
        &self.holder
    }

    fn turn(&self) -> MutexGuard<'_, Option<Turn>> {
        self.turn.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The lease is the holder's under `generation`. A lease can also come
    /// back to a renewal after a gap, with the store changed in between and
    /// old guards still around, which is why this alone settles nothing.
    pub fn lease_taken(&self, generation: u64) {
        let mut turn = self.turn();
        match turn.as_mut() {
            Some(turn) => {
                turn.lost |= turn.generation != generation;
                turn.generation = generation;
            }
            None => {
                *turn = Some(Turn {
                    generation,
                    lost: false,
                    fault: None,
                });
            }
        }
    }

    /// Someone else has the lease, which is how a renewal hears it lost it.
    pub fn lease_refused(&self) {
        if let Some(turn) = self.turn().as_mut() {
            turn.lost = true;
        }
    }

    /// A save the machine counts as done never reached the store, which
    /// leaves the machine ahead of it just like a commit the lease refused.
    pub(crate) fn save_abandoned(&self) {
        self.lease_refused();
    }

    pub fn is_lost(&self) -> bool {
        self.turn().as_ref().is_some_and(|turn| turn.lost)
    }

    /// Why this turn saves nothing any more, if it is not that it was lost.
    pub fn fault(&self) -> Option<LeaseFault> {
        self.turn().as_ref().and_then(|turn| turn.fault.clone())
    }

    /// To be called with the lease just taken and no guard left of an earlier
    /// turn. `true` if the machine has to be replaced before anything else.
    pub fn begin_turn(&self) -> bool {
        self.turn().as_mut().is_some_and(|turn| {
            let faulted = turn.fault.take().is_some();
            std::mem::take(&mut turn.lost) || faulted
        })
    }

    /// The holder is done with the store and what it knew of it.
    pub fn forget(&self) {
        *self.turn() = None;
    }

    /// To be asked in the transaction that is about to commit, which sees what
    /// the last commit left. A process that took no lease, or is done with
    /// it, claims nothing to write under.
    pub(crate) fn check_commit(&self, transaction: &Connection) -> Result<(), StoreError> {
        let mut turn = self.turn();
        let Some(turn) = turn.as_mut() else {
            return match self.alone {
                true => Ok(()),
                false => Err(StoreError::LeaseNotTaken),
            };
        };
        if let Some(fault) = &turn.fault {
            return Err(fault.clone().into());
        }
        if turn.lost {
            return Err(StoreError::LeaseLost);
        }
        let current = lease_row(transaction).map_err(|error| {
            let fault = LeaseFault::from(error);
            turn.fault = Some(fault.clone());
            fault
        })?;
        let allowed = current.is_some_and(|(holder, generation)| {
            holder == self.holder && generation == turn.generation
        });
        turn.lost = !allowed;
        match allowed {
            true => Ok(()),
            false => Err(StoreError::LeaseLost),
        }
    }
}

fn lease_row(connection: &Connection) -> rusqlite::Result<Option<(String, u64)>> {
    connection
        .prepare_cached("SELECT holder, generation FROM lease_locks WHERE key = ?1")?
        .query_row([LOCK_KEY], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()
}

#[cfg(test)]
mod tests {
    use super::Fence;

    #[test]
    fn a_lease_that_came_back_in_another_generation_was_lost_in_between() {
        let fence = Fence::new("holder");
        fence.lease_taken(1);
        assert!(!fence.is_lost());

        fence.lease_taken(2);

        assert!(fence.is_lost());
        assert!(fence.begin_turn());
        assert!(!fence.is_lost());
        assert!(!fence.begin_turn());
    }

    #[test]
    fn a_renewal_in_the_same_generation_loses_nothing() {
        let fence = Fence::new("holder");
        fence.lease_taken(1);

        fence.lease_taken(1);

        assert!(!fence.is_lost());
    }

    #[test]
    fn a_refused_renewal_is_lost() {
        let fence = Fence::new("holder");
        fence.lease_taken(1);

        fence.lease_refused();

        assert!(fence.is_lost());
    }
}
