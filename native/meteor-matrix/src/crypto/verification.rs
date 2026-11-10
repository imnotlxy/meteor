//! Emoji (SAS) verification, driven by the state of its verification request.
//!
//! Every flow has its own slot, keyed by the other user and the flow ID, so
//! concurrent flows never overwrite each other. One task per flow follows the
//! request's `changes()` and its current SAS. When both sides start SAS the
//! machine keeps one of the starts and the request transitions again, and the
//! task switches to whichever SAS was kept.
//!
//! Only the requester starts on its own. The machine cancels both sides when
//! a start is created after the other side's start was processed, so it must
//! start before processing anything the other side sent after its ready
//! event: the requester starts while the ready event is delivered, which
//! comes before its connection takes in the next response. The accepter has
//! no such point, as its start would have to read the identity store while a
//! connection may process the other side's start. So it waits for the other
//! side to start, which Element X does on its own, and starts only when the
//! user asks (for peers like Element Web that wait as well), accepting that a
//! start the other side sends at that very moment cancels both.
//!
//! Replies of the machine go out as soon as it has them: everything that hands
//! it an event wakes the sending side. A room of a flow stays subscribed
//! until the flow ends, and when its timeline comes with a gap, the gap is
//! paged through and handed to the machine like the rest, as a step the
//! machine never saw would leave both sides waiting.
//!
//! Room keys travel apart from the events they open, so an encrypted event
//! whose key is missing is held until its key arrives, for as long as a
//! verification can live at all: it may be a request or a step.
//!
//! The other side's done event moves the request to done whatever its SAS is
//! at, so only the SAS tells whether this side is done, and a done event
//! before this side confirmed is cancelled. One after this side confirmed but
//! ahead of the other side's MAC is allowed, and waits in
//! [`super::early_dones`] for the MAC. The SAS turns done before the machine
//! writes the trust it brings, which writes nothing when what was compared
//! changed meanwhile or the write fails, so the flow waits for the machine to
//! let go of the guard and the flow steps and then looks whether the trust
//! is stored. Cancels look again under both as well.
//!
//! A flow that timed out ends when [`verification_timeout`] says so, not with
//! whichever sync comes next.
//!
//! Finished flows stay until the UI dismisses them, so their outcome cannot be
//! missed.

use super::{
    driver::CryptoError,
    security::{Security, ToDeviceHead},
    security_error::SecurityError,
    verification_timeout,
};
use futures_util::{Stream, StreamExt};
use matrix_sdk_common::deserialized_responses::DecryptedRoomEvent;
use matrix_sdk_crypto::{
    CryptoStoreError, DecryptionSettings, RoomEventDecryptionResult, Sas, SasState,
    TrustRequirement, UserIdentity, UserIdentityData, VerificationRequest,
    VerificationRequestState,
    types::{
        events::room::encrypted::EncryptedEvent,
        requests::{AnyOutgoingRequest, OutgoingVerificationRequest},
    },
};
use meteor_dto::{
    ErrorCode, HubError, VerificationCancelCodeData, VerificationCancellationData,
    VerificationEmojiData, VerificationFlowData, VerificationFlowStateData,
};
use meteor_net::NetError;
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UserId,
    api::{Direction, client::message::get_message_events},
    events::{
        AnyMessageLikeEvent, AnySyncTimelineEvent, AnyTimelineEvent, AnyToDeviceEvent,
        key::verification::{VerificationMethod, cancel::CancelCode},
        room::message::MessageType,
    },
    serde::Raw,
};
use serde::Deserialize;
use std::{
    collections::{BTreeSet, HashSet},
    pin::Pin,
    sync::{Arc, Mutex as StdMutex, MutexGuard, PoisonError},
    time::Duration,
};
use tokio::sync::{Notify, watch};
use tokio_util::sync::CancellationToken;

const REQUEST_TO_DEVICE: &str = "m.key.verification.request";
const READY: &str = "m.key.verification.ready";
const VERIFICATION_PREFIX: &str = "m.key.verification.";
const ROOM_MESSAGE: &str = "m.room.message";
const ROOM_ENCRYPTED: &str = "m.room.encrypted";
/// The spec's limit on how long a request stays valid.
const VERIFICATION_LIFETIME: Duration = Duration::from_secs(10 * 60);

const MISSED_STEPS: &str =
    "Some verification messages never arrived. Start the verification again.";
const TRUST_NOT_WRITTEN: &str =
    "The verification left neither the other device nor its identity trusted. Start it again.";
const MACHINE_REPLACED: &str =
    "Encryption was reloaded during the verification. Start the verification again.";
/// Pages of a gap, as big as the server likes them.
const GAP_PAGE: u32 = 100;

#[derive(Clone)]
struct Flow {
    user_id: OwnedUserId,
    flow_id: String,
    /// The device the request names before the other side answers.
    device_hint: String,
    request: VerificationRequest,
    sas: Option<Sas>,
    /// Whether the user said the emoji differ. The machine sends the same
    /// mismatched-SAS cancel when its own MAC check fails, which must not be
    /// shown as the user's report.
    reported_mismatch: bool,
    outcome: Option<FlowOutcome>,
}

impl Flow {
    fn is(&self, user_id: &str, flow_id: &str) -> bool {
        self.user_id.as_str() == user_id && self.flow_id == flow_id
    }
}

#[derive(Clone)]
enum FlowOutcome {
    Done,
    Cancelled(VerificationCancellationData),
}

/// The verification side of [`Security`].
pub(super) struct VerificationSide {
    flows: StdMutex<Vec<Flow>>,
    rooms: watch::Sender<BTreeSet<OwnedRoomId>>,
    /// The events of flow rooms that reached the machine, which takes a step
    /// it sees twice for a violation of the protocol.
    fed_events: StdMutex<HashSet<OwnedEventId>>,
    held_events: StdMutex<Vec<HeldEvent>>,
    /// For a key that came while its event was on the way to `held_events`.
    held_event_late: Notify,
    /// How many flows are followed, for tests to wait for them to stop.
    #[cfg(test)]
    pub(super) running_flows: watch::Sender<usize>,
}

/// Counts a flow as followed while it lives.
#[cfg(test)]
struct RunningFlow(watch::Sender<usize>);

#[cfg(test)]
impl RunningFlow {
    fn enter(running: &watch::Sender<usize>) -> Self {
        running.send_modify(|running| *running += 1);
        Self(running.clone())
    }
}

#[cfg(test)]
impl Drop for RunningFlow {
    fn drop(&mut self) {
        self.0.send_modify(|running| *running -= 1);
    }
}

/// An encrypted room event that may turn out to belong to a verification.
struct HeldEvent {
    room_id: OwnedRoomId,
    sent: MilliSecondsSinceUnixEpoch,
    raw: Raw<EncryptedEvent>,
}

impl HeldEvent {
    fn can_still_matter(sent: MilliSecondsSinceUnixEpoch) -> bool {
        let now = MilliSecondsSinceUnixEpoch::now().get();
        let age = u64::from(now).saturating_sub(u64::from(sent.get()));
        age < VERIFICATION_LIFETIME.as_millis() as u64
    }
}

impl Default for VerificationSide {
    fn default() -> Self {
        Self {
            flows: StdMutex::default(),
            rooms: watch::Sender::new(BTreeSet::new()),
            fed_events: StdMutex::default(),
            held_events: StdMutex::default(),
            held_event_late: Notify::new(),
            #[cfg(test)]
            running_flows: watch::Sender::new(0),
        }
    }
}

impl VerificationSide {
    fn flows(&self) -> MutexGuard<'_, Vec<Flow>> {
        self.flows.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn held_events(&self) -> MutexGuard<'_, Vec<HeldEvent>> {
        self.held_events
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    fn fed_events(&self) -> MutexGuard<'_, HashSet<OwnedEventId>> {
        self.fed_events
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    fn find(&self, user_id: &str, flow_id: &str) -> Option<Flow> {
        self.flows()
            .iter()
            .find(|flow| flow.is(user_id, flow_id))
            .cloned()
    }

    fn update(&self, user_id: &UserId, flow_id: &str, update: impl FnOnce(&mut Flow)) {
        if let Some(flow) = self
            .flows()
            .iter_mut()
            .find(|flow| flow.is(user_id.as_str(), flow_id))
        {
            update(flow);
        }
    }

    fn publish_rooms(&self) {
        let rooms: BTreeSet<_> = self
            .flows()
            .iter()
            .filter(|flow| flow.outcome.is_none())
            .filter_map(|flow| flow.request.room_id().map(ToOwned::to_owned))
            .collect();
        if rooms.is_empty() {
            self.fed_events().clear();
        }
        self.rooms.send_if_modified(|current| {
            let changed = *current != rooms;
            *current = rooms;
            changed
        });
    }
}

#[derive(Deserialize)]
struct ToDeviceContent {
    transaction_id: Option<String>,
    from_device: Option<String>,
}

#[derive(Deserialize)]
struct ToDeviceEvent {
    sender: OwnedUserId,
    content: ToDeviceContent,
}

#[derive(Deserialize)]
struct RoomEventHead {
    #[serde(rename = "type")]
    event_type: String,
    event_id: Option<OwnedEventId>,
    origin_server_ts: Option<MilliSecondsSinceUnixEpoch>,
    #[serde(default)]
    content: RoomEventContentHead,
}

#[derive(Default, Deserialize)]
struct RoomEventContentHead {
    msgtype: Option<String>,
}

impl RoomEventHead {
    fn is_verification(&self) -> bool {
        self.event_type.starts_with(VERIFICATION_PREFIX)
            || (self.event_type == ROOM_MESSAGE
                && self.content.msgtype.as_deref() == Some(REQUEST_TO_DEVICE))
    }
}

/// A timeline as a connection delivered it.
pub struct RoomTimeline<'a, T> {
    pub room_id: &'a RoomId,
    pub events: &'a [Raw<T>],
    /// Where to page from if events are missing before `events`.
    pub gap_before: Option<&'a str>,
}

fn only_sas() -> Vec<VerificationMethod> {
    vec![VerificationMethod::SasV1]
}

fn store_failure(context: &str, error: &CryptoStoreError) -> HubError {
    HubError::new(ErrorCode::Unknown, format!("{context}: {error}"))
}

fn no_verification() -> HubError {
    HubError::not_found("The verification is no longer active")
}

fn no_sas() -> HubError {
    HubError::not_found("No active emoji verification")
}

impl Security {
    /// Moves on with the rooms of the verifications under way, which have to
    /// keep a subscription.
    pub fn verification_rooms(&self) -> watch::Receiver<BTreeSet<OwnedRoomId>> {
        self.verification.rooms.subscribe()
    }

    pub(super) fn flows(&self) -> Vec<VerificationFlowData> {
        self.verification.flows().iter().map(flow_data).collect()
    }

    /// The machine has taken the event in by now, or chose to ignore it.
    pub(super) async fn on_verification_to_device(
        self: &Arc<Self>,
        raw: &Raw<AnyToDeviceEvent>,
        head: &ToDeviceHead,
    ) {
        if !matches!(head.event_type.as_str(), REQUEST_TO_DEVICE | READY) {
            return;
        }
        let Ok(event) = raw.deserialize_as_unchecked::<ToDeviceEvent>() else {
            return;
        };
        let Some(flow_id) = event.content.transaction_id else {
            return;
        };
        if head.event_type == READY {
            self.start_own_request(&event.sender, &flow_id).await;
        } else {
            let device_id = event.content.from_device.unwrap_or_default();
            self.track_incoming_request(event.sender, device_id, &flow_id);
        }
    }

    /// Hands what a room's timeline holds for the machine to it, in order,
    /// and takes note of what can't be decrypted.
    pub async fn on_room_timeline(
        self: &Arc<Self>,
        timeline: RoomTimeline<'_, AnySyncTimelineEvent>,
    ) {
        let room_id = timeline.room_id;
        if let Some(from) = timeline.gap_before
            && self.has_flow_in(room_id)
            && let Err(error) = self.fill_gap(room_id, from).await
        {
            eprintln!("meteor: paging through a gap of a verification room failed: {error}");
            self.fail_flows_in(room_id).await;
        }
        for raw in timeline.events {
            let Ok(head) = raw.deserialize_as_unchecked::<RoomEventHead>() else {
                continue;
            };
            if head.event_type == ROOM_ENCRYPTED {
                self.on_encrypted_room_event(room_id, raw.cast_ref_unchecked(), &head)
                    .await;
            } else if head.is_verification()
                && let Ok(event) = raw.deserialize()
            {
                self.on_verification_event(event.into_full_event(room_id.to_owned()))
                    .await;
            }
        }
    }

    fn has_flow_in(&self, room_id: &RoomId) -> bool {
        self.verification.rooms.borrow().contains(room_id)
    }

    async fn on_encrypted_room_event(
        self: &Arc<Self>,
        room_id: &RoomId,
        raw: &Raw<EncryptedEvent>,
        head: &RoomEventHead,
    ) {
        let chances_before = self.decryption_chance();
        match self.decrypt_room_event(room_id, raw).await {
            Some(RoomEventDecryptionResult::Decrypted(decrypted)) => {
                self.on_decrypted_room_event(decrypted).await;
            }
            Some(RoomEventDecryptionResult::UnableToDecrypt(info)) => {
                if !info.reason.is_missing_room_key() {
                    return;
                }
                self.want_room_key(room_id, raw);
                self.hold_event(room_id, raw, head);
                if self.decryption_chance() != chances_before {
                    self.verification.held_event_late.notify_one();
                }
            }
            None => {}
        }
    }

    async fn decrypt_room_event(
        &self,
        room_id: &RoomId,
        raw: &Raw<EncryptedEvent>,
    ) -> Option<RoomEventDecryptionResult> {
        let settings = DecryptionSettings {
            sender_device_trust_requirement: TrustRequirement::Untrusted,
        };
        let machine = self.driver.machine();
        let decrypted = machine
            .try_decrypt_room_event(raw, room_id, &settings)
            .await;
        drop(machine);
        decrypted
            .inspect_err(|error| eprintln!("meteor: decrypting a room event failed: {error}"))
            .ok()
    }

    async fn on_decrypted_room_event(self: &Arc<Self>, decrypted: DecryptedRoomEvent) {
        let is_verification = decrypted
            .event
            .deserialize_as_unchecked::<RoomEventHead>()
            .is_ok_and(|head| head.is_verification());
        if is_verification && let Ok(event) = decrypted.event.deserialize() {
            self.on_verification_event(event).await;
        }
    }

    fn hold_event(&self, room_id: &RoomId, raw: &Raw<EncryptedEvent>, head: &RoomEventHead) {
        let Some(sent) = head
            .origin_server_ts
            .filter(|sent| HeldEvent::can_still_matter(*sent))
        else {
            return;
        };
        let mut held = self.verification.held_events();
        held.retain(|event| HeldEvent::can_still_matter(event.sent));
        held.push(HeldEvent {
            room_id: room_id.to_owned(),
            sent,
            raw: raw.clone(),
        });
    }

    /// The only place that takes events out of the hold, so that a key coming
    /// during a look at them brings another look.
    pub(super) async fn keep_opening_held_events(self: &Arc<Self>) {
        let mut chances = self.decryption_chances();
        loop {
            tokio::select! {
                changed = chances.changed() => {
                    if changed.is_err() {
                        return;
                    }
                }
                () = self.verification.held_event_late.notified() => {}
            }
            let held = std::mem::take(&mut *self.verification.held_events());
            for event in held {
                match self.decrypt_room_event(&event.room_id, &event.raw).await {
                    Some(RoomEventDecryptionResult::Decrypted(decrypted)) => {
                        self.on_decrypted_room_event(decrypted).await;
                    }
                    Some(RoomEventDecryptionResult::UnableToDecrypt(info))
                        if info.reason.is_missing_room_key() =>
                    {
                        self.verification.held_events().push(event);
                    }
                    _ => {}
                }
            }
        }
    }

    async fn on_verification_event(self: &Arc<Self>, event: AnyTimelineEvent) {
        let AnyTimelineEvent::MessageLike(event) = event else {
            return;
        };
        if self.has_flow_in(event.room_id())
            && !self
                .verification
                .fed_events()
                .insert(event.event_id().to_owned())
        {
            return;
        }
        self.learn_device_of_request(&event).await;
        let taken_in = match self.driver.guard().await {
            Ok(guard) => {
                let mut early_dones = self.driver.inner.flow_steps.lock().await;
                if early_dones.holds_room(&guard, &event) {
                    return;
                }
                let mut taken_in = guard.receive_verification_event(&event).await;
                if taken_in.is_ok() {
                    for done in early_dones.took_in_room(&guard, &event) {
                        taken_in = guard.receive_verification_event(&done).await;
                        if taken_in.is_err() {
                            break;
                        }
                    }
                }
                taken_in.map_err(|e| e.to_string())
            }
            Err(error) => Err(error.to_string()),
        };
        if let Err(error) = taken_in {
            eprintln!("meteor: taking in a verification event failed: {error}");
            return;
        }
        self.driver.wake_outgoing();
        self.after_room_verification_event(&event).await;
    }

    /// The machine ignores a request from a device it doesn't know, and a
    /// request in a room that was just joined can well get here before the
    /// keys of its members.
    async fn learn_device_of_request(&self, event: &AnyMessageLikeEvent) {
        let AnyMessageLikeEvent::RoomMessage(message) = event else {
            return;
        };
        let Some(message) = message.as_original() else {
            return;
        };
        let MessageType::VerificationRequest(request) = &message.content.msgtype else {
            return;
        };
        let machine = self.driver.machine();
        let known = machine
            .get_device(&message.sender, &request.from_device, None)
            .await;
        drop(machine);
        if matches!(known, Ok(None))
            && let Err(error) = self.query_user(&message.sender).await
        {
            eprintln!("meteor: asking for the keys of a verification's sender failed: {error}");
        }
    }

    async fn after_room_verification_event(self: &Arc<Self>, event: &AnyMessageLikeEvent) {
        let own_user = self.driver.machine().user_id().to_owned();
        let sender = event.sender().to_owned();
        match event {
            AnyMessageLikeEvent::RoomMessage(message) => {
                let Some(message) = message.as_original() else {
                    return;
                };
                let MessageType::VerificationRequest(content) = &message.content.msgtype else {
                    return;
                };
                if content.to == own_user && sender != own_user {
                    self.track_incoming_request(
                        sender,
                        content.from_device.to_string(),
                        message.event_id.as_str(),
                    );
                }
            }
            AnyMessageLikeEvent::KeyVerificationReady(ready) => {
                if let Some(ready) = ready.as_original() {
                    let flow_id = ready.content.relates_to.event_id.clone();
                    self.start_own_request(&sender, flow_id.as_str()).await;
                }
            }
            _ => {}
        }
    }

    /// Pages back from the gap to the start of the flows in the room, or as
    /// far as the room goes, and hands over what's new in the order it
    /// happened.
    async fn fill_gap(self: &Arc<Self>, room_id: &RoomId, from: &str) -> Result<(), NetError> {
        let mut unseen_starts: HashSet<String> = self
            .verification
            .flows()
            .iter()
            .filter(|flow| flow.request.room_id() == Some(room_id))
            .map(|flow| flow.flow_id.clone())
            .collect();
        let mut events = Vec::new();
        let mut from = Some(from.to_owned());
        while !unseen_starts.is_empty()
            && let Some(page_start) = from.take()
        {
            let mut page =
                get_message_events::v3::Request::new(room_id.to_owned(), Direction::Backward);
            page.from = Some(page_start);
            page.limit = GAP_PAGE.into();
            let response = self.net.send(page).await?;
            for event in response.chunk {
                let event_id = event
                    .deserialize_as_unchecked::<RoomEventHead>()
                    .ok()
                    .and_then(|head| head.event_id);
                if let Some(event_id) = event_id {
                    unseen_starts.remove(event_id.as_str());
                }
                events.push(event);
            }
            from = response.end;
        }
        events.reverse();
        let events: Vec<Raw<AnySyncTimelineEvent>> = events
            .iter()
            .map(|event| event.clone().cast_unchecked())
            .collect();
        Box::pin(self.on_room_timeline(RoomTimeline {
            room_id,
            events: &events,
            gap_before: None,
        }))
        .await;
        Ok(())
    }

    async fn fail_flows_in(self: &Arc<Self>, room_id: &RoomId) {
        let flows: Vec<_> = self
            .verification
            .flows()
            .iter()
            .filter(|flow| flow.outcome.is_none() && flow.request.room_id() == Some(room_id))
            .cloned()
            .collect();
        for flow in flows {
            self.fail_flow(&flow.request, failure(MISSED_STEPS));
        }
    }

    /// Everything of a live flow is in the memory of the machine that went.
    /// What's left is to say so, on both sides.
    pub(super) async fn cancel_flows_of_replaced_machine(self: &Arc<Self>) {
        let flows: Vec<_> = self
            .verification
            .flows()
            .iter()
            .filter(|flow| flow.outcome.is_none())
            .cloned()
            .collect();
        for flow in flows {
            self.fail_flow(&flow.request, failure(MACHINE_REPLACED));
        }
    }

    /// Must not leave for a task of its own: an other side's start that came
    /// in the same response has already made the request transition, and one
    /// in a later response waits until our start exists.
    async fn start_own_request(self: &Arc<Self>, user_id: &UserId, flow_id: &str) {
        let request = self
            .driver
            .machine()
            .get_verification_request(user_id, flow_id);
        let Some(request) = request else {
            return;
        };
        if !request.we_started() {
            return;
        }
        match self.start_sas_if_ready(&request).await {
            Ok(Some(outgoing)) => {
                let this = self.clone();
                self.tasks.spawn(async move {
                    if let Err(error) = this.send_verification(outgoing).await {
                        this.fail_flow(&request, error);
                    }
                });
            }
            Ok(None) => {}
            Err(error) => self.fail_flow(&request, error),
        }
    }

    /// The machine has the request by now, or chose to ignore it: too old,
    /// sent by this device, or from a device it does not know.
    fn track_incoming_request(
        self: &Arc<Self>,
        user_id: OwnedUserId,
        device: String,
        flow_id: &str,
    ) {
        let request = self
            .driver
            .machine()
            .get_verification_request(&user_id, flow_id);
        if let Some(request) = request {
            self.track_request(user_id, device, request);
        }
    }

    /// A request the machine already cancelled is still tracked: a second
    /// request from the same user makes it cancel both on arrival, and the
    /// user should see why rather than the request never showing up.
    fn track_request(
        self: &Arc<Self>,
        user_id: OwnedUserId,
        device_hint: String,
        request: VerificationRequest,
    ) {
        if request.is_done() {
            return;
        }
        let flow_id = request.flow_id().as_str().to_owned();
        {
            let mut flows = self.verification.flows();
            if flows.iter().any(|flow| flow.is(user_id.as_str(), &flow_id)) {
                return;
            }
            flows.push(Flow {
                user_id,
                flow_id,
                device_hint,
                request: request.clone(),
                sas: None,
                reported_mismatch: false,
                outcome: None,
            });
        }
        self.verification.publish_rooms();
        self.tasks.spawn(self.clone().drive_flow(request));
        self.status_changed();
    }

    /// Follows one flow until it ends, its slot is cleared or the account ends.
    async fn drive_flow(self: Arc<Self>, request: VerificationRequest) {
        #[cfg(test)]
        let _running = RunningFlow::enter(&self.verification.running_flows);
        let mut request_changes = Box::pin(request.changes());
        let flow_over = CancellationToken::new();
        let _flow_over = flow_over.clone().drop_guard();
        loop {
            // The streamed states can lag behind, so what counts is the
            // current one. Each transition may hand over another SAS, so it is
            // looked up afresh and subscribed to before its state is read.
            super::pause::at("crypto.verification.flow_looks").await;
            let request_state = request.state();
            let sas = self.sas_of(&request);
            let mut sas_changes = sas.as_ref().map(|sas| Box::pin(sas.changes()));
            let transitioned = matches!(
                request_state,
                VerificationRequestState::Transitioned { .. } | VerificationRequestState::Done
            );
            match (&request_state, &sas) {
                (_, Some(sas)) if transitioned => {
                    let current = sas.clone();
                    self.verification.update(
                        request.other_user(),
                        request.flow_id().as_str(),
                        |flow| flow.sas = Some(current),
                    );
                    self.accept_sas_if_started(&request, sas, &flow_over);
                }
                (VerificationRequestState::Transitioned { .. }, None) => {
                    let error = HubError::new(
                        ErrorCode::Unsupported,
                        "The other device chose an unsupported verification method",
                    );
                    self.fail_flow(&request, error);
                }
                (VerificationRequestState::Done, None) => {
                    let error = failure("The verification ended without a verification method");
                    self.fail_flow(&request, error);
                }
                (VerificationRequestState::Cancelled(info), _) => {
                    let cancelled = self.cancellation(&request, info);
                    self.finish_flow(&request, FlowOutcome::Cancelled(cancelled));
                }
                _ => {}
            }
            if let Some(sas) = &sas
                && let Err(error) = self.end_with_sas(&request, sas).await
            {
                self.fail_flow(&request, error);
            }

            let flow = self
                .verification
                .find(request.other_user().as_str(), request.flow_id().as_str());
            let Some(flow) = flow else {
                return;
            };
            self.status_changed();
            if flow.outcome.is_some() {
                self.go_over_verifications().await;
                return;
            }

            tokio::select! {
                change = request_changes.next() => {
                    if change.is_none() {
                        return;
                    }
                }
                Some(_) = next_sas_change(&mut sas_changes) => {}
                () = verification_timeout::of_flow(&request, sas.as_ref()) => {
                    self.go_over_verifications().await;
                }
            }
        }
    }

    async fn go_over_verifications(&self) {
        if let Err(error) = self.driver.go_over_verifications().await {
            eprintln!("meteor: going over verifications failed: {error}");
        }
    }

    /// The SAS the request transitioned into. The other side's done event
    /// moves the request on whatever state its SAS is in, after which the
    /// request no longer hands it out, and the machine forgets it once it
    /// ended, so the flow keeps it.
    fn sas_of(&self, request: &VerificationRequest) -> Option<Sas> {
        let user_id = request.other_user();
        let flow_id = request.flow_id().as_str();
        let verification = match request.state() {
            VerificationRequestState::Transitioned { verification, .. } => verification,
            VerificationRequestState::Done => {
                let kept = self
                    .verification
                    .find(user_id.as_str(), flow_id)
                    .and_then(|flow| flow.sas);
                if kept.is_some() {
                    return kept;
                }
                self.driver.machine().get_verification(user_id, flow_id)?
            }
            _ => return None,
        };
        verification.sas_v1().map(|sas| *sas)
    }

    /// Ends the flow once its SAS ended. A done SAS only counts once the
    /// machine wrote the trust it brings (see the module docs). A done event
    /// the SAS ignored as too early is cancelled.
    async fn end_with_sas(&self, request: &VerificationRequest, sas: &Sas) -> Result<(), HubError> {
        if sas.is_done() {
            super::pause::at("crypto.verification.done_looks_again").await;
            self.under_flow_steps(|| ()).await?;
            let outcome = match self.trusts_what_was_compared(sas).await? {
                true => FlowOutcome::Done,
                false => FlowOutcome::Cancelled(VerificationCancellationData {
                    user_id: request.other_user().to_string(),
                    flow_id: request.flow_id().as_str().to_owned(),
                    is_self_verification: request.is_self_verification(),
                    cancelled_by_us: true,
                    code: VerificationCancelCodeData::KeyMismatch,
                    reason: TRUST_NOT_WRITTEN.to_owned(),
                }),
            };
            self.finish_flow(request, outcome);
            return Ok(());
        }
        if let Some(info) = sas.cancel_info() {
            let cancelled = self.cancellation(request, &info);
            self.finish_flow(request, FlowOutcome::Cancelled(cancelled));
            return Ok(());
        }
        let ended_early = || request.is_done() && !takes_done(sas);
        if !ended_early() {
            return Ok(());
        }
        let cancel = self
            .under_flow_steps(|| match ended_early() {
                true => sas.cancel_with_code(CancelCode::UnexpectedMessage),
                false => None,
            })
            .await?;
        self.send_cancel(request.other_user(), cancel);
        Ok(())
    }

    /// Whether the machine trusts anything the SAS verified, as stored. When
    /// what was compared changed while the flow went on, or the trust could
    /// not be written, the SAS and the request stay done all the same. The
    /// machine goes by the identity only for a device that is gone or
    /// changed, so a device still there without trust means the write
    /// failed, whatever trust in the identity was there before.
    async fn trusts_what_was_compared(&self, sas: &Sas) -> Result<bool, HubError> {
        let SasState::Done {
            verified_devices,
            verified_identities,
        } = sas.state()
        else {
            return Ok(false);
        };
        let machine = self.driver.machine();
        let mut device_left_untrusted = false;
        for verified in &verified_devices {
            let device = machine
                .get_device(verified.user_id(), verified.device_id(), None)
                .await
                .map_err(|error| store_failure("Failed to load device", &error))?;
            match device {
                Some(device) if device.is_locally_trusted() => return Ok(true),
                Some(device) if device.keys() == verified.keys() => device_left_untrusted = true,
                _ => {}
            }
        }
        drop(machine);
        if device_left_untrusted {
            return Ok(false);
        }
        for verified in &verified_identities {
            if self.trusts_identity(verified).await? {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// The own identity is trusted once marked verified. Another user's is
    /// once the own identity signed it, which the machine only stores when
    /// the server hands the signature back: so the signature the SAS left
    /// to upload goes out, and their keys are fetched again, before the
    /// second look.
    async fn trusts_identity(&self, verified: &UserIdentityData) -> Result<bool, HubError> {
        if self.stored_trust_in(verified).await? {
            return Ok(true);
        }
        if matches!(verified, UserIdentityData::Own(_)) {
            return Ok(false);
        }
        let not_fetched = |error: CryptoError| {
            SecurityError::from(error).to_hub("Failed to fetch the verified identity")
        };
        self.send_signatures().await.map_err(not_fetched)?;
        self.outgoing
            .query_users(std::iter::once(verified.user_id()))
            .await
            .map_err(not_fetched)?;
        self.stored_trust_in(verified).await
    }

    async fn send_signatures(&self) -> Result<(), CryptoError> {
        let outgoing = self.driver.guard().await?.outgoing_requests().await?;
        for request in outgoing {
            if matches!(request.request(), AnyOutgoingRequest::SignatureUpload(_)) {
                self.outgoing.send(request).await?;
            }
        }
        Ok(())
    }

    async fn stored_trust_in(&self, verified: &UserIdentityData) -> Result<bool, HubError> {
        let identity = self
            .driver
            .machine()
            .get_identity(verified.user_id(), None)
            .await
            .map_err(|error| store_failure("Failed to load user identity", &error))?;
        Ok(match identity {
            Some(UserIdentity::Own(own)) => {
                own.master_key() == verified.master_key() && own.is_verified()
            }
            Some(UserIdentity::Other(other)) => {
                other.master_key() == verified.master_key() && other.is_verified()
            }
            None => false,
        })
    }

    /// Runs `step` the way the machine takes in the other side's steps: under
    /// the guard and the flow steps, so it sees what they left and not what
    /// they are in the middle of. Whatever `step` leaves to send goes out
    /// after both are let go.
    async fn under_flow_steps<T>(&self, step: impl FnOnce() -> T) -> Result<T, HubError> {
        let guard = self
            .driver
            .guard()
            .await
            .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
        let flow_steps = self.driver.inner.flow_steps.lock().await;
        let stepped = step();
        drop(flow_steps);
        drop(guard);
        Ok(stepped)
    }

    fn finish_flow(&self, request: &VerificationRequest, outcome: FlowOutcome) {
        let mut finished = false;
        self.verification
            .update(request.other_user(), request.flow_id().as_str(), |flow| {
                if flow.outcome.is_none() {
                    flow.outcome = Some(outcome.clone());
                    finished = true;
                }
            });
        if !finished {
            return;
        }
        self.verification.publish_rooms();
        self.status_changed();
        if matches!(outcome, FlowOutcome::Done) {
            self.more_events_may_decrypt();
            self.key_downloads.ask_again_for_missing();
            self.driver.wake_outgoing();
        }
    }

    /// What a flow reaching its end does, without two devices going through
    /// all of its steps.
    #[cfg(test)]
    pub(crate) fn finish_flow_for_test(&self, user_id: &str, flow_id: &str) {
        if let Some(flow) = self.verification.find(user_id, flow_id) {
            self.finish_flow(&flow.request, FlowOutcome::Done);
        }
    }

    /// Ends a flow that can't continue because of a local error and cancels
    /// the request, so neither side keeps waiting.
    fn fail_flow(&self, request: &VerificationRequest, error: HubError) {
        let cancelled = VerificationCancellationData {
            user_id: request.other_user().to_string(),
            flow_id: request.flow_id().as_str().to_owned(),
            is_self_verification: request.is_self_verification(),
            cancelled_by_us: true,
            code: VerificationCancelCodeData::Failed,
            reason: error.message,
        };
        self.finish_flow(request, FlowOutcome::Cancelled(cancelled));
        self.send_cancel(request.other_user(), request.cancel());
    }

    /// The other side is owed a cancel however long the network stays away,
    /// and long after the flow is over here, so it goes out with what the
    /// machine has to send, which is offered again with every sync round.
    fn send_cancel(&self, other_user: &UserId, cancel: Option<OutgoingVerificationRequest>) {
        match cancel {
            Some(cancel) => self.outgoing.owe(cancel.into(), other_user.to_owned()),
            None => self.driver.wake_outgoing(),
        }
    }

    fn cancellation(
        &self,
        request: &VerificationRequest,
        info: &matrix_sdk_crypto::CancelInfo,
    ) -> VerificationCancellationData {
        let reported_mismatch = self
            .verification
            .find(request.other_user().as_str(), request.flow_id().as_str())
            .is_some_and(|flow| flow.reported_mismatch);
        VerificationCancellationData {
            user_id: request.other_user().to_string(),
            flow_id: request.flow_id().as_str().to_owned(),
            is_self_verification: request.is_self_verification(),
            cancelled_by_us: info.cancelled_by_us(),
            code: our_cancel_code_data(
                info.cancel_code(),
                info.cancelled_by_us(),
                reported_mismatch,
            ),
            reason: info.reason().to_owned(),
        }
    }

    /// Only a request that is still ready is started (see the module docs).
    /// Leaves the sending to the caller, which may not wait for the network.
    async fn start_sas_if_ready(
        &self,
        request: &VerificationRequest,
    ) -> Result<Option<OutgoingVerificationRequest>, HubError> {
        let guard = self
            .driver
            .guard()
            .await
            .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
        let flow_steps = self.driver.inner.flow_steps.lock().await;
        let VerificationRequestState::Ready { their_methods, .. } = request.state() else {
            return Ok(None);
        };
        if !their_methods.contains(&VerificationMethod::SasV1) {
            return Err(HubError::new(
                ErrorCode::Unsupported,
                "The other device does not support emoji verification",
            ));
        }
        let started = request
            .start_sas()
            .await
            .map_err(|error| store_failure("Failed to start emoji verification", &error))?;
        drop(flow_steps);
        drop(guard);
        Ok(started.map(|(_, outgoing)| outgoing))
    }

    /// Accepts the other side's start; our own SAS waits for them instead.
    /// The accept goes out beside the flow, which has to go on following its
    /// state and its time while the network is away, and is pointless once
    /// the flow is over.
    fn accept_sas_if_started(
        self: &Arc<Self>,
        request: &VerificationRequest,
        sas: &Sas,
        flow_over: &CancellationToken,
    ) {
        if !matches!(sas.state(), SasState::Started { .. }) {
            return;
        }
        self.driver.wake_outgoing();
        let Some(accept) = sas.accept() else {
            return;
        };
        let this = self.clone();
        let request = request.clone();
        let flow_over = flow_over.clone();
        self.tasks.spawn(async move {
            let sent = flow_over.run_until_cancelled(this.send_verification(accept));
            if let Some(Err(error)) = sent.await {
                this.fail_flow(&request, error);
            }
        });
    }

    async fn send_verification(
        &self,
        outgoing: OutgoingVerificationRequest,
    ) -> Result<(), HubError> {
        self.outgoing
            .send(outgoing.into())
            .await
            .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))
    }

    /// Whichever step this is may also have left messages to other devices
    /// with the machine.
    async fn send_verification_if_any(
        &self,
        outgoing: Option<OutgoingVerificationRequest>,
    ) -> Result<(), HubError> {
        self.driver.wake_outgoing();
        match outgoing {
            Some(outgoing) => self.send_verification(outgoing).await,
            None => Ok(()),
        }
    }

    pub async fn start_sas_verification(
        self: &Arc<Self>,
        device_id: &str,
    ) -> Result<String, HubError> {
        let machine = self.driver.machine();
        let user_id = machine.user_id().to_owned();
        let device = machine
            .get_device(&user_id, device_id.into(), None)
            .await
            .map_err(|error| store_failure("Failed to load device", &error))?
            .ok_or_else(|| HubError::not_found("Device not found"))?;
        let (request, outgoing) = device.request_verification_with_methods(only_sas());
        drop(machine);
        let flow_id = request.flow_id().as_str().to_owned();
        self.track_request(user_id, device_id.to_owned(), request);
        self.send_verification(outgoing).await?;
        // A second request of ours left the cancels of both with the machine.
        // They have to follow the request here, its device would not know
        // what the cancel is about otherwise.
        self.driver.wake_outgoing();
        Ok(flow_id)
    }

    /// `direct_chat` tells the room to verify in, for a user other than this
    /// one. It only runs once the user turned out to have an identity.
    pub async fn start_user_verification(
        self: &Arc<Self>,
        user_id: &str,
        direct_chat: impl Future<Output = Result<String, HubError>>,
    ) -> Result<String, HubError> {
        let user_id = parse_user_id(user_id)?;
        let user_id = &*user_id;
        self.query_user(user_id)
            .await
            .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
        let machine = self.driver.machine();
        let identity = machine
            .get_identity(user_id, None)
            .await
            .map_err(|error| store_failure("Failed to load user identity", &error))?
            .ok_or_else(|| HubError::not_found("This user does not have an encryption identity"))?;
        drop(machine);
        let request = match identity {
            matrix_sdk_crypto::UserIdentity::Own(own) => {
                let (request, outgoing) =
                    own.request_verification_with_methods(only_sas())
                        .await
                        .map_err(|error| store_failure("Failed to request verification", &error))?;
                self.send_verification(outgoing).await?;
                request
            }
            matrix_sdk_crypto::UserIdentity::Other(other) => {
                let room_id = direct_chat.await?;
                let room_id = RoomId::parse(room_id)
                    .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
                let content = other.verification_request_content(Some(only_sas()));
                let event_id = self
                    .room_events
                    .send_verification_request(&self.outgoing, &room_id, content)
                    .await
                    .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
                other.request_verification(&room_id, &event_id, Some(only_sas()))
            }
        };
        let flow_id = request.flow_id().as_str().to_owned();
        self.track_request(user_id.to_owned(), String::new(), request);
        self.driver.wake_outgoing();
        Ok(flow_id)
    }

    fn flow(&self, user_id: &str, flow_id: &str) -> Result<Flow, HubError> {
        self.verification
            .find(user_id, flow_id)
            .ok_or_else(no_verification)
    }

    /// Accepts an incoming request and waits for the other side to start SAS
    /// (see the module docs).
    pub async fn accept_verification(&self, user_id: &str, flow_id: &str) -> Result<(), HubError> {
        let flow = self.flow(user_id, flow_id)?;
        self.send_verification_if_any(flow.request.accept_with_methods(only_sas()))
            .await?;
        self.status_changed();
        Ok(())
    }

    /// Starts SAS on an accepted request the other side has not started, at
    /// the user's request (see the module docs). A start of the other side
    /// that was already on its way either replaces ours, which the flow
    /// follows, or makes the machine cancel both.
    pub async fn start_sas_comparison(&self, user_id: &str, flow_id: &str) -> Result<(), HubError> {
        let flow = self.flow(user_id, flow_id)?;
        let started = self.start_sas_if_ready(&flow.request).await;
        let sent = match started {
            Ok(outgoing) => self.send_verification_if_any(outgoing).await,
            Err(error) => Err(error),
        };
        if let Err(error) = sent {
            self.fail_flow(&flow.request, error.clone());
            return Err(error);
        }
        Ok(())
    }

    /// Declines, withdraws or aborts the flow at whatever stage it is; the
    /// other side is told either way.
    pub async fn cancel_verification(&self, user_id: &str, flow_id: &str) -> Result<(), HubError> {
        let cancel = self
            .under_flow_steps(|| {
                let flow = self
                    .verification
                    .find(user_id, flow_id)
                    .filter(|flow| flow.outcome.is_none() && !flow.request.is_cancelled())?;
                Some((flow.request.other_user().to_owned(), flow.request.cancel()))
            })
            .await?;
        if let Some((other_user, cancel)) = cancel {
            self.send_cancel(&other_user, cancel);
        }
        Ok(())
    }

    pub async fn confirm_sas(&self, user_id: &str, flow_id: &str) -> Result<(), HubError> {
        let sas = self.flow(user_id, flow_id)?.sas.ok_or_else(no_sas)?;
        let failed = |message: String| HubError::new(ErrorCode::Unknown, message);
        let guard = self
            .driver
            .guard()
            .await
            .map_err(|error| failed(error.to_string()))?;
        let (requests, signatures) = sas
            .confirm()
            .await
            .map_err(|error| store_failure("Failed to confirm verification", &error))?;
        drop(guard);
        for request in requests {
            self.send_verification(request).await?;
        }
        if let Some(signatures) = signatures {
            self.net
                .send(signatures)
                .await
                .map_err(|error| error.to_hub("Failed to upload signatures"))?;
        }
        self.driver.wake_outgoing();
        Ok(())
    }

    pub async fn report_sas_mismatch(&self, user_id: &str, flow_id: &str) -> Result<(), HubError> {
        let sas = self.flow(user_id, flow_id)?.sas.ok_or_else(no_sas)?;
        let cancel = self
            .under_flow_steps(|| {
                // Marked before cancelling: the flow's task may see the
                // cancel first.
                self.verification
                    .update(sas.other_user_id(), flow_id, |flow| {
                        flow.reported_mismatch = true;
                    });
                sas.cancel_with_code(CancelCode::MismatchedSas)
            })
            .await?;
        self.send_cancel(sas.other_user_id(), cancel);
        Ok(())
    }

    /// Forgets a finished flow once the UI has shown its outcome.
    pub fn dismiss_verification(&self, user_id: &str, flow_id: &str) {
        let dismissed = {
            let mut flows = self.verification.flows();
            let before = flows.len();
            flows.retain(|flow| flow.outcome.is_none() || !flow.is(user_id, flow_id));
            flows.len() != before
        };
        if dismissed {
            self.status_changed();
        }
    }
}

pub(super) fn parse_user_id(user_id: &str) -> Result<OwnedUserId, HubError> {
    UserId::parse(user_id).map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))
}

fn failure(message: &str) -> HubError {
    HubError::new(ErrorCode::Unknown, message.to_owned())
}

/// Whether a done event of the other side fits where this side is: it comes
/// once this side confirmed, and changes nothing after the end.
fn takes_done(sas: &Sas) -> bool {
    sas.is_done() || sas.is_cancelled() || matches!(sas.state(), SasState::Confirmed)
}

async fn next_sas_change(
    changes: &mut Option<Pin<Box<impl Stream<Item = SasState>>>>,
) -> Option<SasState> {
    match changes {
        Some(changes) => changes.next().await,
        None => std::future::pending().await,
    }
}

fn flow_data(flow: &Flow) -> VerificationFlowData {
    let request_state = flow.request.state();
    let device_id = match (&flow.sas, &request_state) {
        (Some(sas), _) => sas.other_device().device_id().to_string(),
        (
            None,
            VerificationRequestState::Requested {
                other_device_data, ..
            }
            | VerificationRequestState::Ready {
                other_device_data, ..
            },
        ) => other_device_data.device_id().to_string(),
        _ => flow.device_hint.clone(),
    };
    let (state, cancellation) = match &flow.outcome {
        Some(FlowOutcome::Done) => (VerificationFlowStateData::Done, None),
        Some(FlowOutcome::Cancelled(cancellation)) => (
            VerificationFlowStateData::Cancelled,
            Some(cancellation.clone()),
        ),
        None => (live_state(flow.sas.as_ref(), &request_state), None),
    };
    let emojis = match (&state, &flow.sas) {
        (
            VerificationFlowStateData::ReadyToCompare | VerificationFlowStateData::Confirmed,
            Some(sas),
        ) => sas
            .emoji()
            .map(|emojis| {
                emojis
                    .iter()
                    .map(|emoji| VerificationEmojiData {
                        symbol: emoji.symbol.to_owned(),
                        description: emoji.description.to_owned(),
                    })
                    .collect()
            })
            .unwrap_or_default(),
        _ => Vec::new(),
    };

    let we_started = flow.request.we_started();
    let can_start = flow.outcome.is_none()
        && !we_started
        && matches!(request_state, VerificationRequestState::Ready { .. });

    VerificationFlowData {
        user_id: flow.user_id.to_string(),
        device_id,
        flow_id: flow.flow_id.clone(),
        we_started,
        can_start,
        is_self_verification: flow.request.is_self_verification(),
        state,
        emojis,
        cancellation,
    }
}

/// Done comes from the outcome alone, as a done SAS only counts once the
/// machine wrote its trust. A cancel only shows up here in the instant before
/// the task records it.
fn live_state(
    sas: Option<&Sas>,
    request_state: &VerificationRequestState,
) -> VerificationFlowStateData {
    if let Some(sas) = sas {
        return match sas.state() {
            SasState::Created { .. } | SasState::Started { .. } | SasState::Accepted { .. } => {
                VerificationFlowStateData::Ready
            }
            SasState::KeysExchanged { .. } => VerificationFlowStateData::ReadyToCompare,
            SasState::Confirmed | SasState::Done { .. } => VerificationFlowStateData::Confirmed,
            SasState::Cancelled(_) => VerificationFlowStateData::Cancelled,
        };
    }
    match request_state {
        VerificationRequestState::Created { .. } | VerificationRequestState::Requested { .. } => {
            VerificationFlowStateData::Requested
        }
        // The other side saying it is done is no success of this side: only
        // the flow's SAS and its outcome tell that.
        VerificationRequestState::Ready { .. }
        | VerificationRequestState::Transitioned { .. }
        | VerificationRequestState::Done => VerificationFlowStateData::Ready,
        VerificationRequestState::Cancelled(_) => VerificationFlowStateData::Cancelled,
    }
}

/// A mismatched-SAS cancel we sent without the user's report comes from the
/// machine's MAC check, so it is shown as the keys disagreeing.
pub(super) fn our_cancel_code_data(
    code: &CancelCode,
    cancelled_by_us: bool,
    reported_mismatch: bool,
) -> VerificationCancelCodeData {
    match code {
        CancelCode::MismatchedSas if cancelled_by_us && !reported_mismatch => {
            VerificationCancelCodeData::KeyMismatch
        }
        _ => cancel_code_data(code),
    }
}

pub(super) fn cancel_code_data(code: &CancelCode) -> VerificationCancelCodeData {
    match code {
        CancelCode::User => VerificationCancelCodeData::User,
        CancelCode::Timeout => VerificationCancelCodeData::Timeout,
        CancelCode::UnknownTransaction => VerificationCancelCodeData::UnknownTransaction,
        CancelCode::UnknownMethod => VerificationCancelCodeData::UnknownMethod,
        CancelCode::UnexpectedMessage => VerificationCancelCodeData::UnexpectedMessage,
        CancelCode::KeyMismatch => VerificationCancelCodeData::KeyMismatch,
        CancelCode::UserMismatch => VerificationCancelCodeData::UserMismatch,
        CancelCode::InvalidMessage => VerificationCancelCodeData::InvalidMessage,
        CancelCode::Accepted => VerificationCancelCodeData::Accepted,
        CancelCode::MismatchedCommitment => VerificationCancelCodeData::MismatchedCommitment,
        CancelCode::MismatchedSas => VerificationCancelCodeData::MismatchedSas,
        _ => VerificationCancelCodeData::Other,
    }
}
