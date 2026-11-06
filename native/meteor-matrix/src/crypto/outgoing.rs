//! Sends what the machine wants sent.
//!
//! The loop runs when woken, never by a clock. A request that fails stays with
//! the machine, which offers it again: [`CryptoDriver::wake_outgoing`] comes
//! with every sync round, so being back online is what gets it out.

use super::driver::{CryptoDriver, CryptoError};
use futures_util::future::BoxFuture;
use matrix_sdk_crypto::types::requests::{AnyOutgoingRequest, OutgoingRequest, RoomMessageRequest};
use meteor_net::{Net, SendOptions};
use ruma::{
    OwnedDeviceId, OwnedTransactionId, OwnedUserId, TransactionId, UserId,
    api::client::{
        keys::{claim_keys, get_keys},
        message::send_message_event,
        to_device::send_event_to_device,
    },
};
use std::{
    collections::{BTreeMap, HashMap},
    iter, panic,
    sync::Arc,
};
use tokio::{
    sync::{OwnedMutexGuard, Semaphore},
    task::JoinSet,
};

/// As many as `matrix-sdk` sent at once.
pub(super) const MAX_CONCURRENT_REQUESTS: usize = 20;

/// What the requests of the machine need from the rest of the account.
pub trait OutgoingHost: Send + Sync {
    /// Sends a verification message to its room, which encrypts it if the room
    /// is encrypted, under the transaction ID of `request`.
    fn send_room_message<'a>(
        &'a self,
        request: &'a RoomMessageRequest,
    ) -> BoxFuture<'a, Result<send_message_event::v3::Response, CryptoError>>;

    /// New device keys are in the machine.
    fn keys_queried(&self, _response: &get_keys::v3::Response) {}
}

/// What kind of work is under way, as far as asking the machine for more
/// could repeat it.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Kind {
    KeysUpload,
    KeysQuery,
    KeysClaim,
    Other,
}

impl Kind {
    fn of(outgoing: &OutgoingRequest) -> Self {
        match outgoing.request() {
            AnyOutgoingRequest::KeysUpload(_) => Self::KeysUpload,
            AnyOutgoingRequest::KeysQuery(_) => Self::KeysQuery,
            AnyOutgoingRequest::KeysClaim(_) => Self::KeysClaim,
            _ => Self::Other,
        }
    }
}

/// The requests on their way. Each goes at its own pace, so one that a server
/// keeps refusing or throttling holds up nothing else, and on a task of its
/// own: taking in an answer holds locks of the machine, which looking for more
/// requests would otherwise wait for without letting the answer finish.
/// Dropping this cancels them.
pub(super) struct InFlight {
    kinds: HashMap<OwnedTransactionId, Kind>,
    answers: JoinSet<(OwnedTransactionId, Result<(), CryptoError>)>,
    sending: Arc<Semaphore>,
}

impl Default for InFlight {
    fn default() -> Self {
        Self {
            kinds: HashMap::new(),
            answers: JoinSet::new(),
            sending: Arc::new(Semaphore::new(MAX_CONCURRENT_REQUESTS)),
        }
    }
}

impl InFlight {
    pub(super) fn start(
        &mut self,
        id: OwnedTransactionId,
        kind: Kind,
        work: impl Future<Output = Result<(), CryptoError>> + Send + 'static,
    ) {
        self.kinds.insert(id.clone(), kind);
        let sending = self.sending.clone();
        self.answers.spawn(async move {
            let turn = sending.acquire_owned().await;
            let answer = match turn {
                Ok(_turn) => work.await,
                Err(_) => Err(CryptoError::ShuttingDown),
            };
            (id, answer)
        });
    }

    /// The machine makes up a new ID for key uploads and queries each time it
    /// is asked, so these go by kind. It also offers the claim for broken
    /// sessions here, which is the one [`OutgoingRequests::start_pending`] got
    /// from it already, and sending both would use up a one-time key for
    /// nothing.
    fn has(&self, outgoing: &OutgoingRequest) -> bool {
        match Kind::of(outgoing) {
            Kind::KeysClaim => true,
            Kind::Other => self.kinds.contains_key(outgoing.request_id()),
            kind => self.kinds.values().any(|other| *other == kind),
        }
    }

    /// Looking for more waits for this where it can, see
    /// [`OutgoingRequests::start_pending`].
    fn querying(&self) -> bool {
        self.kinds.values().any(|kind| *kind == Kind::KeysQuery)
    }

    async fn next_answer(&mut self) -> Option<Result<(), CryptoError>> {
        let (id, answer) = match self.answers.join_next().await? {
            Ok(finished) => finished,
            Err(error) => panic::resume_unwind(error.into_panic()),
        };
        self.kinds.remove(&id);
        Some(answer)
    }
}

/// The sending side of one account. Nothing here keeps the lease while
/// waiting for a server, only to take in the answer: however long a request
/// needs, other processes can go on using the store.
#[derive(Clone)]
pub struct OutgoingRequests {
    driver: CryptoDriver,
    net: Net,
    host: Arc<dyn OutgoingHost>,
}

impl OutgoingRequests {
    pub fn new(driver: CryptoDriver, net: Net, host: Arc<dyn OutgoingHost>) -> Self {
        Self { driver, net, host }
    }

    /// Sends pending requests whenever woken, until dropped, which cancels
    /// the requests under way. The first pass needs no waking: requests may
    /// be left over from the last run.
    pub async fn run(&self) {
        let mut in_flight = InFlight::default();
        let mut look_for_more = true;
        loop {
            if look_for_more {
                // A failure leaves its request pending for the next wake.
                let _ = self.start_pending(&mut in_flight).await;
            }
            look_for_more = tokio::select! {
                () = self.driver.inner.wake.notified() => true,
                Some(answer) = in_flight.next_answer() => answer.is_ok() && !in_flight.querying(),
            };
        }
    }

    /// Sends what is pending, and what the answers bring up, until nothing is
    /// left to try. A failure doesn't stop other requests; the first one is
    /// what this returns then.
    pub async fn send_pending(&self) -> Result<(), CryptoError> {
        let mut in_flight = InFlight::default();
        self.start_pending(&mut in_flight).await?;
        let mut failure = None;
        while let Some(answer) = in_flight.next_answer().await {
            match answer {
                Ok(()) if failure.is_none() && !in_flight.querying() => {
                    self.start_pending(&mut in_flight).await?;
                }
                Ok(()) => {}
                Err(error) => failure = failure.or(Some(error)),
            }
        }
        failure.map_or(Ok(()), Err)
    }

    async fn start_pending(&self, in_flight: &mut InFlight) -> Result<(), CryptoError> {
        let guard = self.driver.guard().await?;
        // No users: this is what unwedges a session that broke, which the
        // machine knows of by itself.
        if let Ok(claiming) = self.driver.inner.key_claim.clone().try_lock_owned()
            && let Some((id, request)) = guard.get_missing_sessions(iter::empty()).await?
        {
            let this = self.clone();
            let claim_id = id.clone();
            let claim = async move { this.claim(claiming, claim_id, request).await };
            in_flight.start(id, Kind::KeysClaim, claim);
        }
        // Asking resets the machine's record of a keys query under way, whose
        // answer then leaves its users to be queried once more. There is no
        // asking for to-device messages alone, and a wake has to get these out
        // however long a query takes, so that second query is the price.
        let mut requests = guard.outgoing_requests().await?;
        drop(guard);
        requests.retain(|outgoing| !in_flight.has(outgoing));
        for outgoing in requests {
            let id = outgoing.request_id().to_owned();
            let kind = Kind::of(&outgoing);
            let this = self.clone();
            in_flight.start(id, kind, async move { this.send(outgoing).await });
        }
        Ok(())
    }

    /// Sets up Olm sessions with the devices of `users` that have none, which
    /// sending a room key to them takes.
    pub async fn establish_sessions(
        &self,
        users: impl Iterator<Item = &UserId>,
    ) -> Result<(), CryptoError> {
        let claiming = self.driver.inner.key_claim.clone().lock_owned().await;
        let missing = self
            .driver
            .guard()
            .await?
            .get_missing_sessions(users)
            .await?;
        if let Some((id, request)) = missing {
            self.claim(claiming, id, request).await?;
            // Room key requests of those devices were waiting for this session.
            self.driver.wake_outgoing();
        }
        Ok(())
    }

    async fn claim(
        &self,
        _claiming: OwnedMutexGuard<()>,
        id: OwnedTransactionId,
        request: claim_keys::v3::Request,
    ) -> Result<(), CryptoError> {
        let response = self
            .net
            .send_with(request, SendOptions::until_cancelled())
            .await?;
        let guard = self.driver.guard().await?;
        guard.mark_request_as_sent(&id, &response).await?;
        Ok(())
    }

    pub(super) async fn send(&self, outgoing: OutgoingRequest) -> Result<(), CryptoError> {
        let id = outgoing.request_id();
        let persistent = SendOptions::until_cancelled();
        match outgoing.request() {
            AnyOutgoingRequest::KeysQuery(request) => {
                let host = Some(&*self.host);
                let device_keys = request.device_keys.clone();
                query_keys(&self.driver, &self.net, id, device_keys, host).await?;
            }
            AnyOutgoingRequest::KeysUpload(request) => {
                let response = self.net.send_with(request.clone(), persistent).await?;
                let guard = self.driver.guard().await?;
                guard.mark_request_as_sent(id, &response).await?;
            }
            AnyOutgoingRequest::KeysClaim(_) => {}
            AnyOutgoingRequest::ToDeviceRequest(request) => {
                let to_device = send_event_to_device::v3::Request::new_raw(
                    request.event_type.clone(),
                    request.txn_id.clone(),
                    request.messages.clone(),
                );
                let response = self.net.send_with(to_device, persistent).await?;
                let guard = self.driver.guard().await?;
                guard.mark_request_as_sent(id, &response).await?;
            }
            AnyOutgoingRequest::SignatureUpload(request) => {
                let response = self.net.send_with(request.clone(), persistent).await?;
                let guard = self.driver.guard().await?;
                guard.mark_request_as_sent(id, &response).await?;
            }
            AnyOutgoingRequest::RoomMessage(request) => {
                let response = self.host.send_room_message(request).await?;
                let guard = self.driver.guard().await?;
                guard.mark_request_as_sent(id, &response).await?;
            }
        }
        Ok(())
    }
}

/// Fetches device keys into the machine.
pub(super) async fn query_keys(
    driver: &CryptoDriver,
    net: &Net,
    request_id: &TransactionId,
    device_keys: BTreeMap<OwnedUserId, Vec<OwnedDeviceId>>,
    host: Option<&dyn OutgoingHost>,
) -> Result<get_keys::v3::Response, CryptoError> {
    let mut request = get_keys::v3::Request::new();
    request.device_keys = device_keys;
    let response = net
        .send_with(request, SendOptions::until_cancelled())
        .await?;
    let guard = driver.guard().await?;
    guard.mark_request_as_sent(request_id, &response).await?;

    if response.device_keys.contains_key(guard.user_id()) {
        driver.update_own_verification().await;
    }
    if let Some(host) = host {
        host.keys_queried(&response);
    }
    Ok(response)
}
