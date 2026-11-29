//! The e2ee connection: to-device events and device list changes.
//!
//! The order within a round is what the crash guarantees rest on. The token
//! that acknowledges to-device events lives in the crypto store only, read
//! from it for each request and written along with the Olm changes. The
//! position follows afterwards: a crash in between repeats a request whose
//! device lists do no harm twice. Its to-device events are gone from a server
//! that goes by `since`. One that goes by position sends them again: their
//! Olm messages fail to decrypt a second time, and the steps in the clear are
//! known by what the app kept of them, see [`handover::sent_to_the_app`].
//! The other way around, they would be lost.
//!
//! The request goes out without the lease, which would otherwise be renewed
//! for as long as the server sits on a long poll, an fsync'd write every few
//! dozen milliseconds while nothing happens. The lease is taken once the
//! answer is in, and the token read again under it: if another process moved
//! it meanwhile, that process took in what the answer holds, and the answer
//! is dropped. If not, nobody can move it before the answer is saved.

use super::{
    driver::{CryptoDriver, CryptoError, CryptoGuard, CryptoStoreAccess, VerificationHold},
    handover, outgoing,
    parked::{park_call_keys, take_parked_call_keys},
    pause,
};
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use matrix_sdk_crypto::{EncryptionSyncChanges, OlmMachine, store::types::RoomKeyInfo};
use meteor_faults::crash_point;
use meteor_net::{Net, NetError, SendOptions, SessionValidity};
use meteor_store::{Store, SyncConnection};
use meteor_sync::{
    Backoff, Connection, EarliestRetry, Generation, Recovery, RequestInput, RequestToken,
    SyncBatch, SyncFailure,
};
use ruma::api::{client::sync::sync_events::v5, error::RetryAfter};
use std::{
    collections::BTreeSet,
    future::Future,
    time::{Duration, Instant, SystemTime},
};

/// What a round brought, for the parts of the account that build on it.
#[derive(Debug, Default)]
pub struct E2eeChanges {
    /// Decrypted where possible.
    pub to_device_events: Vec<ProcessedToDeviceEvent>,
    pub room_keys: Vec<RoomKeyInfo>,
    /// Keeps the machine that took the events in until whoever follows the
    /// verifications among them has a hold of its own.
    pub verification_hold: Option<VerificationHold>,
}

/// How a round ended.
#[derive(Debug)]
pub enum Round {
    Applied(E2eeChanges),
    /// The exchange failed. Nothing of it was stored, and [`Recovery`] says
    /// how to go on.
    Failed(Recovery),
    /// Another process took over the store while the answer was on its way.
    /// Nothing of it was stored: what it held is still on the server, or was
    /// taken in by that process, and the next round starts from the token
    /// that process left.
    Outrun,
}

/// Why [`E2eeSync::run`] stopped.
#[derive(Debug)]
pub enum SyncEnd {
    /// The session is over, which is the account's to deal with.
    SessionInvalid,
    /// The crypto store or the state store failed. Nothing was lost, and a
    /// new [`E2eeSync`] goes on from what is stored.
    Failed(CryptoError),
}

/// What the loop of [`E2eeSync::run`] needs from the running account.
pub trait E2eeHost: Send + Sync {
    /// Waits for the time `backoff` says, which stopping sync can cut short.
    fn wait(&self, connection: &Connection, backoff: Backoff) -> impl Future<Output = ()> + Send;

    /// Returns once the server answers again.
    fn until_reachable(&self, connection: &Connection) -> impl Future<Output = ()> + Send;

    /// A wait after a failure is over and the next request goes out.
    fn resuming(&self, _connection: &Connection) {}

    /// Runs before the next round starts, which is the point of this for what
    /// has to happen before the next response is taken in.
    fn deliver(&self, changes: E2eeChanges) -> impl Future<Output = ()> + Send;
}

/// What a round has to go on from.
enum Asked {
    Answered(Box<Answered>),
    /// Another process left verification events for the app, which come
    /// before anything the server has to say.
    HandedOver(E2eeChanges),
}

/// A request that got through to its end, one way or the other.
struct Answered {
    token: RequestToken,
    /// The to-device token the request acknowledged.
    since: Option<String>,
    response: Result<v5::Response, NetError>,
    /// How far this settles [`CatchUp`](super::CatchUp), if it was sent for it.
    covered: Option<u64>,
}

/// One e2ee connection. Dropping a round ends its usefulness: the connection
/// still has the request under way, so it takes a new [`E2eeSync`] to go on.
pub struct E2eeSync {
    driver: CryptoDriver,
    net: Net,
    state: Store,
    connection: Connection,
    last_heard: Instant,
}

impl E2eeSync {
    /// Goes on from the position in `state`.
    pub async fn resume(
        driver: CryptoDriver,
        net: Net,
        state: Store,
        generation: Generation,
    ) -> Result<Self, CryptoError> {
        let pos = state.read(|tx| tx.sync_pos(SyncConnection::E2ee)).await?;
        Ok(Self {
            driver,
            net,
            state,
            connection: Connection::e2ee(pos, generation),
            last_heard: Instant::now(),
        })
    }

    pub fn connection(&self) -> &Connection {
        &self.connection
    }

    /// Runs rounds until the session ends or a store fails.
    pub async fn run(mut self, host: &impl E2eeHost) -> SyncEnd {
        self.driver.wake_outgoing();
        loop {
            match self.round().await {
                Ok(Round::Applied(changes)) => host.deliver(changes).await,
                Ok(Round::Outrun | Round::Failed(Recovery::ResetConnection)) => {}
                Ok(Round::Failed(Recovery::Retry(backoff) | Recovery::Rejected(backoff))) => {
                    self.driver.catch_up().unreachable();
                    host.wait(&self.connection, backoff).await;
                    self.driver.wake_outgoing();
                    host.resuming(&self.connection);
                }
                Ok(Round::Failed(Recovery::Offline)) => {
                    self.driver.catch_up().unreachable();
                    host.until_reachable(&self.connection).await;
                    self.connection.on_reachable();
                    self.driver.wake_outgoing();
                    host.resuming(&self.connection);
                }
                Ok(Round::Failed(Recovery::SessionInvalid)) => return SyncEnd::SessionInvalid,
                Err(error) => return SyncEnd::Failed(error),
            }
        }
    }

    /// One exchange with the server. What it brings is saved only if the
    /// to-device token is still the one the request acknowledged, checked and
    /// saved under one lease: another process that took its turn in between
    /// was sent the same to-device events.
    pub async fn round(&mut self) -> Result<Round, CryptoError> {
        match self.exchange().await {
            Err(error @ CryptoError::Unsaved(_)) => Err(error),
            Err(_) if self.driver.lost_turn() => {
                self.driver.catch_up().unreachable();
                self.driver.outrun_settled().await;
                Ok(Round::Outrun)
            }
            exchanged => exchanged,
        }
    }

    async fn exchange(&mut self) -> Result<Round, CryptoError> {
        self.driver.catch_up().reachable();
        let Answered {
            token,
            since,
            response,
            covered,
        } = match self.ask().await? {
            Asked::Answered(answered) => *answered,
            Asked::HandedOver(changes) => return Ok(Round::Applied(changes)),
        };
        crash_point!("crypto.sync.response.after");
        let batch = match response {
            Ok(response) => self.connection.on_response(token, response)?,
            Err(error) => {
                let failure = sync_failure(&error);
                let recovery = self.connection.on_failure(token, failure)?;
                return self.after_failure(recovery).await;
            }
        };
        self.last_heard = Instant::now();
        self.learn_devices_of_requests(&batch).await;

        let guard = match self.lease_to_save(&since).await {
            Ok(Some(guard)) => guard,
            Ok(None) => {
                self.connection.abandon(batch.id())?;
                return Ok(Round::Outrun);
            }
            Err(error) => {
                self.connection.abandon(batch.id())?;
                return Err(error);
            }
        };
        pause::at("crypto.sync.store.before").await;
        let none_left = batch.encryption.to_device_events.is_empty();
        let changes = match self.store_batch(&guard, &batch).await {
            Ok(changes) => changes,
            Err(error) => {
                self.connection.abandon(batch.id())?;
                return Err(error);
            }
        };
        self.connection.commit(batch.id())?;
        drop(guard);
        if let Some(covered) = covered {
            self.driver.catch_up().answer(covered, none_left);
        }
        self.driver.wake_outgoing();
        Ok(Round::Applied(changes))
    }

    /// The machine takes a verification request in only from a device it has
    /// the keys of, and passes over any other without a word. A device that
    /// signed in a moment ago asks before this one fetched its keys: the
    /// device list change that tells of it comes with the request, and is
    /// fetched after the machine took the request in. So the server is asked
    /// for the senders first, without the lease, as nothing is saved yet. A
    /// device it can't tell of is passed over as before.
    async fn learn_devices_of_requests(&self, batch: &SyncBatch) {
        let senders = handover::senders_to_know(&batch.encryption.to_device_events);
        if senders.is_empty() {
            return;
        }
        let machine = self.driver.machine();
        let mut strangers = BTreeSet::new();
        for (user, device) in senders {
            if matches!(machine.get_device(&user, &device, None).await, Ok(None)) {
                strangers.insert(user);
            }
        }
        if strangers.is_empty() {
            return;
        }
        let (request_id, request) =
            machine.query_keys_for_users(strangers.iter().map(AsRef::as_ref));
        drop(machine);
        let asked = async {
            let answer = outgoing::ask_for_keys(
                &self.driver,
                &self.net,
                request.device_keys,
                SendOptions::default(),
            )
            .await?;
            outgoing::take_in_keys(&self.driver, &request_id, &answer, None).await
        };
        if let Err(error) = asked.await {
            eprintln!("meteor: asking for the devices of verification requests failed: {error}");
        }
    }

    /// The lease for saving an answer to a request that acknowledged `since`,
    /// or `None` if another process took in what it holds meanwhile.
    async fn lease_to_save(
        &self,
        since: &Option<String>,
    ) -> Result<Option<CryptoGuard>, CryptoError> {
        let guard = self.driver.guard().await?;
        if !self.driver.machine_is_current().await? {
            return Ok(None);
        }
        let current = self.driver.to_device_token().await?;
        Ok((current == *since).then_some(guard))
    }

    /// Sends the next request, and when someone comes to wait for what the
    /// server holds, trades a long poll for one that the server answers right
    /// away. No lease is held through either: the token is checked again
    /// before anything of the answer is saved.
    ///
    /// What another process handed over is looked for after the token is
    /// read. That process saves both at once, so events it hands over later
    /// come with a token this request does not acknowledge, and the round
    /// that follows this request finds them.
    async fn ask(&mut self) -> Result<Asked, CryptoError> {
        loop {
            let since = self.driver.to_device_token().await?;
            if let Some(received) = self.driver.receive_handed_over(&self.net).await? {
                return Ok(Asked::HandedOver(E2eeChanges {
                    to_device_events: received.to_device_events,
                    room_keys: received.room_keys,
                    verification_hold: received.verification_hold,
                }));
            }
            let outgoing = self.connection.next_request(RequestInput {
                to_device_since: since.clone(),
                quiet_for: self.last_heard.elapsed(),
            })?;
            if outgoing.starts_new_session() {
                let marked = self.mark_tracked_users_as_dirty().await;
                if let Err(error) = marked {
                    // Stale only says that the exchange is over already.
                    let _ = self.connection.cancel(outgoing.token);
                    return Err(error);
                }
            }
            let covered = self.driver.catch_up().wanted();
            let outgoing = match covered {
                Some(_) => outgoing.at_once(),
                None => outgoing,
            };
            let token = outgoing.token;
            let options = SendOptions::default().with_timeout(outgoing.deadline);
            crash_point!("crypto.sync.request.before");
            let sending = self.net.send_with(outgoing.request, options);
            let response = match covered {
                Some(_) => sending.await,
                None => tokio::select! {
                    biased;
                    response = sending => response,
                    () = self.driver.catch_up().until_wanted() => {
                        // Stale only says that the exchange is over already.
                        let _ = self.connection.cancel(token);
                        continue;
                    }
                },
            };
            return Ok(Asked::Answered(Box::new(Answered {
                token,
                since,
                response,
                covered,
            })));
        }
    }

    /// A new session tells only what changed from then on, so everyone
    /// tracked is fetched again.
    async fn mark_tracked_users_as_dirty(&self) -> Result<(), CryptoError> {
        let guard = self.driver.guard().await?;
        guard.mark_all_tracked_users_as_dirty().await?;
        Ok(())
    }

    async fn store_batch(
        &self,
        machine: &OlmMachine,
        batch: &SyncBatch,
    ) -> Result<E2eeChanges, CryptoError> {
        let encryption = &batch.encryption;
        let received = self
            .driver
            .receive_sync(
                machine,
                EncryptionSyncChanges {
                    to_device_events: encryption.to_device_events.clone(),
                    changed_devices: &encryption.device_lists,
                    one_time_keys_counts: &encryption.one_time_keys_count,
                    unused_fallback_keys: encryption.unused_fallback_key_types.as_deref(),
                    next_batch_token: encryption.to_device_next_batch.clone(),
                },
            )
            .await?;
        let mut to_device_events = take_parked_call_keys(machine).await?;
        to_device_events.extend(received.to_device_events);

        crash_point!("crypto.sync.pos.before");
        let pos = batch.pos.clone();
        self.state
            .write_replayable(move |tx| tx.set_sync_pos(SyncConnection::E2ee, &pos))
            .await?;
        crash_point!("crypto.sync.pos.after");
        Ok(E2eeChanges {
            to_device_events,
            room_keys: received.room_keys,
            verification_hold: received.verification_hold,
        })
    }

    async fn after_failure(&self, recovery: Recovery) -> Result<Round, CryptoError> {
        if recovery == Recovery::ResetConnection {
            self.state
                .write_replayable(|tx| tx.clear_sync_pos(SyncConnection::E2ee))
                .await?;
        }
        Ok(Round::Failed(recovery))
    }
}

impl Drop for E2eeSync {
    fn drop(&mut self) {
        self.driver.catch_up().unreachable();
    }
}

/// Why waiting keys were not looked for or taken in.
#[derive(Debug, thiserror::Error)]
pub enum KeysTrouble {
    /// A request failed, and the connection it went over says what to wait
    /// for before the next one.
    #[error("{0}")]
    Request(Box<NetError>, Recovery),
    #[error(transparent)]
    Other(#[from] CryptoError),
}

impl From<KeysTrouble> for CryptoError {
    fn from(trouble: KeysTrouble) -> Self {
        match trouble {
            KeysTrouble::Request(error, _) => (*error).into(),
            KeysTrouble::Other(error) => error,
        }
    }
}

/// The requests of a process that is after a room key, for the to-device
/// messages waiting on the server. Whoever goes on after a failure keeps
/// this, so that the failures add up to how long the server is left alone.
#[derive(Debug)]
pub struct WaitingKeys {
    connection: Connection,
}

impl Default for WaitingKeys {
    fn default() -> Self {
        Self {
            connection: Connection::push_keys(Generation::default()),
        }
    }
}

impl WaitingKeys {
    /// The probe after [`Recovery::Offline`] found the server up.
    pub fn on_reachable(&mut self) {
        self.connection.on_reachable();
    }

    async fn ask(&mut self, net: &Net, since: Option<String>) -> Result<SyncBatch, KeysTrouble> {
        let outgoing = self
            .connection
            .next_request(RequestInput {
                to_device_since: since,
                quiet_for: Duration::ZERO,
            })
            .map_err(CryptoError::from)?;
        let options = SendOptions::default().with_timeout(outgoing.deadline);
        match net.send_with(outgoing.request, options).await {
            Ok(response) => {
                let batch = self.connection.on_response(outgoing.token, response);
                Ok(batch.map_err(CryptoError::from)?)
            }
            Err(error) => {
                let recovery = self
                    .connection
                    .on_failure(outgoing.token, sync_failure(&error))
                    .map_err(CryptoError::from)?;
                Err(KeysTrouble::Request(Box::new(error), recovery))
            }
        }
    }

    /// Whether the server has to-device messages past the token of the
    /// crypto store, asked without the lease. Taking the lease has the app
    /// load its machine anew, which is only worth it for something to take
    /// in. Nothing is acknowledged past what the store holds, so the
    /// messages stay for whoever takes them in.
    pub async fn are_waiting(
        &mut self,
        access: &CryptoStoreAccess,
        net: &Net,
    ) -> Result<bool, KeysTrouble> {
        let since = access.to_device_token().await?;
        let batch = self.ask(net, since).await?;
        self.connection
            .set_aside(batch.id())
            .map_err(CryptoError::from)?;
        Ok(!batch.encryption.to_device_events.is_empty())
    }

    /// Takes in the to-device messages waiting on the server, all of them.
    /// Ends when the server has none left, under one lease: the main app may
    /// be sent the same ones meanwhile, but finds the token moved once it
    /// gets the lease, and drops them.
    ///
    /// Leaves device lists and one-time key counts to the main app, which
    /// hears of those on its own connection. A key used up here is replaced
    /// then. Call media keys are kept for the app, whose calls they are for.
    pub async fn take_in(&mut self, driver: &CryptoDriver, net: &Net) -> Result<(), KeysTrouble> {
        let guard = driver.guard().await?;
        loop {
            let since = guard.store().next_batch_token().await;
            let batch = self.ask(net, since.map_err(CryptoError::from)?).await?;
            let none_left = batch.encryption.to_device_events.is_empty();
            let stored = store_keys(driver, &guard, &batch).await;
            let settled = match stored {
                Ok(()) => self.connection.commit(batch.id()),
                Err(_) => self.connection.abandon(batch.id()).map(|_| ()),
            };
            stored?;
            settled.map_err(CryptoError::from)?;
            if none_left {
                // As before each take-in was a connection of its own, which
                // the server is not asked to remember past it.
                *self = Self::default();
                return Ok(());
            }
        }
    }
}

async fn store_keys(
    driver: &CryptoDriver,
    guard: &CryptoGuard,
    batch: &SyncBatch,
) -> Result<(), CryptoError> {
    if !driver.machine_is_current().await? {
        return Err(CryptoError::Outrun);
    }
    let changes = EncryptionSyncChanges {
        to_device_events: batch.encryption.to_device_events.clone(),
        changed_devices: &Default::default(),
        one_time_keys_counts: &Default::default(),
        unused_fallback_keys: None,
        next_batch_token: batch.encryption.to_device_next_batch.clone(),
    };
    let received = driver.receive_sync(guard, changes).await?;
    park_call_keys(guard, &received.to_device_events).await
}

/// [`WaitingKeys::take_in`] for whoever does not go on after a failure.
pub async fn take_in_waiting_keys(driver: &CryptoDriver, net: &Net) -> Result<(), CryptoError> {
    let taken = WaitingKeys::default().take_in(driver, net).await;
    Ok(taken?)
}

/// How long from `now` the server wants no request.
pub fn earliest_of(backoff: Backoff, now: SystemTime) -> Duration {
    match backoff.earliest {
        Some(EarliestRetry::After(delay)) => delay,
        Some(EarliestRetry::At(time)) => time.duration_since(now).unwrap_or_default(),
        None => Duration::ZERO,
    }
}

/// The failure of a sync request, from the type of the error alone.
pub fn sync_failure(error: &NetError) -> SyncFailure {
    match error {
        NetError::Api(error) => SyncFailure::from_error(error),
        NetError::Throttled(throttled) => SyncFailure::RateLimited {
            retry_after: throttled
                .retry_after
                .as_ref()
                .map(|retry_after| match retry_after {
                    RetryAfter::Delay(delay) => EarliestRetry::After(*delay),
                    RetryAfter::DateTime(time) => EarliestRetry::At(*time),
                }),
        },
        NetError::NotSignedIn => SyncFailure::InvalidSession,
        NetError::Refresh(_) if error.session_validity() == SessionValidity::Invalid => {
            SyncFailure::InvalidSession
        }
        NetError::Refresh(_) | NetError::Transport(_) => SyncFailure::Transport,
        other => SyncFailure::Malformed {
            detail: other.to_string(),
        },
    }
}
