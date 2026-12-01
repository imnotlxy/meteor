//! Sends what the machine wants sent.
//!
//! The loop runs when woken, never by a clock. A request that fails stays with
//! the machine, which offers it again: [`CryptoDriver::wake_outgoing`] comes
//! with every sync round and as soon as sync finds the server answering again,
//! so being back online is what gets it out.

use super::{
    driver::{CryptoDriver, CryptoError, CryptoGuard},
    key_queries::{self, Asked, TakenIn},
    pause,
};
use futures_util::{StreamExt, TryStreamExt, future::BoxFuture, stream};
use matrix_sdk_crypto::{
    EncryptionSettings, OlmError, OlmMachine, SessionRecipientCollectionError,
    types::{
        events::room::encrypted::RoomEncryptedEventContent as SdkEncryptedContent,
        requests::{AnyOutgoingRequest, OutgoingRequest, RoomMessageRequest, ToDeviceRequest},
    },
};
use meteor_faults::crash_point;
use meteor_net::{Net, SendOptions};
use ruma::{
    OwnedDeviceId, OwnedTransactionId, OwnedUserId, RoomId, TransactionId, UserId,
    api::client::{
        keys::{claim_keys, get_keys},
        message::send_message_event,
        to_device::send_event_to_device,
    },
    events::AnyMessageLikeEventContent,
    serde::Raw,
};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    iter, panic,
    sync::{Arc, Mutex as StdMutex, MutexGuard, PoisonError},
};
use tokio::{
    sync::{OwnedMutexGuard, Semaphore, watch},
    task::JoinSet,
};

/// As many as `matrix-sdk` sent at once.
pub(super) const MAX_CONCURRENT_REQUESTS: usize = 20;

/// What the requests of the machine need from the rest of the account.
pub trait OutgoingHost: Send + Sync {
    /// Sends a verification message to its room, which encrypts it if the room
    /// is encrypted, under the transaction ID of `request`.
    /// `verifying` is the user of the verification the message is a step
    /// of, when the one who asked for it knows.
    fn send_room_message<'a>(
        &'a self,
        request: &'a RoomMessageRequest,
        verifying: Option<&'a UserId>,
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
    owed: Arc<StdMutex<Vec<(OutgoingRequest, OwnedUserId)>>>,
    rounds: Arc<watch::Sender<u64>>,
}

impl OutgoingRequests {
    pub fn new(driver: CryptoDriver, net: Net, host: Arc<dyn OutgoingHost>) -> Self {
        Self {
            driver,
            net,
            host,
            owed: Arc::default(),
            rounds: Arc::default(),
        }
    }

    /// Moves with every request that got through and every look for more,
    /// for whoever waits for the machine to be rid of a request or to be
    /// asked for its requests again.
    pub(super) fn rounds(&self) -> watch::Receiver<u64> {
        self.rounds.subscribe()
    }

    fn round_over(&self) {
        self.rounds.send_modify(|rounds| *rounds += 1);
    }

    /// Has a request the machine handed over go out with those it keeps, so
    /// that it is offered again until it is through, as they are. The flow
    /// with `verifying` it belongs to may be gone from the machine by then.
    pub(super) fn owe(&self, request: OutgoingRequest, verifying: OwnedUserId) {
        self.owed_requests().push((request, verifying));
        self.driver.wake_outgoing();
    }

    fn owed_requests(&self) -> MutexGuard<'_, Vec<(OutgoingRequest, OwnedUserId)>> {
        self.owed.lock().unwrap_or_else(PoisonError::into_inner)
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
        let started = self.start_pending_requests(in_flight).await;
        self.round_over();
        started
    }

    async fn start_pending_requests(&self, in_flight: &mut InFlight) -> Result<(), CryptoError> {
        let guard = self.driver.guard_between_syncs().await?;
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
        let mut requests: Vec<_> = (guard.outgoing_requests().await?)
            .into_iter()
            .map(|outgoing| (outgoing, None))
            .collect();
        drop(guard);
        let owed = self.owed_requests().clone();
        requests.extend(
            owed.into_iter()
                .map(|(outgoing, with)| (outgoing, Some(with))),
        );
        requests.retain(|(outgoing, _)| !in_flight.has(outgoing));
        for (outgoing, verifying) in requests {
            let id = outgoing.request_id().to_owned();
            let kind = Kind::of(&outgoing);
            let this = self.clone();
            in_flight.start(id.clone(), kind, async move {
                this.send_verifying(outgoing, verifying.as_deref()).await?;
                this.owed_requests()
                    .retain(|(owed, _)| *owed.request_id() != *id);
                Ok(())
            });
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

    /// Asks the server for the devices of those of `users` the machine knows
    /// nothing certain about, however they came up: a server need not tell of
    /// keys uploaded before it had a room in common with us, and sending has
    /// to know of every device all the same.
    pub(super) async fn query_unknown_devices(
        &self,
        users: &BTreeSet<OwnedUserId>,
    ) -> Result<(), CryptoError> {
        let guard = self.driver.guard().await?;
        guard
            .update_tracked_users(users.iter().map(AsRef::as_ref))
            .await?;
        let tracked = guard.store().load_tracked_users().await?;
        let stale = tracked
            .iter()
            .filter(|tracked| tracked.dirty && users.contains(&tracked.user_id))
            .map(|tracked| tracked.user_id.as_ref());
        let (id, request) = guard.query_keys_for_users(stale);
        drop(guard);
        if !request.device_keys.is_empty() {
            let host = Some(&*self.host);
            query_keys(&self.driver, &self.net, &id, request.device_keys, host).await?;
        }
        Ok(())
    }

    async fn deliver_room_key(
        &self,
        guard: &CryptoGuard,
        requests: Vec<Arc<ToDeviceRequest>>,
    ) -> Result<(), CryptoError> {
        stream::iter(requests)
            .map(|request| async move {
                let response = self.send_to_device(&request, SendOptions::default());
                let response = response.await?;
                pause::at("crypto.key_share.sent").await;
                guard
                    .mark_request_as_sent(&request.txn_id, &response)
                    .await?;
                Ok::<_, CryptoError>(())
            })
            .buffer_unordered(MAX_CONCURRENT_REQUESTS)
            .try_collect()
            .await
    }

    /// Encrypts an event for the devices of `users`, which get the room's key
    /// first if they miss it. Who may read a message is settled here, so
    /// `users` has to be everyone: the caller has to hold off other events of
    /// the room, and has to know all its members.
    ///
    /// The lease stays with this across the sending of the key, unlike for
    /// other requests: what the machine knows of a key being shared doesn't
    /// outlive it, and a rebuilt machine would take the key to have reached
    /// nobody and leave the recipients with what they can't read. So that it
    /// is only for one try: whatever fails gives up the key and the lease, and
    /// it is on the caller to wait and call this again, with other processes
    /// free to use the store meanwhile.
    pub async fn encrypt_for(
        &self,
        room_id: &RoomId,
        users: &BTreeSet<OwnedUserId>,
        settings: EncryptionSettings,
        hold_back: HoldBack,
        event_type: &str,
        content: &Raw<AnyMessageLikeEventContent>,
    ) -> Result<Raw<SdkEncryptedContent>, CryptoError> {
        let encrypted = self
            .encrypt_in_one_turn(room_id, users, settings, hold_back, event_type, content)
            .await;
        encrypted.map_err(|error| match self.driver.lost_turn() {
            true => CryptoError::Outrun,
            false => error,
        })
    }

    async fn encrypt_in_one_turn(
        &self,
        room_id: &RoomId,
        users: &BTreeSet<OwnedUserId>,
        settings: EncryptionSettings,
        hold_back: HoldBack,
        event_type: &str,
        content: &Raw<AnyMessageLikeEventContent>,
    ) -> Result<Raw<SdkEncryptedContent>, CryptoError> {
        self.query_unknown_devices(users).await?;
        self.establish_sessions(users.iter().map(AsRef::as_ref))
            .await?;
        let guard = self.driver.guard_between_syncs().await?;
        let settled = self.driver.identities_settled().await;
        let mut changed = changed_verified_identities(&guard, users).await?;
        if let HoldBack::AllButTheVerified(verifying) = &hold_back
            && let Some(verified) = verified_by(&guard, &changed, verifying.as_deref(), content)
        {
            changed.retain(|user| *user != verified);
        }
        if !changed.is_empty() {
            return Err(OlmError::SessionRecipientCollectionError(
                SessionRecipientCollectionError::VerifiedUserChangedIdentity(changed),
            )
            .into());
        }
        pause::at("crypto.key_share.recipients_checked").await;
        let shared = guard
            .share_room_key(room_id, users.iter().map(AsRef::as_ref), settings)
            .await;
        drop(settled);
        let guard = guard.into_guard();
        crash_point!("send.key_share.after");
        let delivered = match shared {
            Ok(requests) => self.deliver_room_key(&guard, requests).await,
            Err(error) => Err(error.into()),
        };
        if let Err(error) = delivered {
            // A key that reached some of them is no key to go on with: what
            // comes of the next attempt has to reach all.
            guard.discard_room_key(room_id).await?;
            return Err(error);
        }
        let encrypted = guard
            .encrypt_room_event_raw(room_id, event_type, content)
            .await
            .map_err(|error| CryptoError::Encrypting(Box::new(error)))?;
        Ok(encrypted.content)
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

    /// Fetches the device keys of `users` the machine has no current ones of,
    /// taking on tracking them.
    pub async fn query_users(
        &self,
        users: impl Iterator<Item = &UserId>,
    ) -> Result<(), CryptoError> {
        let (id, request) = self.driver.guard().await?.query_keys_for_users(users);
        let host = Some(&*self.host);
        query_keys(&self.driver, &self.net, &id, request.device_keys, host).await?;
        Ok(())
    }

    /// Gets `request` through, however long that takes.
    pub(super) async fn deliver_to_device(
        &self,
        request: &ToDeviceRequest,
    ) -> Result<(), CryptoError> {
        let response = self
            .send_to_device(request, SendOptions::until_cancelled())
            .await?;
        let guard = self.driver.guard().await?;
        guard
            .mark_request_as_sent(&request.txn_id, &response)
            .await?;
        Ok(())
    }

    async fn send_to_device(
        &self,
        request: &ToDeviceRequest,
        options: SendOptions,
    ) -> Result<send_event_to_device::v3::Response, CryptoError> {
        let to_device = send_event_to_device::v3::Request::new_raw(
            request.event_type.clone(),
            request.txn_id.clone(),
            request.messages.clone(),
        );
        Ok(self.net.send_with(to_device, options).await?)
    }

    pub(super) async fn send(&self, outgoing: OutgoingRequest) -> Result<(), CryptoError> {
        self.send_verifying(outgoing, None).await
    }

    /// Sends now what [`Self::owe`] would have go out with the next round.
    pub(super) async fn send_for_flow(
        &self,
        outgoing: OutgoingRequest,
        verifying: &UserId,
    ) -> Result<(), CryptoError> {
        self.send_verifying(outgoing, Some(verifying)).await
    }

    async fn send_verifying(
        &self,
        outgoing: OutgoingRequest,
        verifying: Option<&UserId>,
    ) -> Result<(), CryptoError> {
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
                self.deliver_to_device(request).await?;
            }
            AnyOutgoingRequest::SignatureUpload(request) => {
                let response = self.net.send_with(request.clone(), persistent).await?;
                let guard = self.driver.guard().await?;
                guard.mark_request_as_sent(id, &response).await?;
            }
            AnyOutgoingRequest::RoomMessage(request) => {
                let response = self.host.send_room_message(request, verifying).await?;
                let guard = self.driver.guard().await?;
                guard.mark_request_as_sent(id, &response).await?;
            }
        }
        self.round_over();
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
    let options = SendOptions::until_cancelled();
    let answer = ask_for_keys(driver, net, device_keys, options).await?;
    take_in_keys(driver, request_id, &answer, host).await?;
    Ok(answer.response)
}

/// What the server answered to a keys query, and when it was asked.
pub(super) struct KeysAnswer {
    asked: Asked,
    seen: TakenIn,
    pub(super) response: get_keys::v3::Response,
}

/// The network half of [`query_keys`], for which no lease may be held.
pub(super) async fn ask_for_keys(
    driver: &CryptoDriver,
    net: &Net,
    device_keys: BTreeMap<OwnedUserId, Vec<OwnedDeviceId>>,
    options: SendOptions,
) -> Result<KeysAnswer, CryptoError> {
    let mut request = get_keys::v3::Request::new();
    request.device_keys = device_keys;
    let seen = key_queries::taken_in_so_far(driver.olm_store()).await?;
    let ask = || driver.key_queries().ask();
    let (response, asked) = net.send_stamped(request, options, ask).await?;
    Ok(KeysAnswer {
        asked,
        seen,
        response,
    })
}

/// Gives the machine the answer to the key query it made as `request_id`,
/// but for what an answer asked later told of already.
pub(super) async fn take_in_keys(
    driver: &CryptoDriver,
    request_id: &TransactionId,
    answer: &KeysAnswer,
    host: Option<&dyn OutgoingHost>,
) -> Result<(), CryptoError> {
    let guard = driver.guard().await?;
    // On a task of its own, as stopping between the record that covers what
    // another process took in and the machine taking the answer in would
    // leave the users of the answer to be asked about by nobody.
    let taking_in = tokio::spawn(take_in_under(
        driver.clone(),
        guard.clone(),
        request_id.to_owned(),
        answer.asked,
        answer.seen,
        answer.response.clone(),
    ));
    let response = taking_in.await.map_err(|_| CryptoError::ShuttingDown)??;

    if response.device_keys.contains_key(guard.user_id()) {
        driver.update_own_verification().await;
    }
    if let Some(host) = host {
        host.keys_queried(&response);
    }
    Ok(())
}

/// What of `response` the machine took in, under `guard`.
async fn take_in_under(
    driver: CryptoDriver,
    guard: CryptoGuard,
    request_id: OwnedTransactionId,
    asked: Asked,
    seen: TakenIn,
    response: get_keys::v3::Response,
) -> Result<get_keys::v3::Response, CryptoError> {
    let changing = driver.identities_changing().await;
    let store = driver.olm_store();
    let process = driver.holder().name();
    let users = response.device_keys.keys();
    let elsewhere = key_queries::taken_in_elsewhere(store, process, seen, users).await?;
    let response = (driver.key_queries())
        .current(asked, &response, &elsewhere)
        .into_owned();
    // Before the record of this process covers that of another: answers
    // asked before this one must not be taken in over what that process
    // took in, whether or not this one makes it into the machine.
    driver.key_queries().taken_in(asked, &response);
    let taken_in = async {
        key_queries::record_taken_in(store, process, response.device_keys.keys()).await?;
        guard.mark_request_as_sent(&request_id, &response).await?;
        Ok::<_, CryptoError>(())
    }
    .await;
    drop(changing);
    if let Err(error) = taken_in {
        let users = response.device_keys.keys().cloned().collect();
        if let Err(error) = ask_again_about(&driver, &guard, &users).await {
            eprintln!("meteor: users of a keys query not taken in stay as they are: {error}");
        }
        return Err(error);
    }
    ask_again_about(&driver, &guard, &elsewhere).await?;
    Ok(response)
}

/// Has `users` asked about again: their answer was left out for what another
/// process took in, and may have been the newer one, or the machine failed to
/// take it in. The machine has no way to mark only them.
async fn ask_again_about(
    driver: &CryptoDriver,
    guard: &CryptoGuard,
    users: &BTreeSet<OwnedUserId>,
) -> Result<(), CryptoError> {
    if users.is_empty() {
        return Ok(());
    }
    let tracked = guard.store().load_tracked_users().await?;
    let up_to_date = tracked
        .iter()
        .any(|tracked| !tracked.dirty && users.contains(&tracked.user_id));
    if up_to_date {
        guard.mark_all_tracked_users_as_dirty().await?;
        driver.wake_outgoing();
    }
    Ok(())
}

/// Whom a replaced verified identity keeps a room key from.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HoldBack {
    /// Everyone in the room with one: what the user writes.
    EveryChangedIdentity,
    /// All of them but the user a verification step is with. Verifying them
    /// is one way out, and their new identity gets nothing through this but
    /// the steps: the key goes to them at its current index, and every
    /// message after goes through the check again. The user is given when
    /// known: a cancel can go out after its flow is gone from the machine.
    AllButTheVerified(Option<OwnedUserId>),
}

/// The user of `changed` that `content`, a step of a verification in a room,
/// is with: `verifying`, the one a request is to, or the one the flow it
/// goes on is with.
fn verified_by(
    machine: &OlmMachine,
    changed: &[OwnedUserId],
    verifying: Option<&UserId>,
    content: &Raw<AnyMessageLikeEventContent>,
) -> Option<OwnedUserId> {
    if let Some(verifying) = verifying {
        return changed.iter().find(|user| *user == verifying).cloned();
    }
    let content = content
        .deserialize_as_unchecked::<serde_json::Value>()
        .ok()?;
    if content["msgtype"] == "m.key.verification.request" {
        let to = content["to"].as_str()?;
        return changed.iter().find(|user| *user == to).cloned();
    }
    let flow_id = content["m.relates_to"]["event_id"].as_str()?;
    changed
        .iter()
        .find(|user| machine.get_verification_request(user, flow_id).is_some())
        .cloned()
}

/// Members of `users` other than this account's own user whose verified
/// identity was replaced. Checked under the lease that shares the key, and
/// with keys of others held off until it is shared, so nothing changes in
/// between. The strategies of the machine that refuse these also refuse
/// unsigned devices of verified users, or users without cross-signing, which
/// this client goes on sharing with.
async fn changed_verified_identities(
    machine: &OlmMachine,
    users: &BTreeSet<OwnedUserId>,
) -> Result<Vec<OwnedUserId>, CryptoError> {
    let mut changed = Vec::new();
    for user_id in users.iter().filter(|user| *user != machine.user_id()) {
        let identity = machine.get_identity(user_id, None).await?;
        if identity.is_some_and(|identity| identity.has_verification_violation()) {
            changed.push(user_id.clone());
        }
    }
    Ok(changed)
}
