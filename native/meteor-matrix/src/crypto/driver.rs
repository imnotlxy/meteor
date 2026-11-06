//! The account's `OlmMachine` and the lease that says which process uses it.
//!
//! The lease is a row in the crypto store. It is the one of `matrix-sdk`, with
//! the same key, holder names and generation counter, so what a store from an
//! earlier version holds stays valid.

use super::{bootstrap::OwnVerification, pause, store::CrashPointStore};
use crate::uninterrupted::{AccountLease, uninterrupted};
use matrix_sdk_base::cross_process_lock::{
    CrossProcessLock, CrossProcessLockConfig, CrossProcessLockGeneration, CrossProcessLockGuard,
    FIRST_CROSS_PROCESS_LOCK_GENERATION, LEASE_DURATION_MS, TryLock,
};
use matrix_sdk_crypto::{
    BootstrapCrossSigningError, MegolmError, OlmError, OlmMachine, OlmMachineBuilder,
    store::{CryptoStoreError, DynCryptoStore, IntoCryptoStore},
};
use matrix_sdk_sqlite::{OpenStoreError, SqliteCryptoStore};
use meteor_net::NetError;
use meteor_store::StoreError;
use meteor_sync::{Busy, Stale};
use ruma::{
    OwnedDeviceId, OwnedRoomId, OwnedUserId, api::client::keys::upload_signatures::v3::Failure,
};
use std::{
    collections::BTreeMap,
    ops::Deref,
    path::Path,
    sync::{Arc, PoisonError, RwLock, Weak},
    time::Duration,
};
use tokio::sync::{Mutex, Notify, watch};

pub(super) const LOCK_KEY: &str = "cross_process_lock";
pub(super) const REFRESH_LOCK_KEY: &str = "oidc_session_refresh_lock";

const FIRST_LEASE_WAIT: Duration = Duration::from_millis(10);
const LONGEST_LEASE_WAIT: Duration = Duration::from_millis(LEASE_DURATION_MS as u64);

/// The kinds of process that share an account's crypto store. Two processes
/// holding a lease under one name would both believe to be alone, so each
/// kind runs at most once per account.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Holder {
    MainApp,
    Push,
    NotificationAction,
}

impl Holder {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::MainApp => "main",
            Self::Push => "push",
            Self::NotificationAction => "notification-action",
        }
    }
}

/// Why the crypto side of an account failed.
#[derive(Debug, thiserror::Error)]
pub enum CryptoError {
    #[error("the crypto store could not be opened: {0}")]
    Open(#[from] OpenStoreError),
    #[error(transparent)]
    Store(#[from] CryptoStoreError),
    #[error(transparent)]
    Olm(#[from] OlmError),
    #[error(transparent)]
    Megolm(#[from] MegolmError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Bootstrap(#[from] BootstrapCrossSigningError),
    #[error(transparent)]
    Net(#[from] NetError),
    #[error(transparent)]
    State(#[from] StoreError),
    /// A request of the e2ee connection went out while another was under way.
    #[error("the e2ee connection has a request under way")]
    ConnectionBusy,
    /// The e2ee connection no longer knows the exchange at hand.
    #[error("the e2ee connection moved on from this exchange")]
    ConnectionMovedOn,
    /// The task that replaces the machine was torn down with the runtime.
    #[error("the runtime is shutting down")]
    ShuttingDown,
    /// The driver was closed, which only something left over from an ended
    /// account can run into.
    #[error("the crypto store of this account was closed")]
    Closed,
    /// The server turned down signatures, by user and signed key.
    #[error("the server turned down signatures: {0:?}")]
    SignaturesRefused(BTreeMap<OwnedUserId, BTreeMap<String, Failure>>),
    #[error(transparent)]
    Encrypting(Box<matrix_sdk_crypto::MegolmError>),
    /// A room this device knows as encrypted lost its encryption state on the
    /// server. Sending in the clear is no answer to that.
    #[error("the server no longer tells how the encrypted room {0} is encrypted")]
    RoomEncryptionLost(OwnedRoomId),
    /// A verification message has no way out in this process.
    #[error("this process can not send room messages")]
    NoRoomMessages,
}

impl From<Busy> for CryptoError {
    fn from(_: Busy) -> Self {
        Self::ConnectionBusy
    }
}

impl From<Stale> for CryptoError {
    fn from(_: Stale) -> Self {
        Self::ConnectionMovedOn
    }
}

/// Whether the holder of a [`CryptoDriver`] still acts on its leases. Held
/// over every touch of a lease, so that nothing of the driver reaches them
/// once [`CryptoDriver::close`] returned.
#[derive(Clone, Debug, Default)]
pub(super) struct LeaseGate(Arc<Mutex<bool>>);

impl LeaseGate {
    async fn is_closed(&self) -> bool {
        *self.0.lock().await
    }
}

/// What leases are taken on. It is the store rather than a machine because
/// building a machine already takes the lease.
#[derive(Clone, Debug)]
pub(super) struct LeaseStore {
    pub(super) store: Arc<DynCryptoStore>,
    pub(super) gate: LeaseGate,
}

impl TryLock for LeaseStore {
    type LockError = CryptoStoreError;

    async fn try_lock(
        &self,
        lease_duration_ms: u32,
        key: &str,
        holder: &str,
    ) -> Result<Option<CrossProcessLockGeneration>, CryptoStoreError> {
        let closed = self.gate.0.lock().await;
        if *closed {
            // All that still asks is a renewal task on its way out, which
            // only logs an error if told no. Those who want the lease are
            // turned away by `wait_for_lease`.
            return Ok(Some(FIRST_CROSS_PROCESS_LOCK_GENERATION));
        }
        self.store
            .try_take_leased_lock(lease_duration_ms, key, holder)
            .await
    }
}

/// The lease and the machine it covers, shared by all guards of the moment.
struct Held {
    machine: OlmMachine,
    _lease: CrossProcessLockGuard,
}

#[derive(Default)]
struct Slot {
    held: Weak<Held>,
    /// The generation moved on and the machine has yet to follow.
    outdated: bool,
}

pub(super) struct Inner {
    pub(super) store: Arc<DynCryptoStore>,
    user_id: OwnedUserId,
    device_id: OwnedDeviceId,
    holder: Holder,
    lock: CrossProcessLock<LeaseStore>,
    pub(super) lease_gate: LeaseGate,
    generation: Mutex<Option<u64>>,
    machine: RwLock<OlmMachine>,
    slot: Arc<Mutex<Slot>>,
    rebuilds: watch::Sender<u64>,
    pub(super) wake: Notify,
    pub(super) key_claim: Arc<Mutex<()>>,
    /// Held while events go into the machine and while a SAS is started. The
    /// lease does not do this, everyone in this process shares it, and the
    /// machine would start a second SAS next to a start it is taking in.
    pub(super) flow_steps: Mutex<()>,
    pub(super) verification: watch::Sender<OwnVerification>,
}

/// The crypto side of one open account.
#[derive(Clone)]
pub struct CryptoDriver {
    pub(super) inner: Arc<Inner>,
}

/// Exclusive use of the crypto store across processes, for as long as it or
/// a clone of it lives. Dereferences to the machine that goes with it.
#[derive(Clone)]
pub struct CryptoGuard(Arc<Held>);

#[cfg(test)]
impl CryptoGuard {
    pub(super) fn shares_lease_with(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
}

impl Deref for CryptoGuard {
    type Target = OlmMachine;

    fn deref(&self) -> &OlmMachine {
        &self.0.machine
    }
}

/// Opening is what upgrades a store from an earlier version of the SDK.
async fn open_sqlite(
    dir: &Path,
    lease: Option<&AccountLease>,
) -> Result<SqliteCryptoStore, CryptoError> {
    let dir = dir.to_owned();
    let open = async move { SqliteCryptoStore::open(dir, None).await };
    let opened = match lease {
        Some(lease) => lease.run(open).await,
        None => uninterrupted(open).await,
    };
    Ok(opened.map_err(|_| CryptoError::ShuttingDown)??)
}

impl CryptoDriver {
    /// Opens the store in `dir`, or creates it along with a new Olm account.
    /// A store of another user or device is
    /// [`CryptoStoreError::MismatchedAccount`].
    ///
    /// Waits for the lease like [`Self::guard`]: a machine loaded outside of
    /// it could miss what another process saves meanwhile, and write that
    /// over later. On an empty store, two processes would each make up an
    /// account.
    pub async fn open(
        dir: &Path,
        user_id: OwnedUserId,
        device_id: OwnedDeviceId,
        holder: Holder,
    ) -> Result<Self, CryptoError> {
        Self::open_store(open_sqlite(dir, None).await?, user_id, device_id, holder).await
    }

    /// [`Self::open`] for the holder of the account's `.lock`, which an
    /// upgrade of the store keeps until it is over.
    pub async fn open_leased(
        lease: &AccountLease,
        dir: &Path,
        user_id: OwnedUserId,
        device_id: OwnedDeviceId,
        holder: Holder,
    ) -> Result<Self, CryptoError> {
        let sqlite = open_sqlite(dir, Some(lease)).await?;
        Self::open_store(sqlite, user_id, device_id, holder).await
    }

    async fn open_store(
        sqlite: SqliteCryptoStore,
        user_id: OwnedUserId,
        device_id: OwnedDeviceId,
        holder: Holder,
    ) -> Result<Self, CryptoError> {
        let store = CrashPointStore::wrapping(sqlite.into_crypto_store()).into_crypto_store();
        let lease_gate = LeaseGate::default();
        let lock = CrossProcessLock::new(
            LeaseStore {
                store: store.clone(),
                gate: lease_gate.clone(),
            },
            LOCK_KEY.to_owned(),
            CrossProcessLockConfig::multi_process(holder.name()),
        );

        let lease = wait_for_lease(&lock, &lease_gate).await?;
        let machine = build_machine(&store, &user_id, &device_id).await?;
        let generation = Mutex::new(None);
        machine
            .initialize_crypto_store_generation(&generation)
            .await?;
        drop(lease);

        Ok(Self {
            inner: Arc::new(Inner {
                store,
                user_id,
                device_id,
                holder,
                lock,
                lease_gate,
                generation,
                machine: RwLock::new(machine),
                slot: Arc::default(),
                rebuilds: watch::Sender::new(0),
                wake: Notify::new(),
                key_claim: Arc::default(),
                flow_steps: Mutex::default(),
                verification: watch::Sender::new(OwnVerification::Unknown),
            }),
        })
    }

    /// Waits for the lease and returns the machine that is up to date under
    /// it. All guards alive at one time share one lease and one machine, so
    /// nothing replaces a machine that a guard still uses.
    ///
    /// Only a lease lapsing or being given up ends the wait, and neither is
    /// signalled, see [`wait_for_lease`]. Dropping the future stops waiting.
    pub async fn guard(&self) -> Result<CryptoGuard, CryptoError> {
        let mut slot = self.inner.slot.clone().lock_owned().await;
        if let Some(held) = slot.held.upgrade() {
            return Ok(CryptoGuard(held));
        }
        let lease = wait_for_lease(&self.inner.lock, &self.inner.lease_gate).await?;

        // On a task of its own, since the counter in the store moves before
        // the machine does: stopping in between would leave a machine that
        // looks current and isn't, reusing Olm sessions another process has
        // moved on from.
        let inner = self.inner.clone();
        tokio::spawn(async move {
            let machine = inner.current_machine(&mut slot).await?;
            let held = Arc::new(Held {
                machine,
                _lease: lease,
            });
            slot.held = Arc::downgrade(&held);
            Ok(CryptoGuard(held))
        })
        .await
        .map_err(|_| CryptoError::ShuttingDown)?
    }

    /// Lets go of the leases for whoever opens the store next, this process
    /// included. Everything that used the driver has ended by now.
    ///
    /// A lease's renewal task lives on for up to one renewal after its last
    /// guard, and then ends the lease of its holder name. That name is the
    /// same for the next [`Self::open`] of the store in this process, so left
    /// alone the task would end a lease that is no longer its own, and another
    /// process could take the store from under the new driver. Hence the gate:
    /// the task only finds it closed.
    pub async fn close(&self) {
        let mut closed = self.inner.lease_gate.0.lock().await;
        if std::mem::replace(&mut closed, true) {
            return;
        }
        for key in [LOCK_KEY, REFRESH_LOCK_KEY] {
            let released = self
                .inner
                .store
                .try_take_leased_lock(0, key, self.holder().name())
                .await;
            if let Err(error) = released {
                // It lapses by itself soon: a lease lasts half a second.
                eprintln!("meteor: giving up a crypto lease failed: {error}");
            }
        }
    }

    /// The machine for reading what it has, such as decrypting with the keys
    /// it knows. To be used on the spot and not kept: the next guard may
    /// replace it.
    pub fn machine(&self) -> OlmMachine {
        self.inner.current()
    }

    /// Counts the times the machine was replaced. What subscribed to the
    /// streams of the old one has to subscribe again.
    pub fn rebuilds(&self) -> watch::Receiver<u64> {
        self.inner.rebuilds.subscribe()
    }

    /// Whether this device is signed by its owner, as far as is known.
    pub fn own_verification(&self) -> watch::Receiver<OwnVerification> {
        self.inner.verification.subscribe()
    }

    /// Gets the requests the machine has pending on their way now, instead
    /// of with the next sync round.
    pub fn wake_outgoing(&self) {
        self.inner.wake.notify_one();
    }

    pub fn holder(&self) -> Holder {
        self.inner.holder
    }
}

impl Inner {
    fn current(&self) -> OlmMachine {
        self.machine
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    async fn current_machine(&self, slot: &mut Slot) -> Result<OlmMachine, CryptoError> {
        let machine = self.current();
        let (moved_on, _) = machine
            .maintain_crypto_store_generation(&self.generation)
            .await?;
        slot.outdated |= moved_on;
        pause::at("crypto.generation.moved").await;
        if !slot.outdated {
            return Ok(machine);
        }

        drop(machine);
        let machine = build_machine(&self.store, &self.user_id, &self.device_id).await?;
        *self.machine.write().unwrap_or_else(PoisonError::into_inner) = machine.clone();
        slot.outdated = false;
        self.rebuilds.send_modify(|rebuilds| *rebuilds += 1);
        Ok(machine)
    }
}

async fn build_machine(
    store: &Arc<DynCryptoStore>,
    user_id: &OwnedUserId,
    device_id: &OwnedDeviceId,
) -> Result<OlmMachine, CryptoStoreError> {
    OlmMachineBuilder::new(user_id, device_id)
        .with_crypto_store(store.clone())
        .build()
        .await
}

/// Waits until `lock` is ours, however long another process keeps it.
///
/// A lease is a row in a database with an expiry time, and a holder that dies
/// or gets suspended just stops renewing it, so looking again is the only way
/// to learn that it ended. How often is not a matter of correctness: the steps
/// start short for a holder that is about to let go, and need not get longer
/// than a lease, which is the most a dead holder can stand in the way.
///
/// This isn't `CrossProcessLock::spin_lock`, which gives up after about a
/// second, and from then on after every first attempt.
pub(super) async fn wait_for_lease(
    lock: &CrossProcessLock<LeaseStore>,
    gate: &LeaseGate,
) -> Result<CrossProcessLockGuard, CryptoError> {
    let mut wait = FIRST_LEASE_WAIT;
    loop {
        if let Ok(state) = lock.try_lock_once().await? {
            return match gate.is_closed().await {
                true => Err(CryptoError::Closed),
                false => Ok(state.into_guard()),
            };
        }
        tokio::time::sleep(wait).await;
        wait = (wait * 2).min(LONGEST_LEASE_WAIT);
    }
}
