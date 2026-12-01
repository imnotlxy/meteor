//! The account's `OlmMachine` and the lease that says which process uses it.
//!
//! The lease is a row in the crypto store. It is the one of `matrix-sdk`, with
//! the same key, holder names and generation counter, so what a store from an
//! earlier version holds stays valid.

use super::{
    bootstrap::OwnVerification,
    catch_up::CatchUp,
    early_dones::EarlyDones,
    handover::{self, HANDED_OVER, SENT_TO_THE_APP, is_verification},
    key_queries::KeyQueries,
    lease_lock::{LEASE_MS, LeaseGuard, LeaseLock},
    outgoing, pause,
    reader_store::{ReaderStore, Unsaved},
    refresh_lock::{LeaseRefreshLock, RefreshTurn},
    store::CrashPointStore,
};
use crate::uninterrupted::{AccountLease, uninterrupted};
use matrix_sdk_common::cross_process_lock::{
    CrossProcessLockGeneration, FIRST_CROSS_PROCESS_LOCK_GENERATION,
};
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use matrix_sdk_crypto::{
    BootstrapCrossSigningError, DecryptionSettings, EncryptionSyncChanges, MegolmError, OlmError,
    OlmMachine, OlmMachineBuilder, TrustRequirement,
    store::{CryptoStoreError, DynCryptoStore, IntoCryptoStore, types::RoomKeyInfo},
};
use meteor_crypto_store::{
    BetweenSyncs, Clock, CustomEdit, Fence, LeaseHold, OlmStore, StoreError as OlmStoreError,
    SystemClock,
};
use meteor_faults::crash_point;
use meteor_net::{Net, NetError, SendOptions};
use meteor_store::StoreError;
use meteor_sync::{Busy, Stale};
use ruma::{
    OneTimeKeyAlgorithm, OwnedDeviceId, OwnedRoomId, OwnedUserId, UInt,
    api::client::{keys::upload_signatures::v3::Failure, sync::sync_events::DeviceLists},
    events::AnyToDeviceEvent,
    serde::Raw,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::Deref,
    path::Path,
    sync::{Arc, LazyLock, Mutex as StdMutex, PoisonError, RwLock, Weak},
    time::Duration,
};
use tokio::{
    runtime::Handle,
    sync::{Mutex, Notify, watch},
};
use tokio_util::sync::{CancellationToken, DropGuard};

pub(super) use meteor_crypto_store::LOCK_KEY;
pub(super) const REFRESH_LOCK_KEY: &str = "oidc_session_refresh_lock";
/// Where a holder took a lease or renewed it, for the lease that
/// [`lease_of`] names.
pub(super) const LEASE_TAKEN: &str = "crypto.lease.taken";
/// Where the task that renews a lease gave it up, which it does once the
/// last guard under it ended, for the lease that [`lease_of`] names.
pub(super) const LEASE_GIVEN_UP: &str = "crypto.lease.given_up";
/// Where the task that renews a lease finds its last guard gone, before it
/// looks whether the lease is still its own to give up, for the lease that
/// [`lease_of`] names.
pub(super) const LEASE_UNUSED: &str = "crypto.lease.unused";
/// Where the task that renews a lease ended without giving it up, as the
/// lease was taken again before it got to, for the lease that [`lease_of`]
/// names.
pub(super) const LEASE_LEFT_TAKEN: &str = "crypto.lease.left_taken";
/// Where the task that renews a lease found it in use and is about to write
/// it again, for the lease that [`lease_of`] names.
pub(super) const LEASE_RENEWING: &str = "crypto.lease.renewing";
/// Where someone who wants a lease waits for the task that renews it, or for
/// another who wants it, to be done deciding and writing, for the lease that
/// [`lease_of`] names.
pub(super) const LEASE_DECISION_AWAITED: &str = "crypto.lease.decision_awaited";
/// Where `OlmMachine` keeps the counter of [`CryptoDriver::machine_is_current`].
const GENERATION_KEY: &str = "generation-counter";

/// How often a hold in use is written again. Each time gives it its whole
/// lifetime from then, so this only has to be well within that: a process
/// that stops running, dead or suspended, is what the lifetime is for.
const HOLD_RENEWAL: Duration = Duration::from_secs(LeaseHold::LIFETIME.as_secs() / 10);

const FIRST_LEASE_WAIT: Duration = Duration::from_millis(10);
const LONGEST_LEASE_WAIT: Duration = Duration::from_millis(LEASE_MS as u64);

/// The kinds of process that share an account's crypto store. Two processes
/// holding a lease under one name would both believe to be alone, so each
/// kind runs at most once per account.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Holder {
    MainApp,
    Push,
    NotificationAction,
    /// A share extension. The system may run several of them, one per app
    /// that shares, so each goes by a name of its own.
    Share,
}

static SHARE_HOLDER: LazyLock<String> = LazyLock::new(|| format!("share-{}", std::process::id()));

impl Holder {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::MainApp => "main",
            Self::Push => "push",
            Self::NotificationAction => "notification-action",
            Self::Share => &SHARE_HOLDER,
        }
    }
}

/// Why the crypto side of an account failed.
#[derive(Debug, thiserror::Error)]
pub enum CryptoError {
    #[error("the crypto store could not be opened: {0}")]
    Open(#[from] OlmStoreError),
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
    /// The private keys of the identity a reset just made are not, or no
    /// longer, the ones in the crypto store.
    #[error("this device does not hold the encryption identity it just made")]
    NewIdentityNotHeld,
    /// The server turned down signatures, by user and signed key.
    #[error("the server turned down signatures: {0:?}")]
    SignaturesRefused(BTreeMap<OwnedUserId, BTreeMap<String, Failure>>),
    #[error(transparent)]
    Encrypting(Box<matrix_sdk_crypto::MegolmError>),
    /// A room this device knows as encrypted lost its encryption state on the
    /// server. Sending in the clear is no answer to that.
    #[error("the server no longer tells how the encrypted room {0} is encrypted")]
    RoomEncryptionLost(OwnedRoomId),
    /// The secrets another device handed over at login are not ones to keep.
    #[error("the secrets of the login could not be taken over: {0}")]
    LoginSecrets(#[from] matrix_sdk_crypto::SecretImportError),
    /// A verification message has no way out in this process.
    #[error("this process can not send room messages")]
    NoRoomMessages,
    /// What a sync brought could not be saved, so the store is behind the
    /// machine, which is loaded anew before anything else, as after
    /// [`Self::Outrun`]. Unlike that, it is a failure of this process to
    /// wait out.
    #[error("what a sync brought could not be saved: {0}")]
    Unsaved(#[source] Box<CryptoError>),
    /// The store holds what another process wrote after this one lost its
    /// lease, which only a machine loaded anew can go on from. Guards of the
    /// lost turn have to end for that, see [`CryptoDriver::outrun_settled`].
    #[error("another process took over the crypto store")]
    Outrun,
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
    pub(super) fence: Arc<Fence>,
    pub(super) refresh_turn: Option<Arc<RefreshTurn>>,
}

impl LeaseStore {
    /// Takes the lease on `key` for `lease_duration_ms` from now if it is
    /// free or `holder`'s already, and tells the turn what came of it. No
    /// time gives a lease up.
    pub(super) async fn try_lock(
        &self,
        lease_duration_ms: u32,
        key: &str,
        holder: &str,
    ) -> Result<Option<CrossProcessLockGeneration>, CryptoStoreError> {
        let closed = self.gate.0.lock().await;
        if *closed {
            // All that still asks is the task of a lease on its way out.
            // Those who want the lease are turned away by `wait_for_lease`.
            return Ok(Some(FIRST_CROSS_PROCESS_LOCK_GENERATION));
        }
        let taken = self
            .store
            .try_take_leased_lock(lease_duration_ms, key, holder)
            .await?;
        match &self.refresh_turn {
            Some(turn) => turn.answered(taken),
            None => match taken {
                Some(generation) => self.fence.lease_taken(generation),
                None => self.fence.lease_refused(),
            },
        }
        let point = match lease_duration_ms {
            0 => LEASE_GIVEN_UP,
            _ => LEASE_TAKEN,
        };
        pause::at_of(point, || lease_of(&self.fence, key)).await;
        Ok(taken)
    }
}

/// Names the lease `key` taken through the open store behind `fence`, for
/// the pauses of a test: each open store has a fence of its own.
pub(super) fn lease_of(fence: &Arc<Fence>, key: &str) -> String {
    format!("{:p} {key}", Arc::as_ptr(fence))
}

/// The lease and the machine it covers, shared by all guards of the moment.
struct Held {
    machine: OlmMachine,
    _lease: LeaseGuard,
    ended: Arc<Notify>,
}

impl Drop for Held {
    fn drop(&mut self) {
        self.ended.notify_waiters();
    }
}

/// The hold of this process on the lease and who needs it, see
/// [`CryptoDriver::keep_for_verification`].
struct Holding {
    lease_hold: LeaseHold,
    gate: LeaseGate,
    /// Held while the hold is written or ended, so that neither overtakes
    /// the other.
    changing: Mutex<()>,
    kept: StdMutex<Weak<Kept>>,
}

impl Holding {
    fn new(lease_hold: LeaseHold, gate: LeaseGate) -> Arc<Self> {
        Arc::new(Self {
            lease_hold,
            gate,
            changing: Mutex::default(),
            kept: StdMutex::default(),
        })
    }

    fn kept(&self) -> Option<VerificationHold> {
        let kept = self.kept.lock().unwrap_or_else(PoisonError::into_inner);
        kept.upgrade().map(VerificationHold)
    }

    /// Every call gives the hold its whole lifetime from now, so a process
    /// that stops running right after a step of a verification is waited for
    /// as long as that step leaves the verification to go on.
    async fn keep(self: &Arc<Self>) -> Result<VerificationHold, OlmStoreError> {
        let _changing = self.changing.lock().await;
        self.lease_hold.keep().await?;
        if let Some(kept) = self.kept() {
            return Ok(kept);
        }
        let in_use = CancellationToken::new();
        let kept = Arc::new(Kept {
            holding: self.clone(),
            _in_use: in_use.clone().drop_guard(),
        });
        *self.kept.lock().unwrap_or_else(PoisonError::into_inner) = Arc::downgrade(&kept);
        tokio::spawn(self.clone().kept_alive_until(in_use));
        Ok(VerificationHold(kept))
    }

    /// What keeps a hold from running out on a process that is running: it
    /// is written again all the while it is in use, however long that is.
    async fn kept_alive_until(self: Arc<Self>, unused: CancellationToken) {
        let renewal = hold_renewal();
        while (unused
            .run_until_cancelled(tokio::time::sleep(renewal))
            .await)
            .is_some()
        {
            if !self.keep_on(&unused).await {
                return;
            }
            pause::at("crypto.hold.renewed").await;
        }
    }

    /// Whether there is still a hold to write.
    async fn keep_on(&self, unused: &CancellationToken) -> bool {
        let _changing = self.changing.lock().await;
        if unused.is_cancelled() {
            return false;
        }
        let closed = self.gate.0.lock().await;
        if *closed {
            return false;
        }
        match self.lease_hold.keep().await {
            Ok(()) => true,
            // The machine went with the lease, which those who kept it learn
            // from their next guard.
            Err(OlmStoreError::LeaseLost) => false,
            Err(error) => {
                eprintln!("meteor: keeping the hold on the crypto lease failed: {error}");
                true
            }
        }
    }

    async fn end_if_unused(&self) {
        let _changing = self.changing.lock().await;
        if self.kept().is_some() {
            return;
        }
        // Closing ended the hold, and the store may be another driver's by
        // now.
        let closed = self.gate.0.lock().await;
        if *closed {
            return;
        }
        if let Err(error) = self.lease_hold.end().await {
            // It runs out by itself.
            eprintln!("meteor: ending the hold on the crypto lease failed: {error}");
        }
    }
}

struct Kept {
    holding: Arc<Holding>,
    /// Stops the hold from being written again once this is gone.
    _in_use: DropGuard,
}

impl Drop for Kept {
    fn drop(&mut self) {
        // Without a runtime the account is on its way out, and closing the
        // driver ends the hold.
        if let Ok(runtime) = Handle::try_current() {
            let holding = self.holding.clone();
            runtime.spawn(async move { holding.end_if_unused().await });
        }
    }
}

#[cfg(not(test))]
fn hold_renewal() -> Duration {
    HOLD_RENEWAL
}

#[cfg(not(test))]
fn store_clock() -> Arc<dyn Clock> {
    Arc::new(SystemClock)
}

#[cfg(test)]
pub(super) use stand_in::{hold_renewal, store_clock};

/// A day and a hold's lifetime take longer than a test may run, so a test
/// can set the clocks of the stores it opens and how often a hold is written
/// again.
#[cfg(test)]
pub(super) mod stand_in {
    use super::{Arc, Clock, Duration, HOLD_RENEWAL, PoisonError, StdMutex, SystemClock};
    use crate::testing::scope;

    #[derive(Default)]
    struct StandIns {
        clock: StdMutex<Option<Arc<dyn Clock>>>,
        hold_renewal: StdMutex<Option<Duration>>,
    }

    pub(in super::super) fn set_clock(clock: Arc<dyn Clock>) {
        *scope::part::<StandIns>()
            .clock
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(clock);
    }

    pub(in super::super) fn set_hold_renewal(renewal: Duration) {
        *scope::part::<StandIns>()
            .hold_renewal
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = Some(renewal);
    }

    pub(in super::super) fn store_clock() -> Arc<dyn Clock> {
        let stand_ins = scope::part::<StandIns>();
        let clock = stand_ins
            .clock
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        clock.clone().unwrap_or_else(|| Arc::new(SystemClock))
    }

    pub(in super::super) fn hold_renewal() -> Duration {
        let stand_ins = scope::part::<StandIns>();
        let renewal = stand_ins
            .hold_renewal
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        renewal.unwrap_or(HOLD_RENEWAL)
    }
}

/// Keeps the machine from being replaced: for as long as it or a clone of it
/// lives in a process that runs, no other process gets the lease. See
/// [`CryptoDriver::keep_for_verification`].
#[derive(Clone)]
pub struct VerificationHold(#[allow(dead_code)] Arc<Kept>);

impl std::fmt::Debug for VerificationHold {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("VerificationHold").finish()
    }
}

/// What the machine made of a sync.
pub(super) struct Received {
    pub(super) to_device_events: Vec<ProcessedToDeviceEvent>,
    pub(super) room_keys: Vec<RoomKeyInfo>,
    /// There if a step of a verification was among the events, which only
    /// the machine that took it in can go on from.
    pub(super) verification_hold: Option<VerificationHold>,
}

#[derive(Default)]
struct Slot {
    held: Weak<Held>,
    /// The generation moved on and the machine has yet to follow.
    outdated: bool,
}

pub(super) struct Inner {
    pub(super) store: Arc<DynCryptoStore>,
    /// The store itself, for what the machine's view of it has no way to do.
    olm_store: OlmStore,
    user_id: OwnedUserId,
    device_id: OwnedDeviceId,
    holder: Holder,
    lock: LeaseLock,
    pub(super) lease_gate: LeaseGate,
    pub(super) fence: Arc<Fence>,
    holding: Arc<Holding>,
    turn_ended: Arc<Notify>,
    generation: Mutex<Option<u64>>,
    machine: RwLock<OlmMachine>,
    slot: Arc<Mutex<Slot>>,
    rebuilds: watch::Sender<u64>,
    pub(super) wake: Notify,
    pub(super) key_claim: Arc<Mutex<()>>,
    /// Held while events go into the machine and while a SAS is started. The
    /// lease does not do this, everyone in this process shares it, and the
    /// machine would start a second SAS next to a start it is taking in.
    /// Dones that came before what they follow wait in it.
    pub(super) flow_steps: Mutex<EarlyDones>,
    /// Read while a room key's recipients are checked and picked, written
    /// while keys of other users go into the machine. The lease keeps other
    /// processes out of that time, not tasks of this one, and the machine
    /// itself reads devices and identities piecemeal while it picks.
    identities: tokio::sync::RwLock<()>,
    pub(super) verification: watch::Sender<OwnVerification>,
    pub(super) own_trust: watch::Sender<Option<bool>>,
    pub(super) own_reads: Mutex<()>,
    pub(super) key_queries: StdMutex<KeyQueries>,
    catch_up: CatchUp,
}

/// An account's crypto store with nothing of it in use yet: a process that
/// resolves a push often gets by without the lease.
pub struct CryptoStoreAccess {
    store: Arc<DynCryptoStore>,
    olm_store: OlmStore,
    gate: LeaseGate,
    fence: Arc<Fence>,
    lease_hold: LeaseHold,
    user_id: OwnedUserId,
    device_id: OwnedDeviceId,
    holder: Holder,
}

impl CryptoStoreAccess {
    pub async fn open(
        dir: &Path,
        user_id: OwnedUserId,
        device_id: OwnedDeviceId,
        holder: Holder,
    ) -> Result<Self, CryptoError> {
        let store = open_store(dir, None, holder).await?;
        Ok(Self::on(store, user_id, device_id, holder))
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
        let store = open_store(dir, Some(lease), holder).await?;
        Ok(Self::on(store, user_id, device_id, holder))
    }

    fn on(store: OlmStore, user_id: OwnedUserId, device_id: OwnedDeviceId, holder: Holder) -> Self {
        Self {
            fence: store.fence(),
            lease_hold: store.lease_hold(),
            olm_store: store.clone(),
            store: CrashPointStore::wrapping(store.into_crypto_store()).into_crypto_store(),
            gate: LeaseGate::default(),
            user_id,
            device_id,
            holder,
        }
    }

    /// A machine for decrypting with the keys in the store, which sees what
    /// other processes save there and saves nothing itself: without the
    /// lease, that would write over what they saved. `None` if the store has
    /// no account yet, as making one is not for this process to do.
    pub async fn reader(&self) -> Result<Option<Reader>, CryptoError> {
        if self.store.load_account().await?.is_none() {
            return Ok(None);
        }
        let store = ReaderStore::over(self.store.clone());
        let machine = build_machine(
            &store.clone().into_crypto_store(),
            &self.user_id,
            &self.device_id,
        )
        .await?;
        Ok(Some(Reader { machine, store }))
    }

    /// The token of the to-device messages taken in so far, as any process
    /// may move it the next moment.
    pub async fn to_device_token(&self) -> Result<Option<String>, CryptoError> {
        Ok(self.store.next_batch_token().await?)
    }

    /// Needs only the store, so it is there before the [`meteor_net::Net`]
    /// that takes it.
    pub fn refresh_lock(&self) -> LeaseRefreshLock {
        LeaseRefreshLock::on(
            self.store.clone(),
            self.gate.clone(),
            self.fence.clone(),
            self.holder,
        )
    }

    /// Waits for the lease like [`CryptoDriver::guard`]: a machine loaded
    /// outside of it could miss what another process saves meanwhile, and
    /// write that over later. On an empty store, two processes would each
    /// make up an account.
    pub async fn driver(&self) -> Result<CryptoDriver, CryptoError> {
        let lock = self.lease_lock();
        let lease = wait_for_lease(&lock, &self.gate, || {}).await?;
        self.driver_under(lock, lease).await
    }

    /// Whether [`Self::free_driver`] would get nothing right now.
    pub async fn lease_is_with_another(&self) -> Result<bool, CryptoError> {
        Ok(self.lease_hold.lease_is_with_another().await?)
    }

    /// [`Self::driver`] if the lease is free right now. Whoever has it is at
    /// work on the store, and whoever only hopes to save it a job has nothing
    /// to wait for.
    pub async fn free_driver(&self) -> Result<Option<CryptoDriver>, CryptoError> {
        let lock = self.lease_lock();
        let Some(lease) = lock.try_take().await? else {
            return Ok(None);
        };
        if self.gate.is_closed().await {
            return Err(CryptoError::Closed);
        }
        self.driver_under(lock, lease).await.map(Some)
    }

    fn lease_lock(&self) -> LeaseLock {
        LeaseLock::new(
            LeaseStore {
                store: self.store.clone(),
                gate: self.gate.clone(),
                fence: self.fence.clone(),
                refresh_turn: None,
            },
            LOCK_KEY,
            self.holder.name(),
        )
    }

    async fn driver_under(
        &self,
        lock: LeaseLock,
        lease: LeaseGuard,
    ) -> Result<CryptoDriver, CryptoError> {
        self.fence.begin_turn();
        // A hold left by an earlier run of this holder was for a machine
        // that went with it.
        self.lease_hold.end().await?;
        let machine = build_machine(&self.store, &self.user_id, &self.device_id).await?;
        let generation = Mutex::new(None);
        machine
            .initialize_crypto_store_generation(&generation)
            .await?;
        drop(lease);

        Ok(CryptoDriver {
            inner: Arc::new(Inner {
                store: self.store.clone(),
                olm_store: self.olm_store.clone(),
                user_id: self.user_id.clone(),
                device_id: self.device_id.clone(),
                holder: self.holder,
                lock,
                lease_gate: self.gate.clone(),
                fence: self.fence.clone(),
                holding: Holding::new(self.lease_hold.clone(), self.gate.clone()),
                turn_ended: Arc::default(),
                generation,
                machine: RwLock::new(machine),
                slot: Arc::default(),
                rebuilds: watch::Sender::new(0),
                wake: Notify::new(),
                key_claim: Arc::default(),
                flow_steps: Mutex::default(),
                identities: tokio::sync::RwLock::default(),
                verification: watch::Sender::new(OwnVerification::Unknown),
                own_trust: watch::Sender::new(None),
                own_reads: Mutex::default(),
                key_queries: StdMutex::default(),
                catch_up: CatchUp::new(),
            }),
        })
    }

    /// See [`CryptoDriver::close`], which this is for a process that may not
    /// have got as far as a driver. With one, it closes the driver's store
    /// as well.
    pub async fn close(&self) {
        close_leases(&self.gate, &self.fence, &self.lease_hold).await;
        if let Err(error) = self.store.close().await {
            eprintln!("meteor: closing the crypto store failed: {error}");
        }
    }
}

/// See [`CryptoStoreAccess::reader`]. Dereferences to its machine.
pub struct Reader {
    machine: OlmMachine,
    store: ReaderStore,
}

impl Reader {
    /// What the machine saved so far that the store never got.
    pub fn unsaved(&self) -> BTreeSet<Unsaved> {
        self.store.unsaved()
    }
}

impl Deref for Reader {
    type Target = OlmMachine;

    fn deref(&self) -> &OlmMachine {
        &self.machine
    }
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

/// A guard taken with no sync being taken in, which none starts until this
/// is gone, see [`CryptoDriver::guard_between_syncs`]. Dereferences to the
/// guard.
pub(super) struct GuardBetweenSyncs {
    guard: CryptoGuard,
    _between_syncs: BetweenSyncs,
}

impl GuardBetweenSyncs {
    /// The guard alone, which lets the next sync be taken in.
    pub(super) fn into_guard(self) -> CryptoGuard {
        self.guard
    }
}

impl Deref for GuardBetweenSyncs {
    type Target = CryptoGuard;

    fn deref(&self) -> &CryptoGuard {
        &self.guard
    }
}

/// Opening is what upgrades a store from an earlier version of the SDK.
async fn open_store(
    dir: &Path,
    lease: Option<&AccountLease>,
    holder: Holder,
) -> Result<OlmStore, CryptoError> {
    let dir = dir.to_owned();
    let clock = store_clock();
    let open = async move { OlmStore::open_with_clock(dir, holder.name(), clock).await };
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
    pub async fn open(
        dir: &Path,
        user_id: OwnedUserId,
        device_id: OwnedDeviceId,
        holder: Holder,
    ) -> Result<Self, CryptoError> {
        CryptoStoreAccess::open(dir, user_id, device_id, holder)
            .await?
            .driver()
            .await
    }

    /// Waits for the lease and returns the machine that is up to date under
    /// it. All guards alive at one time share one lease and one machine, so
    /// nothing replaces a machine that a guard still uses. So with guards
    /// left of a turn this process lost, there is only
    /// [`CryptoError::Outrun`] until they ended.
    ///
    /// Only a lease lapsing or being given up ends the wait, and neither is
    /// signalled, see [`wait_for_lease`]. Dropping the future stops waiting.
    pub async fn guard(&self) -> Result<CryptoGuard, CryptoError> {
        let mut slot = self.inner.slot.clone().lock_owned().await;
        if let Some(held) = slot.held.upgrade() {
            return match self.lost_turn() {
                true => Err(CryptoError::Outrun),
                false => Ok(CryptoGuard(held)),
            };
        }
        let in_other_hands = || self.inner.catch_up.unreachable();
        let lease =
            wait_for_lease(&self.inner.lock, &self.inner.lease_gate, in_other_hands).await?;
        slot.outdated |= self.inner.fence.begin_turn();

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
                ended: inner.turn_ended.clone(),
            });
            slot.held = Arc::downgrade(&held);
            Ok(CryptoGuard(held))
        })
        .await
        .map_err(|_| CryptoError::ShuttingDown)?
    }

    /// [`Self::guard`] for whatever moves Olm sessions on or takes keys out
    /// of the machine for the server: encrypting for devices, sharing room
    /// keys and secrets, making the requests that upload keys and taking the
    /// outgoing requests, among them the upload of new one-time keys. Claimed
    /// one-time keys only make new sessions, which nothing holds back.
    ///
    /// The machine a sync is being taken in by is ahead of the store until
    /// that sync is saved, and a failed save leaves it to be loaded anew. What
    /// it encrypted with a session that sync moved on would then be encrypted
    /// once more with the same message keys, and the one-time keys it made
    /// would be on the server with their private halves gone. So this waits
    /// for the sync being taken in, if any, to be saved or given up, and only
    /// then takes the guard, which a sync that was given up has to be loaded
    /// anew for. The next sync waits in turn until the returned value is
    /// gone, which has to be before anything waits for the network.
    pub(super) async fn guard_between_syncs(&self) -> Result<GuardBetweenSyncs, CryptoError> {
        let between_syncs = match self.inner.olm_store.now_between_syncs() {
            Some(between_syncs) => between_syncs,
            None => {
                pause::at("crypto.between_syncs.waits").await;
                self.inner.olm_store.between_syncs().await
            }
        };
        Ok(GuardBetweenSyncs {
            guard: self.guard().await?,
            _between_syncs: between_syncs,
        })
    }

    /// What the pauses of a test name this driver's lease by, see
    /// [`LEASE_TAKEN`] and [`LEASE_GIVEN_UP`].
    #[cfg(test)]
    pub(super) fn lease(&self) -> String {
        lease_of(&self.inner.fence, LOCK_KEY)
    }

    /// Returns once everything this driver's lease had written for it is
    /// written, which with no guard left is some time after the last one
    /// ended: see [`LeaseLock::settled`].
    #[cfg(test)]
    pub(super) async fn lease_settled(&self) {
        self.inner.lock.settled().await;
    }

    pub fn catch_up(&self) -> &CatchUp {
        &self.inner.catch_up
    }

    /// Lets go of the leases and the database for whoever opens the store
    /// next, this process included. Everything that used the driver has ended
    /// by now.
    ///
    /// The task that renews a lease lives on past its last guard until it
    /// ended the lease of its holder name. That name is the same for the next
    /// [`Self::open`] of the store in this process, so left alone the task
    /// could end a lease that is no longer its own, and another process could
    /// take the store from under the new driver. Hence the gate: the task
    /// only finds it closed.
    pub async fn close(&self) {
        let inner = &self.inner;
        close_leases(&inner.lease_gate, &inner.fence, &inner.holding.lease_hold).await;
        // A connection left to end by itself writes its log back into the
        // database some time later, whatever has become of the file by then.
        if let Err(error) = inner.store.close().await {
            eprintln!("meteor: closing the crypto store failed: {error}");
        }
    }

    /// Holds off keys of other users while a room key's recipients are
    /// checked and picked under a guard.
    pub(super) async fn identities_settled(&self) -> tokio::sync::RwLockReadGuard<'_, ()> {
        self.inner.identities.read().await
    }

    /// Waits for a room key's recipients to be picked, so that keys of other
    /// users go in before or after, never in between.
    pub(super) fn key_queries(&self) -> std::sync::MutexGuard<'_, KeyQueries> {
        (self.inner.key_queries)
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    /// The store itself, for what the machine's view of it has no way to do.
    pub(super) fn olm_store(&self) -> &OlmStore {
        &self.inner.olm_store
    }

    pub(super) async fn identities_changing(&self) -> tokio::sync::RwLockWriteGuard<'_, ()> {
        if let Ok(changing) = self.inner.identities.try_write() {
            return changing;
        }
        pause::at("crypto.identities.update_waits").await;
        self.inner.identities.write().await
    }

    /// Whether the store moved on from this process's turn, in which case
    /// nothing guards of that turn save reaches it.
    pub fn lost_turn(&self) -> bool {
        self.inner.fence.is_lost()
    }

    /// What a renewal finding the lease with someone else does.
    #[cfg(test)]
    pub(super) fn lose_turn(&self) {
        self.inner.fence.lease_refused();
    }

    /// Keeps the lease with this process between its guards, so that the
    /// machine of `guard` stays the account's for as long as the hold or a
    /// clone of it lives: what a verification is at lives in the memory of
    /// the machine that took its steps in, and nowhere else.
    ///
    /// The hold is only written while the lease is still the one that machine
    /// was loaded under, so it either covers the machine from here on or
    /// fails with [`CryptoError::Outrun`]. Other processes find the lease
    /// taken until the last clone is gone, whenever that is. Only a process
    /// that no longer runs loses it: one that died or stays suspended with a
    /// hold is waited for [`LeaseHold::LIFETIME`] from when it last ran,
    /// which is as long as a verification goes on without a step.
    pub async fn keep_for_verification(
        &self,
        _guard: &CryptoGuard,
    ) -> Result<VerificationHold, CryptoError> {
        self.keep_machine().await
    }

    async fn keep_machine(&self) -> Result<VerificationHold, CryptoError> {
        match self.inner.holding.keep().await {
            Ok(hold) => Ok(hold),
            Err(OlmStoreError::LeaseLost) => Err(CryptoError::Outrun),
            Err(error) => Err(CryptoError::Store(error.into())),
        }
    }

    /// The hold that is in place, for a flow that came out of events taken
    /// in under it.
    pub(super) fn verification_hold(&self) -> Option<VerificationHold> {
        self.inner.holding.kept()
    }

    /// Only the app follows verifications. A push or a notification action
    /// that took a step in has nobody to show it to, and nothing to keep.
    fn follows_verifications(&self) -> bool {
        self.inner.holder == Holder::MainApp
    }

    /// Hands `changes` to `machine`, which has to be of a guard. A refused
    /// write reaches the caller as a store failure at best: the machine only
    /// logs a device list change it could not write and goes on. So the turn
    /// is what tells.
    ///
    /// A step of a verification only goes to a machine that is kept, see
    /// [`Self::keep_for_verification`]. One that came encrypted is only known
    /// for a step once the machine has it.
    ///
    /// A process that follows no verifications hands the steps over to the
    /// app, see [`handover`](super::handover). The machine's save of the sync
    /// waits for that, so the token and the Olm changes reach the store with
    /// the steps or not at all. The server sends a token with every event,
    /// which is what the wait is for. The app does the same while steps wait
    /// for it that it could not take in yet, see [`handover::joined`]. What
    /// the server sent the app may come again, to the notification process
    /// or to the app itself, and neither takes a step of it in a second time,
    /// see [`handover::sent_to_the_app`].
    ///
    /// From before the machine takes the sync in until it is saved or given
    /// up, nothing of [`Self::guard_between_syncs`] runs.
    pub(super) async fn receive_sync(
        &self,
        machine: &OlmMachine,
        changes: EncryptionSyncChanges<'_>,
    ) -> Result<Received, CryptoError> {
        let settings = DecryptionSettings {
            sender_device_trust_requirement: TrustRequirement::Untrusted,
        };
        let mut changes = changes;
        let follows_verifications = self.follows_verifications();
        let from_the_server =
            changes.next_batch_token.is_some() && !changes.to_device_events.is_empty();
        let sent_now = match follows_verifications && from_the_server {
            true => Some(handover::sent_to_the_app(&changes.to_device_events)),
            false => None,
        };
        if sent_now.is_some() && changes.to_device_events.iter().any(is_verification) {
            let sent = machine.store().get_custom_value(SENT_TO_THE_APP).await?;
            let given = std::mem::take(&mut changes.to_device_events);
            changes.to_device_events = handover::not_sent_to_the_app(given, sent.as_deref());
        }
        let mut verification_hold = None;
        if follows_verifications && changes.to_device_events.iter().any(is_verification) {
            verification_hold = Some(self.keep_machine().await?);
        }
        let handing_over = match follows_verifications {
            _ if changes.to_device_events.is_empty() => false,
            true => machine
                .store()
                .get_custom_value(HANDED_OVER)
                .await?
                .is_some(),
            false => true,
        };
        let handing_over = handing_over.then(|| changes.to_device_events.clone());
        let sent_to_the_app = match follows_verifications {
            true => None,
            false if handing_over.is_none() => None,
            false => machine.store().get_custom_value(SENT_TO_THE_APP).await?,
        };
        let held_save = self.inner.olm_store.hold_sync_saves().await;
        let mut early_dones = self.inner.flow_steps.lock().await;
        pause::at("crypto.sync.taking_in").await;
        early_dones.hold_to_device(machine, &mut changes.to_device_events);
        let received = held_save
            .scope(async {
                let (mut events, mut room_keys) = machine
                    .receive_sync_changes_msc4186(changes, &settings)
                    .await?;
                let released = early_dones.took_in_to_device(machine, &events);
                if !released.is_empty() {
                    let (more_events, more_room_keys) =
                        receive_to_device_alone(machine, released, &settings).await?;
                    events.extend(more_events);
                    room_keys.extend(more_room_keys);
                }
                Ok::<_, OlmError>((events, room_keys))
            })
            .await;
        drop(early_dones);
        if self.lost_turn() {
            return Err(CryptoError::Outrun);
        }
        if let Some(fault) = self.inner.fence.fault() {
            return Err(CryptoError::Store(OlmStoreError::from(fault).into()));
        }
        let (to_device_events, room_keys) = match received {
            Ok(received) => received,
            Err(error) => {
                drop(held_save);
                return Err(CryptoError::Unsaved(Box::new(error.into())));
            }
        };
        let mut edits: Vec<(String, CustomEdit)> = Vec::new();
        if let Some(sent_now) = sent_now {
            edits.push((SENT_TO_THE_APP.to_owned(), Box::new(move |_| Ok(sent_now?))));
        }
        let committed = match handing_over {
            Some(given) => {
                let steps = handover::verification_events(&given, &to_device_events);
                let steps = handover::not_sent_to_the_app(steps, sent_to_the_app.as_deref());
                let now = store_clock().wall();
                let hand_over: CustomEdit = Box::new(move |waiting| {
                    Ok(match follows_verifications {
                        true => handover::joined(waiting, steps, now)?,
                        false => handover::appended(waiting, steps, now)?,
                    })
                });
                edits.push((HANDED_OVER.to_owned(), hand_over));
                crash_point!("handover.commit.before");
                let committed = held_save.commit_with_each(edits).await;
                if committed.is_ok() {
                    crash_point!("handover.commit.after");
                }
                committed
            }
            None => {
                pause::at("crypto.sync.committing").await;
                crash_point!("crypto.sync.commit.before");
                let committed = held_save.commit_with_each(edits).await;
                if committed.is_ok() {
                    crash_point!("crypto.sync.commit.after");
                }
                committed
            }
        };
        match committed {
            Ok(()) => {}
            Err(OlmStoreError::LeaseLost) => return Err(CryptoError::Outrun),
            Err(error) => {
                return Err(CryptoError::Unsaved(Box::new(CryptoError::Store(
                    error.into(),
                ))));
            }
        }
        let came_encrypted = to_device_events.iter().any(|event| match event {
            ProcessedToDeviceEvent::Decrypted { raw, .. } => is_verification(raw),
            _ => false,
        });
        if verification_hold.is_none() && came_encrypted && self.follows_verifications() {
            verification_hold = self
                .keep_machine()
                .await
                .inspect_err(|error| {
                    eprintln!("meteor: keeping the machine of a verification failed: {error}");
                })
                .ok();
        }
        Ok(Received {
            to_device_events,
            room_keys,
            verification_hold,
        })
    }

    /// Takes in the verification events another process kept for the app,
    /// which are kept no longer. `None` if there are none, as it is for every
    /// process but the app, or if they have to go on waiting.
    ///
    /// The machine passes over a request of a device it has no keys of, so
    /// the server is asked for the devices it does not know first, with no
    /// lease held. How the events end up follows from what is known then:
    ///
    /// - The server could not be asked, or tells that the server of a sender
    ///   did not answer it: they go on waiting, for the next call.
    /// - The server answered: the machine gets them all. A device the server
    ///   does not know either is gone, and what it sent with it.
    /// - A flow that was cancelled, or is older than a verification lasts,
    ///   is over whoever sent it, and is not asked about.
    ///
    /// They are let go of only after the machine has them. Dying in between,
    /// or losing the lease, has a machine loaded anew take them in again,
    /// which knows as little of them as this one did.
    pub(super) async fn receive_handed_over(
        &self,
        net: &Net,
    ) -> Result<Option<Received>, CryptoError> {
        if !self.follows_verifications() {
            return Ok(None);
        }
        // Without the lease, which taking has other processes wait and the
        // store written: nearly every time nothing waits.
        if self
            .inner
            .store
            .get_custom_value(HANDED_OVER)
            .await?
            .is_none()
        {
            return Ok(None);
        }
        let mut asked_about = BTreeSet::new();
        let mut silent_servers = BTreeSet::new();
        loop {
            let guard = self.guard().await?;
            let Some(waiting) = guard.store().get_custom_value(HANDED_OVER).await? else {
                return Ok(None);
            };
            let events = handover::still_mattering(&waiting, store_clock().wall());
            let mut strangers = BTreeSet::new();
            for (user, device) in handover::senders_to_know(&events) {
                if guard.get_device(&user, &device, None).await?.is_none() {
                    strangers.insert(user);
                }
            }
            let to_ask: BTreeSet<OwnedUserId> =
                strangers.difference(&asked_about).cloned().collect();
            if to_ask.is_empty() {
                let unanswered = strangers
                    .iter()
                    .any(|user| silent_servers.contains(user.server_name().as_str()));
                if unanswered {
                    return Ok(None);
                }
                let received = match events.is_empty() {
                    true => None,
                    false => Some(self.receive_sync(&guard, to_device_alone(events)).await?),
                };
                crash_point!("handover.replay.after");
                guard.store().remove_custom_value(HANDED_OVER).await?;
                return Ok(received);
            }
            let (id, request) = guard.query_keys_for_users(to_ask.iter().map(AsRef::as_ref));
            drop(guard);
            pause::at("handover.devices.asking").await;
            // One attempt: the sync that follows must not wait for it, and
            // the round after that one asks again.
            let asked =
                outgoing::ask_for_keys(self, net, request.device_keys, SendOptions::default())
                    .await;
            let answer = match asked {
                Ok(answer) => answer,
                Err(error) => {
                    eprintln!("meteor: handed-over verification events keep waiting: {error}");
                    return Ok(None);
                }
            };
            outgoing::take_in_keys(self, &id, &answer, None).await?;
            asked_about.extend(to_ask);
            silent_servers.extend(answer.response.failures.keys().cloned());
        }
    }

    /// Returns once no guard is left of the turn this process lost, which
    /// must not be called holding one.
    pub async fn outrun_settled(&self) {
        loop {
            let ended = self.inner.turn_ended.notified();
            tokio::pin!(ended);
            ended.as_mut().enable();
            if self.inner.slot.lock().await.held.strong_count() == 0 {
                return;
            }
            ended.await;
        }
    }

    /// Whether the store is still as this process left it, to save the work
    /// of taking in what could not be saved. This is no protection: it takes
    /// a [`Fence`], as a process can be suspended right after looking.
    pub async fn machine_is_current(&self) -> Result<bool, CryptoError> {
        let known = *self.inner.generation.lock().await;
        let stored = self.inner.store.get_custom_value(GENERATION_KEY).await?;
        let stored = stored
            .and_then(|bytes| <[u8; 8]>::try_from(bytes).ok())
            .map(u64::from_le_bytes);
        Ok(known == stored)
    }

    /// The token that acknowledges the to-device events taken in so far, as
    /// saved: any process may have moved it since, unless this one holds a
    /// guard.
    pub async fn to_device_token(&self) -> Result<Option<String>, CryptoError> {
        Ok(self.inner.store.next_batch_token().await?)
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

    /// Whether this device is signed by an identity it trusts, which is what
    /// the other devices go by before they share secrets with it. `None`
    /// until the store knows of this device.
    pub fn own_trust(&self) -> watch::Receiver<Option<bool>> {
        self.inner.own_trust.subscribe()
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

static NO_DEVICE_CHANGES: LazyLock<DeviceLists> = LazyLock::new(DeviceLists::default);
static NO_KEY_COUNTS: BTreeMap<OneTimeKeyAlgorithm, UInt> = BTreeMap::new();

/// `events` with nothing else of a sync: no key counts and no token, which
/// leaves those as they are.
fn to_device_alone(events: Vec<Raw<AnyToDeviceEvent>>) -> EncryptionSyncChanges<'static> {
    EncryptionSyncChanges {
        to_device_events: events,
        changed_devices: &NO_DEVICE_CHANGES,
        one_time_keys_counts: &NO_KEY_COUNTS,
        unused_fallback_keys: None,
        next_batch_token: None,
    }
}

async fn receive_to_device_alone(
    machine: &OlmMachine,
    events: Vec<Raw<AnyToDeviceEvent>>,
    settings: &DecryptionSettings,
) -> Result<(Vec<ProcessedToDeviceEvent>, Vec<RoomKeyInfo>), OlmError> {
    machine
        .receive_sync_changes_msc4186(to_device_alone(events), settings)
        .await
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

async fn close_leases(gate: &LeaseGate, fence: &Fence, lease_hold: &LeaseHold) {
    let mut closed = gate.0.lock().await;
    if std::mem::replace(&mut closed, true) {
        return;
    }
    if let Err(error) = lease_hold.end().await {
        // It is ended when this holder opens the store again, and runs out
        // by itself before that.
        eprintln!("meteor: ending the hold on the crypto lease failed: {error}");
    }
    for key in [LOCK_KEY, REFRESH_LOCK_KEY] {
        if let Err(error) = lease_hold.give_up_lease(key).await {
            // It lapses by itself soon: a lease lasts half a second.
            eprintln!("meteor: giving up a crypto lease failed: {error}");
        }
    }
    fence.forget();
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
/// than a lease, which is the most a dead holder can stand in the way unless
/// it died with a hold for a verification, which is in the way for
/// [`LeaseHold::LIFETIME`].
///
pub(super) async fn wait_for_lease(
    lock: &LeaseLock,
    gate: &LeaseGate,
    refused: impl Fn(),
) -> Result<LeaseGuard, CryptoError> {
    let mut looks = LeaseLooks::default();
    loop {
        if let Some(lease) = lock.try_take().await? {
            return match gate.is_closed().await {
                true => Err(CryptoError::Closed),
                false => Ok(lease),
            };
        }
        refused();
        pause::at("crypto.lease.refused").await;
        looks.wait().await;
    }
}

/// The time between two looks at a lease another process has, see
/// [`wait_for_lease`].
pub struct LeaseLooks(Duration);

impl Default for LeaseLooks {
    fn default() -> Self {
        Self(FIRST_LEASE_WAIT)
    }
}

impl LeaseLooks {
    pub async fn wait(&mut self) {
        tokio::time::sleep(self.0).await;
        self.0 = (self.0 * 2).min(LONGEST_LEASE_WAIT);
    }
}
