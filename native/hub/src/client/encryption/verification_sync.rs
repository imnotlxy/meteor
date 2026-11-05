//! Keeps in-room verification moving over sliding sync.
//!
//! In-room verification events (`m.key.verification.*` in a room) arrive
//! through the room list sync, whose sliding sync has no e2ee extension and
//! therefore never sends the crypto machine's outgoing requests. The SDK's
//! automatic replies to them (our `key`, `done`, cancellations) wait until
//! the encryption sync starts its next request, which only happens when its
//! long-poll returns: up to a full poll timeout per step.
//!
//! The SDK offers no public way to send those queued requests or to cut the
//! encryption long-poll short, but the server ends it as soon as a to-device
//! message for this device arrives. So a wake-up message to ourselves makes
//! the encryption sync start its next request, which sends the queued reply.
//! Room updates are broadcast after the SDK has processed the verification
//! event, so the reply is already queued when the wake-up is sent.
//!
//! Once replies go out right away, the other side's next steps can reach us
//! in a single response, and the room list only carries a room's latest
//! event: the SDK would never see the earlier step and the flow would stall.
//! So the room of every flow this device takes part in (as the SDK's
//! `VerificationRequest` tells, not merely any verification event) keeps a
//! room subscription until the flow ends.
//!
//! The subscription's timeline limit (the SDK's default, 20) is only a
//! performance parameter that lets a burst of steps arrive in one response.
//! It guarantees nothing: other messages count against it, and a reconnect
//! can bring any number of events at once. What does is gap detection: a
//! limited timeline in such a room is paged back to the last event seen
//! there. The SDK hands room events to its verification machine only while
//! processing sync responses (not for `/messages`, nor for the event cache's
//! back-pagination, and it has no public entry point to feed one), so a step
//! found in a gap cannot be recovered. The flow is cancelled and reported as
//! failed instead, so the user can start over rather than wait forever.

use crate::client::session::tasks::SessionTasks;
use crate::client::{
    encryption::verification::report_verification_failure,
    session::lifecycle::check_session,
    session::sync::{RoomSubscriptions, current_verification_sync},
};
use futures_util::StreamExt;
use matrix_sdk::{
    Client,
    deserialized_responses::TimelineEvent,
    encryption::verification::{SasVerification, VerificationRequest, VerificationRequestState},
    room::MessagesOptions,
    ruma::{
        OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, TransactionId, UserId,
        api::client::to_device::send_event_to_device,
        events::{AnyToDeviceEventContent, ToDeviceEventType},
        serde::Raw,
        to_device::DeviceIdOrAllDevices,
    },
    sync::{RoomUpdates, Timeline},
};
use serde::Deserialize;
use serde_json::value::to_raw_value;
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque},
    sync::{Arc, Mutex, MutexGuard},
};
use tokio::sync::Notify;

const WAKE_EVENT_TYPE: &str = "cc.lxy.meteor.encryption_sync_wake";
const VERIFICATION_EVENT_PREFIX: &str = "m.key.verification.";
const VERIFICATION_REQUEST_MSGTYPE: &str = "m.key.verification.request";
const ENDED_FLOWS_KEPT: usize = 16;
const MISSED_STEPS: &str =
    "Some verification messages never arrived. Start the verification again.";

/// The verification bookkeeping of one sync session. Everything it spawns
/// is one of the session's tasks, and it changes nothing once
/// its session has been replaced.
pub(in crate::client) struct VerificationSync {
    client: Client,
    subscriptions: Arc<RoomSubscriptions>,
    session: u64,
    tasks: SessionTasks,
    flows: Mutex<Flows>,
    /// Holds at most one permit, which merges wake-ups requested while one is
    /// pending.
    wake_up: Notify,
}

impl VerificationSync {
    pub(in crate::client) fn start(
        client: Client,
        subscriptions: Arc<RoomSubscriptions>,
        session: u64,
        tasks: &SessionTasks,
    ) -> Arc<Self> {
        let sync = Arc::new(Self {
            client,
            subscriptions,
            session,
            tasks: tasks.clone(),
            flows: Mutex::new(Flows::default()),
            wake_up: Notify::new(),
        });
        tasks.spawn(sync.clone().send_wake_ups());
        sync
    }

    fn is_current(&self) -> bool {
        !self.tasks.is_ended() && check_session(Some(self.session)).is_ok()
    }

    fn flows(&self) -> MutexGuard<'_, Flows> {
        self.flows
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub(in crate::client) async fn on_room_updates(self: &Arc<Self>, updates: &RoomUpdates) {
        let Some(own_user_id) = self.client.user_id().map(ToOwned::to_owned) else {
            return;
        };
        for (room_id, room) in &updates.joined {
            if !self.is_current() {
                return;
            }
            self.on_timeline(room_id, &room.timeline, &own_user_id)
                .await;
        }
    }

    /// The updates that were missed may have carried steps the SDK replied
    /// to, and they leave no event to look for gaps from.
    pub(in crate::client) fn on_missed_room_updates(&self) {
        if !self.is_current() {
            return;
        }
        let mut flows = self.flows();
        flows.forget_anchors();
        if flows.has_flows_under_way() {
            self.wake_up.notify_one();
        }
    }

    async fn on_timeline(self: &Arc<Self>, room_id: &RoomId, timeline: &Timeline, own: &UserId) {
        if let Some(gap) = self.flows().gap_before(room_id, timeline) {
            self.tasks
                .spawn(self.clone().check_gap(room_id.to_owned(), gap));
        }
        for event in timeline.events.iter().filter_map(VerificationEvent::parse) {
            let observed = self.flows().observe(room_id, &event, own);
            match observed {
                Some(true) => self.wake_up.notify_one(),
                Some(false) => {}
                None => self.track_if_taking_part(room_id, &event, own).await,
            }
        }
        self.flows().set_anchor(
            room_id,
            timeline.events.last().and_then(TimelineEvent::event_id),
        );
    }

    async fn track_if_taking_part(
        self: &Arc<Self>,
        room_id: &RoomId,
        event: &VerificationEvent,
        own: &UserId,
    ) {
        let other_user = match &event.kind {
            _ if event.sender != own => event.sender.clone(),
            EventKind::Request { to: Some(to) } => to.clone(),
            EventKind::Request { to: None } | EventKind::Step => return,
        };
        let Some(request) = self
            .client
            .encryption()
            .get_verification_request(&other_user, &event.flow_id)
            .await
        else {
            return;
        };
        let addressed_to_us =
            matches!(&event.kind, EventKind::Request { to: Some(to) } if to == own);
        if request.room_id() != Some(room_id) || !takes_part(&request, addressed_to_us) {
            return;
        }
        self.follow(FlowKey::new(room_id, &event.flow_id), other_user, request)
            .await;
        if self.flows().observe(room_id, event, own) == Some(true) {
            self.wake_up.notify_one();
        }
    }

    /// Keeps the room of a flow this device takes part in subscribed until
    /// the flow ends.
    async fn follow(
        self: &Arc<Self>,
        key: FlowKey,
        other_user: OwnedUserId,
        request: VerificationRequest,
    ) {
        let newly_followed = {
            let mut flows = self.flows();
            self.is_current() && flows.track(key.clone(), other_user)
        };
        if !newly_followed {
            return;
        }
        self.sync_pinned_rooms().await;
        self.tasks
            .spawn(self.clone().release_when_finished(key, request));
    }

    async fn release(&self, key: &FlowKey) {
        if !self.is_current() {
            return;
        }
        self.flows().finish(key);
        self.sync_pinned_rooms().await;
    }

    async fn release_when_finished(self: Arc<Self>, key: FlowKey, request: VerificationRequest) {
        tokio::select! {
            _ = self.tasks.token().cancelled() => return,
            () = wait_until_finished(&request) => {}
        }
        self.release(&key).await;
    }

    /// Pinned rooms are read while the subscriptions are locked, so whichever
    /// change submits last submits the latest flows.
    async fn sync_pinned_rooms(&self) {
        if !self.is_current() {
            return;
        }
        self.subscriptions
            .set_pinned(|| self.flows().rooms_under_way())
            .await;
    }

    async fn check_gap(self: Arc<Self>, room_id: OwnedRoomId, gap: Gap) {
        let gap_events = tokio::select! {
            _ = self.tasks.token().cancelled() => return,
            gap_events = self.read_gap(&room_id, &gap) => gap_events,
        };
        let Some(own_user_id) = self.client.user_id() else {
            return;
        };
        let ended =
            self.flows()
                .flows_missing_steps(&gap.flows, gap_events.as_deref(), own_user_id);
        for (flow_id, other_user) in ended {
            self.end_flow(&other_user, &flow_id).await;
        }
    }

    /// The verification events between the gap and the last event seen
    /// before it, or `None` when they cannot be read.
    async fn read_gap(&self, room_id: &RoomId, gap: &Gap) -> Option<Vec<VerificationEvent>> {
        let room = self.client.get_room(room_id)?;
        let mut from = Some(gap.prev_batch.clone()?);
        let mut events = Vec::new();
        loop {
            let messages = match room
                .messages(MessagesOptions::backward().from(from.as_deref()))
                .await
            {
                Ok(messages) => messages,
                Err(error) => {
                    eprintln!("meteor: reading the timeline gap in {room_id} failed: {error}");
                    return None;
                }
            };
            for event in &messages.chunk {
                if event.event_id().as_ref() == Some(&gap.anchor) {
                    return Some(events);
                }
                events.extend(VerificationEvent::parse(event));
            }
            if messages.chunk.is_empty() || messages.end.is_none() {
                return Some(events);
            }
            from = messages.end;
        }
    }

    async fn end_flow(&self, other_user: &UserId, flow_id: &str) {
        if !self.is_current() {
            return;
        }
        let Some(request) = self
            .client
            .encryption()
            .get_verification_request(other_user, flow_id)
            .await
        else {
            return;
        };
        if is_finished(&request) {
            return;
        }
        report_verification_failure(
            other_user.as_str(),
            flow_id,
            request.is_self_verification(),
            MISSED_STEPS.to_owned(),
        )
        .await;
        if let Err(error) = request.cancel().await {
            eprintln!("meteor: cancelling verification {flow_id} failed: {error}");
        }
    }

    async fn send_wake_ups(self: Arc<Self>) {
        loop {
            tokio::select! {
                _ = self.tasks.token().cancelled() => return,
                () = self.wake_up.notified() => {}
            }
            let sent = tokio::select! {
                _ = self.tasks.token().cancelled() => return,
                sent = send_wake_up(&self.client) => sent,
            };
            // Not retried: the wake-up only saves waiting for the long-poll,
            // which ends on its own, and when the server cannot be reached the
            // encryption sync's own recovery sends the queued replies.
            if let Err(error) = sent {
                eprintln!(
                    "meteor: waking the encryption sync for verifications {} failed: {error}",
                    self.flows().describe_flows_under_way()
                );
            }
        }
    }
}

#[cfg(test)]
impl VerificationSync {
    /// Follows `request` as a flow in `room_id`, returning the task that
    /// releases the room once the flow ends.
    pub(in crate::client) async fn follow_for_tests(
        self: &Arc<Self>,
        room_id: &RoomId,
        request: VerificationRequest,
    ) -> tokio::task::JoinHandle<()> {
        let key = FlowKey::new(room_id, request.flow_id());
        self.flows()
            .track(key.clone(), request.other_user_id().to_owned());
        self.sync_pinned_rooms().await;
        crate::client::session::registry::spawn(self.clone().release_when_finished(key, request))
    }
}

/// Keeps the room of an in-room `request` this device takes part in
/// subscribed (see the module docs) until the flow ends (done, cancelled,
/// answered elsewhere) or the session ends. Flows are also followed on their
/// own as their events arrive; this covers flows started or accepted here
/// before any event of theirs synced back. Does nothing once `session` has
/// ended.
pub(in crate::client) async fn keep_verification_room_subscribed(
    session: u64,
    request: &VerificationRequest,
) {
    let Some(room_id) = request.room_id() else {
        return;
    };
    if is_finished(request) {
        return;
    }
    let Some(sync) = current_verification_sync().await else {
        return;
    };
    if sync.session != session {
        return;
    }
    let key = FlowKey::new(room_id, request.flow_id());
    sync.follow(key, request.other_user_id().to_owned(), request.clone())
        .await;
}

/// Whether this device takes part in `request` and it has not ended. A
/// request that only asks is ours to answer when it was sent to us; the SDK
/// also keeps requests a room member sent to someone else.
fn takes_part(request: &VerificationRequest, addressed_to_us: bool) -> bool {
    match request.state() {
        VerificationRequestState::Created { .. } | VerificationRequestState::Ready { .. } => true,
        VerificationRequestState::Requested { .. } => addressed_to_us || request.we_started(),
        VerificationRequestState::Transitioned { verification, .. } => {
            !verification.is_done() && !verification.is_cancelled()
        }
        VerificationRequestState::Done | VerificationRequestState::Cancelled(_) => false,
    }
}

fn is_finished(request: &VerificationRequest) -> bool {
    match request.state() {
        VerificationRequestState::Transitioned { verification, .. } => {
            verification.is_done() || verification.is_cancelled()
        }
        VerificationRequestState::Done | VerificationRequestState::Cancelled(_) => true,
        VerificationRequestState::Created { .. }
        | VerificationRequestState::Requested { .. }
        | VerificationRequestState::Ready { .. } => false,
    }
}

/// Returns once `request` is done, cancelled or answered by another of our
/// devices (which the SDK reports as cancelled), or its current SAS has
/// ended. When both sides start SAS the SDK replaces ours with theirs without
/// ending ours, so the request is followed throughout and the SAS it holds is
/// looked up again on every change.
async fn wait_until_finished(request: &VerificationRequest) {
    let mut request_changes = request.changes();
    loop {
        let mut sas_changes = current_sas(request).map(|sas| sas.changes());
        if is_finished(request) {
            return;
        }
        let sas_change = async {
            match &mut sas_changes {
                Some(changes) => changes.next().await,
                None => std::future::pending().await,
            }
        };
        tokio::select! {
            change = request_changes.next() => {
                if change.is_none() {
                    return;
                }
            }
            Some(_) = sas_change => {}
        }
    }
}

fn current_sas(request: &VerificationRequest) -> Option<SasVerification> {
    match request.state() {
        VerificationRequestState::Transitioned { verification, .. } => verification.sas(),
        _ => None,
    }
}

#[derive(Clone, Debug, Hash, PartialEq, Eq)]
struct FlowKey {
    room_id: OwnedRoomId,
    flow_id: String,
}

impl FlowKey {
    fn new(room_id: &RoomId, flow_id: &str) -> Self {
        Self {
            room_id: room_id.to_owned(),
            flow_id: flow_id.to_owned(),
        }
    }
}

struct Flow {
    other_user: OwnedUserId,
    under_way: bool,
    seen: HashSet<OwnedEventId>,
}

/// The flows under way and the last ones that ended. Ended flows are kept so
/// that their last steps, which may reach us after the SDK reported the end
/// (e.g. our `done` queued while ending on their `mac`), still wake the
/// encryption sync once. Those steps come within a response or two of the
/// end, so only the most recently ended flows are kept; a step of an older
/// one would merely wait for the long-poll.
#[derive(Default)]
struct Flows {
    flows: HashMap<FlowKey, Flow>,
    /// The ended flows still in `flows`, oldest first.
    ended: VecDeque<FlowKey>,
    /// The last event seen in each room with a flow under way, `None` after
    /// missing room updates.
    anchors: HashMap<OwnedRoomId, Option<OwnedEventId>>,
}

struct Gap {
    prev_batch: Option<String>,
    anchor: OwnedEventId,
    flows: Vec<FlowKey>,
}

impl Flows {
    /// Whether `event` of a known flow asks for a wake-up, `None` for an
    /// unknown flow.
    fn observe(
        &mut self,
        room_id: &RoomId,
        event: &VerificationEvent,
        own: &UserId,
    ) -> Option<bool> {
        let flow = self.flows.get_mut(&FlowKey::new(room_id, &event.flow_id))?;
        Some(flow.seen.insert(event.event_id.clone()) && event.awaits_reply(own))
    }

    /// Starts following a flow under way, returning whether it is new.
    fn track(&mut self, key: FlowKey, other_user: OwnedUserId) -> bool {
        if self.flows.contains_key(&key) {
            return false;
        }
        self.flows.insert(
            key,
            Flow {
                other_user,
                under_way: true,
                seen: HashSet::new(),
            },
        );
        true
    }

    fn finish(&mut self, key: &FlowKey) {
        if let Some(flow) = self.flows.get_mut(key).filter(|flow| flow.under_way) {
            flow.under_way = false;
            self.ended.push_back(key.clone());
            if self.ended.len() > ENDED_FLOWS_KEPT
                && let Some(oldest) = self.ended.pop_front()
            {
                self.flows.remove(&oldest);
            }
        }
        if !self.room_has_flows_under_way(&key.room_id) {
            self.anchors.remove(&key.room_id);
        }
    }

    fn flows_under_way(&self) -> impl Iterator<Item = (&FlowKey, &Flow)> {
        self.flows.iter().filter(|(_, flow)| flow.under_way)
    }

    fn has_flows_under_way(&self) -> bool {
        self.flows_under_way().next().is_some()
    }

    fn room_has_flows_under_way(&self, room_id: &RoomId) -> bool {
        self.flows_under_way()
            .any(|(key, _)| key.room_id == room_id)
    }

    fn rooms_under_way(&self) -> BTreeSet<OwnedRoomId> {
        self.flows_under_way()
            .map(|(key, _)| key.room_id.clone())
            .collect()
    }

    fn describe_flows_under_way(&self) -> String {
        let flows: Vec<String> = self
            .flows_under_way()
            .map(|(key, flow)| {
                format!(
                    "{} with {} in {}",
                    key.flow_id, flow.other_user, key.room_id
                )
            })
            .collect();
        flows.join(", ")
    }

    fn set_anchor(&mut self, room_id: &RoomId, last_event_id: Option<OwnedEventId>) {
        if !self.room_has_flows_under_way(room_id) {
            return;
        }
        if let Some(last_event_id) = last_event_id {
            self.anchors.insert(room_id.to_owned(), Some(last_event_id));
        }
    }

    fn forget_anchors(&mut self) {
        self.anchors.values_mut().for_each(|anchor| *anchor = None);
    }

    /// The events `timeline` skipped since the last one seen in the room, if
    /// a flow under way there may have lost a step to them.
    fn gap_before(&self, room_id: &RoomId, timeline: &Timeline) -> Option<Gap> {
        if !timeline.limited {
            return None;
        }
        let anchor = self.anchors.get(room_id)?.clone()?;
        if timeline
            .events
            .iter()
            .any(|event| event.event_id().as_ref() == Some(&anchor))
        {
            return None;
        }
        let flows: Vec<FlowKey> = self
            .flows_under_way()
            .filter(|(key, _)| key.room_id == room_id)
            .map(|(key, _)| key.clone())
            .collect();
        Some(Gap {
            prev_batch: timeline.prev_batch.clone(),
            anchor,
            flows,
        })
    }

    /// The flows among `flows` still under way that lost a step of the other
    /// side to `gap_events`, all of them when the gap could not be read.
    fn flows_missing_steps(
        &self,
        flows: &[FlowKey],
        gap_events: Option<&[VerificationEvent]>,
        own: &UserId,
    ) -> Vec<(String, OwnedUserId)> {
        flows
            .iter()
            .filter_map(|key| {
                let flow = self.flows.get(key).filter(|flow| flow.under_way)?;
                let missed = gap_events.is_none_or(|events| {
                    events.iter().any(|event| {
                        event.flow_id == key.flow_id
                            && event.sender != own
                            && !flow.seen.contains(&event.event_id)
                    })
                });
                missed.then(|| (key.flow_id.clone(), flow.other_user.clone()))
            })
            .collect()
    }
}

#[derive(Debug, PartialEq)]
enum EventKind {
    Request { to: Option<OwnedUserId> },
    Step,
}

#[derive(Debug, PartialEq)]
struct VerificationEvent {
    event_id: OwnedEventId,
    flow_id: String,
    sender: OwnedUserId,
    kind: EventKind,
}

#[derive(Deserialize)]
struct EventHeader {
    #[serde(rename = "type")]
    event_type: String,
    event_id: OwnedEventId,
    sender: OwnedUserId,
    #[serde(default)]
    content: ContentHeader,
}

#[derive(Default, Deserialize)]
struct ContentHeader {
    msgtype: Option<String>,
    to: Option<OwnedUserId>,
    #[serde(rename = "m.relates_to")]
    relates_to: Option<RelationHeader>,
}

#[derive(Deserialize)]
struct RelationHeader {
    event_id: Option<OwnedEventId>,
}

impl VerificationEvent {
    fn parse(event: &TimelineEvent) -> Option<Self> {
        let header = event.raw().deserialize_as_unchecked::<EventHeader>().ok()?;
        let (flow_id, kind) = if header.event_type.starts_with(VERIFICATION_EVENT_PREFIX) {
            let flow_id = header.content.relates_to?.event_id?;
            (flow_id.to_string(), EventKind::Step)
        } else if header.content.msgtype.as_deref() == Some(VERIFICATION_REQUEST_MSGTYPE) {
            (
                header.event_id.to_string(),
                EventKind::Request {
                    to: header.content.to,
                },
            )
        } else {
            return None;
        };
        Some(Self {
            event_id: header.event_id,
            flow_id,
            sender: header.sender,
            kind,
        })
    }

    /// Whether the SDK may have queued a reply to this event.
    fn awaits_reply(&self, own: &UserId) -> bool {
        self.kind == EventKind::Step && self.sender != own
    }
}

pub(super) async fn send_wake_up(client: &Client) -> Result<(), matrix_sdk::Error> {
    let (Some(user_id), Some(device_id)) = (client.user_id(), client.device_id()) else {
        return Ok(());
    };
    let content: Raw<AnyToDeviceEventContent> =
        Raw::from_json(to_raw_value(&serde_json::Map::new())?);
    let messages = BTreeMap::from([(
        user_id.to_owned(),
        BTreeMap::from([(
            DeviceIdOrAllDevices::DeviceId(device_id.to_owned()),
            content,
        )]),
    )]);
    let request = send_event_to_device::v3::Request::new_raw(
        ToDeviceEventType::from(WAKE_EVENT_TYPE),
        TransactionId::new(),
        messages,
    );
    client.send(request).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{
        ENDED_FLOWS_KEPT, EventKind, Flow, FlowKey, Flows, VerificationEvent, VerificationSync,
        keep_verification_room_subscribed,
    };
    use crate::client::{
        encryption::verification::{current_sas_flows, register_verification_handlers},
        rooms::left_elsewhere::LeftElsewhereChecks,
        session::lifecycle::{current_session, replace_session_for_tests},
        session::sync::{
            RoomSubscriptions, start_running_sync, start_sync_service, subscribe_to_room,
        },
        session::tasks::SessionTasks,
        testing::homeserver::read_request,
    };
    use crate::dto::{VerificationCancelCodeData, VerificationFlowStateData};
    use matrix_sdk::{
        Client, SessionMeta, SessionTokens,
        authentication::matrix::MatrixSession,
        deserialized_responses::TimelineEvent,
        ruma::{
            MilliSecondsSinceUnixEpoch, OwnedRoomId, RoomId, canonical_json::to_canonical_value,
            owned_room_id, owned_user_id, room_id, serde::Raw, user_id,
        },
        sync::{JoinedRoomUpdate, RoomUpdates, Timeline},
    };
    use matrix_sdk_crypto::vodozemac::{
        Curve25519PublicKey, Curve25519SecretKey, Ed25519SecretKey,
    };
    use matrix_sdk_ui::sync_service::SyncService;
    use serde_json::{Value, json};
    use std::{
        collections::{BTreeSet, HashSet},
        sync::Arc,
    };
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpStream},
        sync::watch,
    };

    const OWN_USER_ID: &str = "@me:localhost";
    const OWN_DEVICE_ID: &str = "DEVICE";
    const PEER_USER_ID: &str = "@peer:localhost";
    const PEER_DEVICE_ID: &str = "PEERDEVICE";
    const ROOM_ID: &str = "!verify:localhost";
    const REQUEST_ID: &str = "$request";

    fn event(event_type: &str, event_id: &str, sender: &str, content: Value) -> Value {
        json!({
            "type": event_type,
            "sender": sender,
            "event_id": event_id,
            "origin_server_ts": u64::from(MilliSecondsSinceUnixEpoch::now().get()),
            "content": content,
        })
    }

    fn request_event() -> Value {
        event(
            "m.room.message",
            REQUEST_ID,
            PEER_USER_ID,
            json!({
                "msgtype": "m.key.verification.request",
                "body": "",
                "from_device": PEER_DEVICE_ID,
                "methods": ["m.sas.v1"],
                "to": OWN_USER_ID,
            }),
        )
    }

    fn step(step: &str, event_id: &str, sender: &str, mut content: Value) -> Value {
        content["m.relates_to"] = json!({ "rel_type": "m.reference", "event_id": REQUEST_ID });
        event(
            &format!("m.key.verification.{step}"),
            event_id,
            sender,
            content,
        )
    }

    fn sas_start(event_id: &str) -> Value {
        step(
            "start",
            event_id,
            PEER_USER_ID,
            json!({
                "from_device": PEER_DEVICE_ID,
                "method": "m.sas.v1",
                "key_agreement_protocols": ["curve25519-hkdf-sha256"],
                "hashes": ["sha256"],
                "message_authentication_codes": ["hkdf-hmac-sha256.v2"],
                "short_authentication_string": ["decimal", "emoji"],
            }),
        )
    }

    fn text(event_id: &str) -> Value {
        event(
            "m.room.message",
            event_id,
            PEER_USER_ID,
            json!({ "msgtype": "m.text", "body": "hi" }),
        )
    }

    fn timeline_event(event: &Value) -> TimelineEvent {
        TimelineEvent::from_plaintext(Raw::new(event).map_or_else(
            |error| panic!("serializing the event failed: {error:?}"),
            |raw| raw.cast_unchecked(),
        ))
    }

    fn verification_event(event: &Value) -> VerificationEvent {
        match VerificationEvent::parse(&timeline_event(event)) {
            Some(parsed) => parsed,
            None => panic!("not a verification event: {event}"),
        }
    }

    fn timeline(limited: bool, events: &[Value]) -> Timeline {
        Timeline {
            limited,
            prev_batch: Some("gap".to_owned()),
            events: events.iter().map(timeline_event).collect(),
        }
    }

    fn flow_key() -> FlowKey {
        FlowKey::new(room_id!("!verify:localhost"), REQUEST_ID)
    }

    /// Flows with the request of [`request_event`] under way in [`ROOM_ID`],
    /// last seen at the request.
    fn flows_with_request() -> Flows {
        let mut flows = Flows::default();
        let own = user_id!("@me:localhost");
        flows.track(flow_key(), owned_user_id!("@peer:localhost"));
        flows.observe(
            room_id!("!verify:localhost"),
            &verification_event(&request_event()),
            own,
        );
        flows.set_anchor(
            room_id!("!verify:localhost"),
            Some(
                REQUEST_ID
                    .try_into()
                    .unwrap_or_else(|error| panic!("{error:?}")),
            ),
        );
        flows
    }

    #[test]
    fn requests_and_steps_are_verification_events_of_their_flow() {
        assert_eq!(
            verification_event(&request_event()),
            VerificationEvent {
                event_id: REQUEST_ID
                    .try_into()
                    .unwrap_or_else(|error| panic!("{error:?}")),
                flow_id: REQUEST_ID.to_owned(),
                sender: owned_user_id!("@peer:localhost"),
                kind: EventKind::Request {
                    to: Some(owned_user_id!("@me:localhost")),
                },
            }
        );
        let start = verification_event(&sas_start("$start"));
        assert_eq!(start.flow_id, REQUEST_ID);
        assert_eq!(start.kind, EventKind::Step);
        assert_eq!(
            VerificationEvent::parse(&timeline_event(&text("$text"))),
            None
        );
    }

    #[test]
    fn each_step_of_the_other_side_wakes_up_once() {
        let mut flows = flows_with_request();
        let own = user_id!("@me:localhost");
        let room = room_id!("!verify:localhost");
        let start = verification_event(&sas_start("$start"));
        assert_eq!(flows.observe(room, &start, own), Some(true));
        // The same step again, as a room subscription's first response or a
        // reconnect replays it.
        assert_eq!(flows.observe(room, &start, own), Some(false));
        let own_step = verification_event(&step("accept", "$accept", OWN_USER_ID, json!({})));
        assert_eq!(flows.observe(room, &own_step, own), Some(false));
        let unknown_flow = verification_event(&event(
            "m.key.verification.key",
            "$other",
            PEER_USER_ID,
            json!({ "m.relates_to": { "rel_type": "m.reference", "event_id": "$another" } }),
        ));
        assert_eq!(flows.observe(room, &unknown_flow, own), None);
    }

    #[test]
    fn an_ended_flow_still_wakes_up_for_its_last_unseen_steps() {
        let mut flows = flows_with_request();
        let own = user_id!("@me:localhost");
        let room = room_id!("!verify:localhost");
        flows.finish(&flow_key());
        assert!(flows.rooms_under_way().is_empty());
        let done = verification_event(&step("done", "$done", PEER_USER_ID, json!({})));
        assert_eq!(flows.observe(room, &done, own), Some(true));
        assert_eq!(flows.observe(room, &done, own), Some(false));
    }

    #[test]
    fn only_the_most_recently_ended_flows_are_kept() {
        let mut flows = Flows::default();
        let own = user_id!("@me:localhost");
        let room = room_id!("!verify:localhost");
        let keys: Vec<FlowKey> = (0..=ENDED_FLOWS_KEPT)
            .map(|n| FlowKey::new(room, &format!("$request{n}")))
            .collect();
        for key in &keys {
            flows.track(key.clone(), owned_user_id!("@peer:localhost"));
            flows.finish(key);
            flows.finish(key);
        }
        assert_eq!(flows.flows.len(), ENDED_FLOWS_KEPT);
        let done = |flow_id: &str| {
            verification_event(&event(
                "m.key.verification.done",
                &format!("$done-{flow_id}"),
                PEER_USER_ID,
                json!({ "m.relates_to": { "rel_type": "m.reference", "event_id": flow_id } }),
            ))
        };
        assert_eq!(flows.observe(room, &done("$request0"), own), None);
        let newest = format!("$request{ENDED_FLOWS_KEPT}");
        assert_eq!(flows.observe(room, &done(&newest), own), Some(true));
    }

    #[test]
    fn only_a_limited_timeline_that_skips_the_last_seen_event_is_a_gap() {
        let mut flows = flows_with_request();
        let room = room_id!("!verify:localhost");
        assert!(
            flows
                .gap_before(room, &timeline(false, &[text("$a")]))
                .is_none()
        );
        let overlapping = timeline(true, &[request_event(), text("$a")]);
        assert!(flows.gap_before(room, &overlapping).is_none());
        let gap = flows.gap_before(room, &timeline(true, &[text("$a")]));
        assert_eq!(gap.map(|gap| gap.flows), Some(vec![flow_key()]));

        flows.forget_anchors();
        assert!(
            flows
                .gap_before(room, &timeline(true, &[text("$a")]))
                .is_none()
        );
        flows.set_anchor(
            room,
            Some("$a".try_into().unwrap_or_else(|error| panic!("{error:?}"))),
        );
        assert!(
            flows
                .gap_before(room, &timeline(true, &[text("$b")]))
                .is_some()
        );
        flows.finish(&flow_key());
        assert!(
            flows
                .gap_before(room, &timeline(true, &[text("$c")]))
                .is_none()
        );
    }

    #[test]
    fn a_flow_misses_a_step_when_the_gap_holds_an_unseen_one_of_the_other_side() {
        let flows = flows_with_request();
        let own = user_id!("@me:localhost");
        let ended = vec![(REQUEST_ID.to_owned(), owned_user_id!("@peer:localhost"))];
        let missing = |events: &[Value]| {
            let events: Vec<VerificationEvent> = events.iter().map(verification_event).collect();
            flows.flows_missing_steps(&[flow_key()], Some(&events), own)
        };
        assert_eq!(missing(&[sas_start("$start")]), ended);
        assert!(missing(&[]).is_empty());
        assert!(missing(&[request_event()]).is_empty());
        assert!(missing(&[step("ready", "$ready", OWN_USER_ID, json!({}))]).is_empty());
        let other_flow = event(
            "m.key.verification.start",
            "$elsewhere",
            PEER_USER_ID,
            json!({ "m.relates_to": { "rel_type": "m.reference", "event_id": "$another" } }),
        );
        assert!(missing(&[other_flow]).is_empty());
        assert_eq!(
            flows.flows_missing_steps(&[flow_key()], None, own),
            ended,
            "a gap that cannot be read may have lost anything"
        );
    }

    async fn offline_client() -> Client {
        let client = match Client::builder()
            .homeserver_url("http://127.0.0.1:9")
            .build()
            .await
        {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        if let Err(error) = client.restore_session(own_session()).await {
            panic!("restoring the session failed: {error:?}");
        }
        client
    }

    fn own_session() -> MatrixSession {
        MatrixSession {
            meta: SessionMeta {
                user_id: owned_user_id!("@me:localhost"),
                device_id: OWN_DEVICE_ID.into(),
            },
            tokens: SessionTokens {
                access_token: "token".to_owned(),
                refresh_token: None,
            },
        }
    }

    async fn unstarted_subscriptions(client: &Client) -> Arc<RoomSubscriptions> {
        match SyncService::builder(client.clone()).build().await {
            Ok(service) => Arc::new(RoomSubscriptions::new(Arc::new(service))),
            Err(error) => panic!("building the sync service failed: {error:?}"),
        }
    }

    fn under_way(room_id: &RoomId) -> (FlowKey, Flow) {
        (
            FlowKey::new(room_id, REQUEST_ID),
            Flow {
                other_user: owned_user_id!("@peer:localhost"),
                under_way: true,
                seen: HashSet::new(),
            },
        )
    }

    fn updates_with(room_id: OwnedRoomId, events: &[Value]) -> RoomUpdates {
        let room = JoinedRoomUpdate {
            timeline: timeline(false, events),
            ..Default::default()
        };
        let mut updates = RoomUpdates::default();
        updates.joined.insert(room_id, room);
        updates
    }

    /// Flows and subscriptions belong to the session that started them, so
    /// work still running for an ended session changes neither.
    async fn assert_ended_session_changes_nothing(end_session: impl FnOnce(&SessionTasks)) {
        let client = offline_client().await;
        let subscriptions = unstarted_subscriptions(&client).await;
        let tasks = SessionTasks::new();
        let sync =
            VerificationSync::start(client, subscriptions.clone(), current_session(), &tasks);
        let (key, flow) = under_way(room_id!("!first:localhost"));
        sync.flows().flows.insert(key, flow);
        sync.sync_pinned_rooms().await;
        let pinned = BTreeSet::from([owned_room_id!("!first:localhost")]);
        assert_eq!(subscriptions.pinned_for_tests().await, pinned);

        end_session(&tasks);
        let (key, flow) = under_way(room_id!("!second:localhost"));
        sync.flows().flows.insert(key.clone(), flow);
        sync.sync_pinned_rooms().await;
        sync.on_room_updates(&updates_with(
            owned_room_id!("!second:localhost"),
            &[sas_start("$start")],
        ))
        .await;
        assert_eq!(subscriptions.pinned_for_tests().await, pinned);
        assert!(sync.flows().flows[&key].seen.is_empty());
        tasks.end().await;
    }

    #[tokio::test]
    async fn a_replaced_session_changes_no_flows_or_subscriptions() {
        assert_ended_session_changes_nothing(|_| replace_session_for_tests()).await;
    }

    #[tokio::test]
    async fn a_cancelled_session_changes_no_flows_or_subscriptions() {
        assert_ended_session_changes_nothing(|tasks| tasks.token().cancel()).await;
    }

    #[derive(Default)]
    struct SlidingSyncState {
        room_list_bodies: Vec<Value>,
        encryption_bodies: Vec<Value>,
        /// Encryption long-polls currently held open.
        encryption_waiting: u32,
        room_list_waiting: u32,
        pending_room_events: Vec<Value>,
        /// Sends the pending events as a limited timeline with this
        /// `prev_batch`.
        pending_gap: Option<String>,
        /// Answers `/messages` from the gap, newest first.
        gap_events: Vec<Value>,
        /// `(path, body)` of each `sendToDevice` request.
        to_device_messages: Vec<(String, Value)>,
        /// The event type of each event sent to a room.
        room_sends: Vec<String>,
    }

    impl SlidingSyncState {
        /// Only a to-device message for this device ends its encryption
        /// long-poll, as on a real server.
        fn messages_for_own_device(&self) -> usize {
            self.to_device_messages
                .iter()
                .filter(|(_, body)| body["messages"][OWN_USER_ID].get(OWN_DEVICE_ID).is_some())
                .count()
        }
    }

    /// A sliding sync homeserver whose long-polls only return when there is
    /// something to deliver, as a real one does within its poll timeout: the
    /// room list when the test hands it events, the encryption sync when a
    /// to-device message for this device is sent.
    #[derive(Clone)]
    struct SlidingSyncServer {
        state: Arc<watch::Sender<SlidingSyncState>>,
        peer_device_keys: Arc<Value>,
    }

    impl SlidingSyncServer {
        async fn wait_until(&self, condition: impl Fn(&SlidingSyncState) -> bool) {
            let mut receiver = self.state.subscribe();
            if let Err(error) = receiver.wait_for(|state| condition(state)).await {
                panic!("the server stopped: {error:?}");
            }
        }

        fn deliver(&self, events: Vec<Value>) {
            self.state
                .send_modify(|state| state.pending_room_events.extend(events));
        }

        async fn serve(self, mut stream: TcpStream) {
            let mut buffer = Vec::new();
            while let Some((line, body)) = read_request(&mut stream, &mut buffer).await {
                let Some(response) = self.respond(&line, &body, &mut stream).await else {
                    return;
                };
                let response = format!(
                    "HTTP/1.1 {}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{}",
                    response.0,
                    response.1.len(),
                    response.1
                );
                if stream.write_all(response.as_bytes()).await.is_err() {
                    return;
                }
            }
        }

        async fn respond(
            &self,
            line: &str,
            body: &[u8],
            stream: &mut TcpStream,
        ) -> Option<(&'static str, String)> {
            let body: Value = serde_json::from_slice(body).unwrap_or_default();
            if line.contains("/_matrix/client/versions") {
                return Some(ok(json!({
                    "versions": ["v1.11"],
                    "unstable_features": { "org.matrix.simplified_msc3575": true },
                })));
            }
            if line.contains("simplified_msc3575/sync") {
                return if body["conn_id"] == "encryption" {
                    self.encryption_sync(body, stream).await
                } else {
                    self.room_list_sync(body, stream).await
                };
            }
            if line.starts_with("PUT") && line.contains("/sendToDevice/") {
                self.state.send_modify(|state| {
                    state.to_device_messages.push((line.to_owned(), body));
                });
                return Some(ok(json!({})));
            }
            if line.starts_with("PUT") && line.contains("/send/") {
                let event_type = line
                    .split("/send/")
                    .nth(1)
                    .and_then(|rest| rest.split('/').next())
                    .unwrap_or_default()
                    .to_owned();
                self.state
                    .send_modify(|state| state.room_sends.push(event_type.clone()));
                return Some(ok(json!({ "event_id": format!("$sent-{event_type}") })));
            }
            if line.contains("/messages") {
                let chunk = self.state.borrow().gap_events.clone();
                return Some(ok(json!({ "start": "gap", "chunk": chunk })));
            }
            if line.contains("/keys/upload") {
                return Some(ok(
                    json!({ "one_time_key_counts": { "signed_curve25519": 50 } }),
                ));
            }
            if line.contains("/keys/query") {
                let device_keys = if body["device_keys"].get(PEER_USER_ID).is_some() {
                    json!({ PEER_USER_ID: { PEER_DEVICE_ID: *self.peer_device_keys } })
                } else {
                    json!({})
                };
                return Some(ok(json!({ "device_keys": device_keys, "failures": {} })));
            }
            Some((
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND", "error": "not here" }).to_string(),
            ))
        }

        async fn encryption_sync(
            &self,
            body: Value,
            stream: &mut TcpStream,
        ) -> Option<(&'static str, String)> {
            let mut request = 0;
            let mut delivered = 0;
            self.state.send_modify(|state| {
                state.encryption_bodies.push(body);
                request = state.encryption_bodies.len();
                delivered = state.messages_for_own_device();
            });
            if request > 1 {
                self.hold(
                    stream,
                    |state| state.encryption_waiting += 1,
                    |state| {
                        state.encryption_waiting -= 1;
                    },
                    |state| state.messages_for_own_device() > delivered,
                )
                .await?;
            }
            Some(ok(
                json!({ "pos": format!("e{request}"), "extensions": {} }),
            ))
        }

        async fn room_list_sync(
            &self,
            body: Value,
            stream: &mut TcpStream,
        ) -> Option<(&'static str, String)> {
            let mut first = false;
            self.state.send_modify(|state| {
                first = state.room_list_bodies.is_empty();
                state.room_list_bodies.push(body);
            });
            let room = if first {
                json!({
                    "name": "Verification",
                    "initial": true,
                    "required_state": [
                        event("m.room.create", "$create", OWN_USER_ID, json!({ "room_version": "11" })),
                        {
                            "type": "m.room.member",
                            "state_key": OWN_USER_ID,
                            "sender": OWN_USER_ID,
                            "event_id": "$member",
                            "origin_server_ts": 1,
                            "content": { "membership": "join" },
                        },
                    ],
                    "timeline": [],
                })
            } else {
                self.hold(
                    stream,
                    |state| state.room_list_waiting += 1,
                    |state| {
                        state.room_list_waiting -= 1;
                    },
                    |state| !state.pending_room_events.is_empty(),
                )
                .await?;
                let mut events = Vec::new();
                let mut gap = None;
                self.state.send_modify(|state| {
                    events = std::mem::take(&mut state.pending_room_events);
                    gap = state.pending_gap.take();
                });
                match gap {
                    Some(prev_batch) => {
                        json!({ "timeline": events, "limited": true, "prev_batch": prev_batch })
                    }
                    None => json!({ "timeline": events }),
                }
            };
            Some(ok(json!({
                "pos": "r1",
                "lists": { "all_rooms": { "count": 1 } },
                "rooms": { ROOM_ID: room },
            })))
        }

        /// Holds a long-poll until `ready`, or returns `None` when the client
        /// gives up on it.
        async fn hold(
            &self,
            stream: &mut TcpStream,
            enter: impl FnOnce(&mut SlidingSyncState),
            leave: impl FnOnce(&mut SlidingSyncState),
            ready: impl Fn(&SlidingSyncState) -> bool,
        ) -> Option<()> {
            self.state.send_modify(enter);
            let mut receiver = self.state.subscribe();
            let mut probe = [0u8; 1];
            let outcome = tokio::select! {
                result = receiver.wait_for(|state| ready(state)) => result.ok().map(|_| ()),
                _ = stream.read(&mut probe) => None,
            };
            self.state.send_modify(leave);
            outcome
        }
    }

    fn ok(body: Value) -> (&'static str, String) {
        ("200 OK", body.to_string())
    }

    fn canonical(value: &Value) -> String {
        match to_canonical_value(value) {
            Ok(value) => value.to_string(),
            Err(error) => panic!("not canonical JSON: {error:?}"),
        }
    }

    /// The device keys of the peer's device, signed as the SDK requires before
    /// it accepts a verification request from it.
    fn peer_device_keys() -> Value {
        let signing_key = Ed25519SecretKey::new();
        let mut keys = json!({
            "user_id": PEER_USER_ID,
            "device_id": PEER_DEVICE_ID,
            "algorithms": ["m.olm.v1.curve25519-aes-sha2", "m.megolm.v1.aes-sha2"],
            "keys": {
                format!("ed25519:{PEER_DEVICE_ID}"): signing_key.public_key().to_base64(),
                format!("curve25519:{PEER_DEVICE_ID}"):
                    Curve25519PublicKey::from(&Curve25519SecretKey::new()).to_base64(),
            },
        });
        let signature = signing_key.sign(canonical(&keys).as_bytes()).to_base64();
        keys["signatures"] =
            json!({ PEER_USER_ID: { format!("ed25519:{PEER_DEVICE_ID}"): signature } });
        keys
    }

    async fn syncing_client() -> (Arc<Client>, SlidingSyncServer, SessionTasks) {
        let server = SlidingSyncServer {
            state: Arc::new(watch::channel(SlidingSyncState::default()).0),
            peer_device_keys: Arc::new(peer_device_keys()),
        };
        let listener = match TcpListener::bind("127.0.0.1:0").await {
            Ok(listener) => listener,
            Err(error) => panic!("binding failed: {error:?}"),
        };
        let address = match listener.local_addr() {
            Ok(address) => address,
            Err(error) => panic!("reading the address failed: {error:?}"),
        };
        let accepting = server.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(accepting.clone().serve(stream));
            }
        });
        let client = match Client::builder()
            .homeserver_url(format!("http://{address}"))
            .build()
            .await
        {
            Ok(client) => Arc::new(client),
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        if let Err(error) = client.restore_session(own_session()).await {
            panic!("restoring the session failed: {error:?}");
        }
        let tasks = start_running_sync(&crate::client::session::registry::current()).await;
        if let Err(error) = start_sync_service(
            client.clone(),
            LeftElsewhereChecks::spawn(client.clone(), &tasks),
            &tasks,
        )
        .await
        {
            panic!("starting sync failed: {error}");
        }
        server
            .wait_until(|state| state.encryption_waiting == 1 && state.room_list_waiting == 1)
            .await;
        if let Err(error) = client
            .encryption()
            .request_user_identity(user_id!("@peer:localhost"))
            .await
        {
            panic!("fetching the peer's devices failed: {error:?}");
        }
        (client, server, tasks)
    }

    fn subscribes(body: &Value, room_id: &str) -> bool {
        body["room_subscriptions"].get(room_id).is_some()
    }

    /// The peer asks this device to verify, which keeps the room subscribed.
    async fn receive_request(server: &SlidingSyncServer) {
        server.deliver(vec![request_event()]);
        server
            .wait_until(|state| {
                state
                    .room_list_bodies
                    .last()
                    .is_some_and(|body| subscribes(body, ROOM_ID))
            })
            .await;
    }

    /// The long-polls never end on their own here, so this only finishes if
    /// the step makes the encryption sync start over (which is when the SDK
    /// sends its queued reply) with a wake-up for exactly this device.
    #[tokio::test]
    async fn a_peer_step_of_our_flow_wakes_the_encryption_sync_and_keeps_the_room_subscribed() {
        let (client, server, tasks) = syncing_client().await;
        receive_request(&server).await;
        let Some(request) = client
            .encryption()
            .get_verification_request(user_id!("@peer:localhost"), REQUEST_ID)
            .await
        else {
            panic!("the SDK did not take up the request");
        };
        if let Err(error) = request.accept().await {
            panic!("accepting failed: {error:?}");
        }
        assert!(
            server.state.borrow().to_device_messages.is_empty(),
            "a request alone needs no wake-up"
        );
        let encryption_requests = server.state.borrow().encryption_bodies.len();

        server.deliver(vec![sas_start("$start")]);

        server
            .wait_until(|state| state.encryption_bodies.len() > encryption_requests)
            .await;
        let state = server.state.borrow();
        let [(path, body)] = state.to_device_messages.as_slice() else {
            panic!("expected one wake-up: {:?}", state.to_device_messages);
        };
        assert!(path.contains("/sendToDevice/cc.lxy.meteor.encryption_sync_wake/"));
        assert_eq!(
            *body,
            json!({ "messages": { OWN_USER_ID: { OWN_DEVICE_ID: {} } } })
        );
        let Some(next_poll) = state.encryption_bodies.last() else {
            panic!("no encryption sync request");
        };
        assert_eq!(next_poll["extensions"]["to_device"]["enabled"], json!(true));
        drop(state);

        let opened: Vec<String> = (0..6).map(|n| format!("!opened{n}:localhost")).collect();
        for room_id in &opened {
            match RoomId::parse(room_id) {
                Ok(room_id) => subscribe_to_room(&room_id).await,
                Err(error) => panic!("{error:?}"),
            }
        }
        server
            .wait_until(|state| {
                state.room_list_bodies.last().is_some_and(|body| {
                    subscribes(body, ROOM_ID)
                        && opened[1..].iter().all(|room_id| subscribes(body, room_id))
                })
            })
            .await;
        tasks.end().await;
    }

    /// The SDK also takes up requests a room member sent to someone else,
    /// which are not followed on their own, unlike through the entry point.
    #[tokio::test]
    async fn the_entry_point_keeps_a_flow_room_subscribed_until_it_ends() {
        let (client, server, tasks) = syncing_client().await;
        let mut request = request_event();
        request["content"]["to"] = json!("@someone-else:localhost");
        server.deliver(vec![request]);
        server
            .wait_until(|state| state.room_list_bodies.len() > 2)
            .await;
        let request = loop {
            // The update is processed after the poll that follows it is sent.
            if let Some(request) = client
                .encryption()
                .get_verification_request(user_id!("@peer:localhost"), REQUEST_ID)
                .await
            {
                break request;
            }
            let polls = server.state.borrow().room_list_bodies.len();
            server.deliver(vec![text(&format!("$wait{polls}"))]);
            server
                .wait_until(|state| state.room_list_bodies.len() > polls)
                .await;
        };
        assert!(
            !server
                .state
                .borrow()
                .room_list_bodies
                .iter()
                .any(|body| subscribes(body, ROOM_ID))
        );

        keep_verification_room_subscribed(current_session(), &request).await;
        server
            .wait_until(|state| {
                state
                    .room_list_bodies
                    .last()
                    .is_some_and(|body| subscribes(body, ROOM_ID))
            })
            .await;

        if let Err(error) = request.cancel().await {
            panic!("cancelling failed: {error:?}");
        }
        for n in 0.. {
            let polls = server.state.borrow().room_list_bodies.len();
            server.deliver(vec![text(&format!("$later{n}"))]);
            server
                .wait_until(|state| state.room_list_bodies.len() > polls)
                .await;
            let released = server
                .state
                .borrow()
                .room_list_bodies
                .last()
                .is_some_and(|body| !subscribes(body, ROOM_ID));
            if released {
                break;
            }
        }
        tasks.end().await;
    }

    #[tokio::test]
    async fn a_gap_that_lost_a_peer_step_ends_the_flow_and_releases_the_room() {
        let (client, server, tasks) = syncing_client().await;
        register_verification_handlers(&client);
        receive_request(&server).await;

        server.state.send_modify(|state| {
            state.gap_events = vec![text("$before"), sas_start("$lost"), request_event()];
            state.pending_gap = Some("gap".to_owned());
            state.pending_room_events.push(text("$after"));
        });

        server
            .wait_until(|state| {
                state
                    .room_sends
                    .iter()
                    .any(|event_type| event_type == "m.key.verification.cancel")
            })
            .await;
        let flows = current_sas_flows();
        assert!(
            flows.iter().any(|flow| flow.flow_id == REQUEST_ID
                && flow.state == VerificationFlowStateData::Cancelled
                && flow
                    .cancellation
                    .as_ref()
                    .is_some_and(|cancellation| matches!(
                        cancellation.code,
                        VerificationCancelCodeData::Failed
                    ))),
            "{:?}",
            flows
                .iter()
                .map(|flow| (&flow.flow_id, flow.state))
                .collect::<Vec<_>>()
        );
        // Dropping a subscription does not cut the long-poll short, so it only
        // shows in the requests after the release.
        for n in 0.. {
            let polls = server.state.borrow().room_list_bodies.len();
            server.deliver(vec![text(&format!("$later{n}"))]);
            server
                .wait_until(|state| state.room_list_bodies.len() > polls)
                .await;
            let released = server
                .state
                .borrow()
                .room_list_bodies
                .last()
                .is_some_and(|body| !subscribes(body, ROOM_ID));
            if released {
                break;
            }
        }
        tasks.end().await;
    }
}
