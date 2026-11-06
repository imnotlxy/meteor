//! The token refresh lock for platforms where a file lock can't work.

use super::driver::{CryptoDriver, LeaseGate, LeaseStore, REFRESH_LOCK_KEY, wait_for_lease};
use matrix_sdk_base::cross_process_lock::{CrossProcessLock, CrossProcessLockConfig};
use meteor_net::{RefreshLease, RefreshLock, refresh::Acquiring};
use std::io;

/// A [`RefreshLock`] that a suspended process loses by not renewing it, which
/// is what iOS needs: there a process can stop for good with a file lock in
/// its hands. It is a lease of its own in the crypto store, under the key
/// `matrix-sdk` used for the same thing, and apart from the lease on the store
/// because a sync round holds that one while it runs into an expired token.
#[derive(Debug)]
pub struct LeaseRefreshLock {
    lock: CrossProcessLock<LeaseStore>,
    gate: LeaseGate,
}

impl RefreshLock for LeaseRefreshLock {
    fn acquire(&self) -> Acquiring<'_> {
        Box::pin(async move {
            let lease = wait_for_lease(&self.lock, &self.gate)
                .await
                .map_err(io::Error::other)?;
            Ok(Box::new(lease) as RefreshLease)
        })
    }
}

impl CryptoDriver {
    /// Needs only the store, so it is there before the [`meteor_net::Net`]
    /// that takes it.
    pub fn refresh_lock(&self) -> LeaseRefreshLock {
        let gate = self.inner.lease_gate.clone();
        let lock = CrossProcessLock::new(
            LeaseStore {
                store: self.inner.store.clone(),
                gate: gate.clone(),
            },
            REFRESH_LOCK_KEY.to_owned(),
            CrossProcessLockConfig::multi_process(self.holder().name()),
        );
        LeaseRefreshLock { lock, gate }
    }
}
