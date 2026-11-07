//! The token refresh lock for platforms where a file lock can't work.

use super::driver::{
    CryptoDriver, Holder, LeaseGate, LeaseStore, REFRESH_LOCK_KEY, wait_for_lease,
};
use matrix_sdk_common::cross_process_lock::{CrossProcessLock, CrossProcessLockConfig};
use matrix_sdk_common::cross_process_lock::{CrossProcessLockGeneration, CrossProcessLockGuard};
use matrix_sdk_crypto::store::DynCryptoStore;
use meteor_crypto_store::Fence;
use meteor_net::{HeldRefreshLock, RefreshLease, RefreshLock, refresh::Acquiring};
use std::{
    io,
    sync::{Arc, Mutex, PoisonError},
};

/// What a process knows of its lease on token refreshes. A renewal is how it
/// hears: refused, or granted under another generation after a gap in which
/// someone else had it.
#[derive(Debug, Default)]
pub(super) struct RefreshTurn(Mutex<TurnState>);

#[derive(Debug, Default)]
struct TurnState {
    generation: Option<CrossProcessLockGeneration>,
    lost: bool,
}

impl RefreshTurn {
    fn state(&self) -> std::sync::MutexGuard<'_, TurnState> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(super) fn answered(&self, taken: Option<CrossProcessLockGeneration>) {
        let mut state = self.state();
        match taken {
            Some(generation) => {
                state.lost |= state.generation.is_some_and(|known| known != generation);
                state.generation = Some(generation);
            }
            None => state.lost = true,
        }
    }

    fn begin(&self) {
        self.state().lost = false;
    }
}

struct RefreshHold {
    _lease: CrossProcessLockGuard,
    turn: Arc<RefreshTurn>,
}

impl HeldRefreshLock for RefreshHold {
    fn is_lost(&self) -> bool {
        self.turn.state().lost
    }
}

/// A [`RefreshLock`] that a suspended process loses by not renewing it, which
/// is what iOS needs: there a process can stop for good with a file lock in
/// its hands. It is a lease of its own in the crypto store, under the key
/// `matrix-sdk` used for the same thing, and apart from the lease on the store
/// because a sync round holds that one while it runs into an expired token.
#[derive(Debug)]
pub struct LeaseRefreshLock {
    lock: CrossProcessLock<LeaseStore>,
    gate: LeaseGate,
    turn: Arc<RefreshTurn>,
}

impl RefreshLock for LeaseRefreshLock {
    fn acquire(&self) -> Acquiring<'_> {
        Box::pin(async move {
            let lease = wait_for_lease(&self.lock, &self.gate, || {})
                .await
                .map_err(io::Error::other)?;
            self.turn.begin();
            let hold = RefreshHold {
                _lease: lease,
                turn: self.turn.clone(),
            };
            Ok(Box::new(hold) as RefreshLease)
        })
    }
}

impl LeaseRefreshLock {
    pub(super) fn on(
        store: Arc<DynCryptoStore>,
        gate: LeaseGate,
        fence: Arc<Fence>,
        holder: Holder,
    ) -> Self {
        let turn = Arc::new(RefreshTurn::default());
        let lock = CrossProcessLock::new(
            LeaseStore {
                store,
                gate: gate.clone(),
                fence,
                refresh_turn: Some(turn.clone()),
            },
            REFRESH_LOCK_KEY.to_owned(),
            CrossProcessLockConfig::multi_process(holder.name()),
        );
        Self { lock, gate, turn }
    }
}

impl CryptoDriver {
    /// Needs only the store, so it is there before the [`meteor_net::Net`]
    /// that takes it.
    pub fn refresh_lock(&self) -> LeaseRefreshLock {
        LeaseRefreshLock::on(
            self.inner.store.clone(),
            self.inner.lease_gate.clone(),
            self.inner.fence.clone(),
            self.holder(),
        )
    }
}
