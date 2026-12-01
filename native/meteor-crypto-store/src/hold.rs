//! What keeps the lease from going to another process between two guards of
//! its holder.
//!
//! A lease is free the moment its holder stops renewing it, and whoever takes
//! it next leaves the holder with a machine older than the store, to be
//! loaded anew. That is fine for everything the store holds, and the end of
//! what only the machine's memory holds, which is a verification under way.
//! So for as long as one can go on, its process keeps a hold: a row next to
//! the lease that turns the other holders away from it.
//!
//! The hold is written through the fence, so it only ever comes to be while
//! the lease row names the turn of the machine it is for, and from then on
//! nobody else gets to change that row. Its holder ends it, also by opening
//! the store again.
//!
//! A holder that died can do neither, so a hold only counts for
//! [`LeaseHold::LIFETIME`] past the last time its holder wrote it, and a
//! holder that lives writes it again well within that, for as long as it has
//! a use for it. How long that is has nothing to do with how long a
//! verification takes: it is how long the others wait for a process that is
//! gone, or does not get to run. It is counted on the clock nothing sets, see
//! [`crate::clock`]. That one starts over with the device, which no holder
//! lives through, so a hold that would end later than one written now is
//! from before and counts no more.

use crate::{
    clock::Clock,
    error::{Result, StoreError},
    fence::LOCK_KEY,
    store::OlmStore,
};
use rusqlite::params;
use std::time::Duration;

/// A row of the lease table that no lease is taken under. Its `expiration`
/// is on the clock of holds, not that of leases.
pub(crate) const HOLD_KEY: &str = "lease_hold";

/// Where the `expiration` of a hold lies while it counts.
pub(crate) struct HoldSpan {
    pub(crate) earliest: u64,
    pub(crate) latest: u64,
}

impl HoldSpan {
    pub(crate) fn at(clock: &dyn Clock) -> Self {
        let earliest = clock.uptime();
        let lifetime = u64::try_from(LeaseHold::LIFETIME.as_millis()).unwrap_or(u64::MAX);
        Self {
            earliest,
            // SQLite keeps integers signed.
            latest: earliest.saturating_add(lifetime).min(i64::MAX as u64),
        }
    }
}

/// The hold of one open store's holder on its lease.
#[derive(Clone, Debug)]
pub struct LeaseHold {
    store: OlmStore,
    holder: String,
}

impl LeaseHold {
    pub(crate) fn new(store: OlmStore, holder: &str) -> Self {
        Self {
            store,
            holder: holder.to_owned(),
        }
    }

    /// How long the others wait for a holder that stopped writing its hold.
    pub const LIFETIME: Duration = Duration::from_secs(10 * 60);

    /// Turns other holders away from the lease for [`Self::LIFETIME`] from
    /// now, or until [`Self::end`]. [`StoreError::LeaseLost`] if the lease is
    /// not the one this holder's machine was loaded under, which leaves no
    /// hold.
    pub async fn keep(&self) -> Result<()> {
        let holder = self.holder.clone();
        let expiration = HoldSpan::at(self.store.clock()).latest;
        self.store
            .write(move |transaction| {
                let kept = transaction
                    .prepare_cached(
                        "INSERT INTO lease_locks (key, holder, expiration)
                         SELECT ?1, holder, ?2 FROM lease_locks
                         WHERE key = ?3 AND holder = ?4
                         ON CONFLICT (key) DO UPDATE SET
                             holder = excluded.holder,
                             expiration = excluded.expiration",
                    )?
                    .execute(params![HOLD_KEY, expiration, LOCK_KEY, holder])?;
                match kept {
                    0 => Err(StoreError::LeaseLost),
                    _ => Ok(()),
                }
            })
            .await
    }

    /// Whether another holder has the lease on the store or a hold on it
    /// right now, which may be different the next moment: taking the lease is
    /// the only way to know. For saving the work that leads up to taking it.
    pub async fn lease_is_with_another(&self) -> Result<bool> {
        let holder = self.holder.clone();
        let now = self.store.clock().wall();
        let hold_until = HoldSpan::at(self.store.clock());
        self.store
            .read(move |connection| {
                Ok(connection
                    .prepare_cached(
                        "SELECT EXISTS (
                             SELECT 1 FROM lease_locks
                             WHERE holder != ?1 AND (
                                 (key = ?2 AND expiration > ?3)
                                 OR (key = ?4 AND expiration BETWEEN ?5 AND ?6)
                             )
                         )",
                    )?
                    .query_row(
                        params![
                            holder,
                            LOCK_KEY,
                            now,
                            HOLD_KEY,
                            hold_until.earliest,
                            hold_until.latest
                        ],
                        |row| row.get(0),
                    )?)
            })
            .await
    }

    /// Ends the lease on `key` if it is this holder's, for a holder that is
    /// done with the store. Taking the lease for no time would do as well,
    /// but it also takes a lease that is free, and has the holder before
    /// load its machine anew over nothing.
    ///
    /// Not synced, like taking it: a power cut that takes this back leaves a
    /// lease that runs out by itself, of a holder that is no more.
    pub async fn give_up_lease(&self, key: &str) -> Result<()> {
        let (key, holder) = (key.to_owned(), self.holder.clone());
        self.store
            .write_lease(move |transaction| {
                transaction
                    .prepare_cached(
                        "UPDATE lease_locks SET expiration = 0 WHERE key = ?1 AND holder = ?2",
                    )?
                    .execute(params![key, holder])?;
                Ok(())
            })
            .await
    }

    /// Outside of the fence like taking a lease: it takes nothing from
    /// anyone, and a holder that lost its turn has all the more reason to let
    /// the others in. Synced, unlike giving up a lease: a hold that came back
    /// with a power cut would be in the way for what is left of its lifetime.
    pub async fn end(&self) -> Result<()> {
        let holder = self.holder.clone();
        self.store
            .write_unfenced(move |transaction| {
                transaction
                    .prepare_cached("DELETE FROM lease_locks WHERE key = ?1 AND holder = ?2")?
                    .execute(params![HOLD_KEY, holder])?;
                Ok(())
            })
            .await
    }
}
