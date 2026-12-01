//! Who in this process has a lease, and the task that keeps it while they do.
//!
//! Everyone in the process who has the lease at one time shares one taking
//! of it. A task renews it for as long as one of them is left and gives it
//! up as soon as the last is gone, as another process may be waiting for it
//! with a notification to show.
//!
//! None of this keeps two processes from writing: that is the
//! [`Fence`](meteor_crypto_store::Fence), which asks the row of the lease in
//! the transaction of every write, whatever this task believes. A renewal
//! that comes late, or never, because the process was slow, suspended or
//! killed, only lets the lease run out, and whoever takes it then ends the
//! turn of this process. So how often to renew is a matter of how seldom a
//! process that runs loses its turn, and of nothing else.

use super::{
    driver::{
        LEASE_DECISION_AWAITED, LEASE_LEFT_TAKEN, LEASE_RENEWING, LEASE_UNUSED, LeaseStore,
        lease_of,
    },
    pause,
};
use matrix_sdk_common::cross_process_lock::LEASE_DURATION_MS;
use matrix_sdk_crypto::store::CryptoStoreError;
use std::{
    io,
    sync::{Arc, Mutex as StdMutex, PoisonError, Weak},
    time::Duration,
};
use tokio::sync::{Mutex, Notify};

/// How long a lease lasts past the last time its holder took or renewed it,
/// which is how long the others wait for a holder that was killed or
/// suspended. It is the SDK's, as it was before the lease got a lock of
/// Meteor's own.
pub(super) const LEASE_MS: u32 = LEASE_DURATION_MS;

/// A renewal may come three times this late before the lease runs out on a
/// holder that is only slow. The SDK renewed ten times per lease, each time
/// with a write that synced the log.
const RENEWAL: Duration = Duration::from_millis(LEASE_MS as u64 / 4);

/// Shared by those who have the lease. The last one to go wakes the task
/// that gives it up.
struct Taking {
    over: Arc<Notify>,
}

impl Drop for Taking {
    fn drop(&mut self) {
        self.over.notify_one();
    }
}

/// The lease is taken, and renewed while the process runs, for as long as
/// this or a clone of it lives.
#[derive(Clone)]
pub(super) struct LeaseGuard(#[allow(dead_code)] Arc<Taking>);

impl std::fmt::Debug for LeaseGuard {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("LeaseGuard").finish()
    }
}

struct Shared {
    leases: LeaseStore,
    key: String,
    holder: String,
    /// Held over every decision on whether the lease is in use, and over the
    /// write that follows from it, so that neither giving it up nor renewing
    /// it for a taking that ended comes after taking it again.
    deciding: Mutex<()>,
    /// The taking that is in use, if any is.
    current: StdMutex<Weak<Taking>>,
    /// How many tasks are at keeping a lease of this lock, for a test that
    /// counts what they write.
    #[cfg(test)]
    keeping: tokio::sync::watch::Sender<usize>,
}

impl Shared {
    fn current(&self) -> Weak<Taking> {
        self.current
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    fn named(&self) -> String {
        lease_of(&self.leases.fence, &self.key)
    }

    /// Renews the lease of `taking` until nobody has it any more, and gives
    /// it up then. Holds no part of `taking` itself.
    ///
    /// Whether to renew is decided and written under the same lock as
    /// whether to give up. A renewal written after that lock was let go
    /// could come after the next taking began and ended, and would leave the
    /// lease taken with nobody left to give it up.
    async fn keep(&self, taking: Weak<Taking>, over: Arc<Notify>) {
        let mut failing = false;
        loop {
            tokio::select! {
                biased;
                () = over.notified() => {}
                () = tokio::time::sleep(RENEWAL) => {}
            }
            if taking.strong_count() == 0 {
                pause::at_of(LEASE_UNUSED, || self.named()).await;
            }
            let deciding = self.deciding.lock().await;
            if taking.strong_count() == 0 {
                // A taking that followed this one has a task of its own,
                // and its lease is not this one's to end.
                if Weak::ptr_eq(&self.current(), &taking) {
                    // Whoever wants the lease next finds out by asking.
                    let given_up = self.leases.try_lock(0, &self.key, &self.holder);
                    let _ = given_up.await;
                    return;
                }
                drop(deciding);
                pause::at_of(LEASE_LEFT_TAKEN, || self.named()).await;
                return;
            }
            pause::at_of(LEASE_RENEWING, || self.named()).await;
            let renewed = match pause::fails_of(LEASE_RENEWING, || self.named()) {
                true => Err(CryptoStoreError::backend(io::Error::other(
                    "a test has this renewal fail",
                ))),
                false => {
                    self.leases
                        .try_lock(LEASE_MS, &self.key, &self.holder)
                        .await
                }
            };
            drop(deciding);
            match renewed {
                Ok(Some(_)) => failing = false,
                // Another process has the lease, which the fence was told.
                // Those who share this taking learn it from their writes.
                Ok(None) => return,
                // Nobody was told anything, so those who share this taking
                // go on, and giving up on them would only let the lease run
                // out under them. The next renewal may well get through.
                Err(error) => {
                    if !std::mem::replace(&mut failing, true) {
                        eprintln!("meteor: renewing a crypto lease failed: {error}");
                    }
                }
            }
        }
    }
}

/// One lease of the crypto store as this process takes it.
#[derive(Clone)]
pub(super) struct LeaseLock(Arc<Shared>);

impl std::fmt::Debug for LeaseLock {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("LeaseLock")
            .field("key", &self.0.key)
            .field("holder", &self.0.holder)
            .finish_non_exhaustive()
    }
}

impl LeaseLock {
    pub(super) fn new(leases: LeaseStore, key: &str, holder: &str) -> Self {
        Self(Arc::new(Shared {
            leases,
            key: key.to_owned(),
            holder: holder.to_owned(),
            deciding: Mutex::default(),
            current: StdMutex::default(),
            #[cfg(test)]
            keeping: tokio::sync::watch::Sender::new(0),
        }))
    }

    /// The lease if it is this process's already or free right now, `None`
    /// if another process has it.
    pub(super) async fn try_take(&self) -> Result<Option<LeaseGuard>, CryptoStoreError> {
        let shared = &self.0;
        let _deciding = match shared.deciding.try_lock() {
            Ok(deciding) => deciding,
            Err(_) => {
                pause::at_of(LEASE_DECISION_AWAITED, || shared.named()).await;
                shared.deciding.lock().await
            }
        };
        if let Some(taking) = shared.current().upgrade() {
            return Ok(Some(LeaseGuard(taking)));
        }
        let taken = shared
            .leases
            .try_lock(LEASE_MS, &shared.key, &shared.holder)
            .await?;
        if taken.is_none() {
            return Ok(None);
        }
        let over = Arc::new(Notify::new());
        let taking = Arc::new(Taking { over: over.clone() });
        *shared
            .current
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Arc::downgrade(&taking);
        let (keeper, kept) = (shared.clone(), Arc::downgrade(&taking));
        #[cfg(test)]
        keeper.keeping.send_modify(|keeping| *keeping += 1);
        tokio::spawn(async move {
            keeper.keep(kept, over).await;
            #[cfg(test)]
            keeper.keeping.send_modify(|keeping| *keeping -= 1);
        });
        Ok(Some(LeaseGuard(taking)))
    }

    /// Returns once no task keeps a lease of this lock. With no guard left
    /// that is when the lease is given up, or was found taken again or with
    /// another process, and nothing more is written for it. Unlike a look at
    /// the lease in the file, this is neither early, for a lease that ran
    /// out by itself, nor ahead of the count of what giving it up wrote.
    #[cfg(test)]
    pub(super) async fn settled(&self) {
        let mut keeping = self.0.keeping.subscribe();
        // The sender lives in `self`, so the wait cannot fail.
        let _ = keeping.wait_for(|keeping| *keeping == 0).await;
    }
}
