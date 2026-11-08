//! The media keys of a call this device is in, from joining until it leaves:
//! handing this device's keys to the others over Olm, taking in theirs, and
//! telling Dart which key each LiveKit participant's media is under.
//!
//! A key counts only from a device `crypto::key_trust` trusts, as Olm vouches
//! for the sender, and only for the member that device sent: the
//! sender, its device and the member ID the key names have to be those of a
//! membership in the call. A membership that came encrypted is the device's
//! whose Megolm session it is under, and counts for no other. Keys that come
//! before the membership wait for it. Keys sent in the clear are dropped.
//!
//! Sending goes on beside the rest, so that nothing waits for it: a new key
//! counts as known to whoever it is on its way to, and is used on time, and
//! a message that could not go out for now goes again once the server
//! answers anyone.

use super::calls::Calls;
use crate::accounts::{Account, AccountEvent};
use crate::crypto::{CryptoError, DeviceOf, KeyTrust, Security};
use crate::rtc::{
    CallMember, Deliveries, Inbound, KeyMessage, KeySender, MEDIA_KEY_EVENT_TYPES, MediaKey,
    MembershipSeal, Outbound, OwnDevice, Parcel, ParticipantKey, ReceivedKey, Recipient, Rollout,
    Shipment, key_content, recipients, sealed_member,
};
use crate::runtime::Session;
use matrix_sdk_common::deserialized_responses::{EncryptionInfo, ProcessedToDeviceEvent};
use matrix_sdk_crypto::types::events::room::encrypted::EncryptedEvent;
use meteor_dto::CallMediaKeyData;
use ruma::{DeviceId, OwnedDeviceId, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, serde::Raw};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    pin::Pin,
    sync::Arc,
};
use tokio::{
    sync::{mpsc, watch},
    time::{Instant, sleep_until},
};

/// What the media keys of a call are told.
pub(crate) enum MediaInput {
    /// The members of the call, as sync last brought them, now that this
    /// device is in it as `member_id`.
    Members {
        member_id: String,
        members: Vec<CallMember>,
        encrypted: bool,
        /// Whether the room is, which memberships that came in the clear
        /// are held to.
        room_encrypted: bool,
    },
    /// A key message Olm decrypted, from `info.sender`.
    Key {
        info: Box<EncryptionInfo>,
        message: KeyMessage,
    },
}

/// What a [`MediaInput::Members`] tells of the members.
struct Members {
    member_id: String,
    members: Vec<CallMember>,
    room_encrypted: bool,
}

#[derive(Deserialize)]
struct ToDeviceEvent {
    #[serde(rename = "type")]
    event_type: String,
    sender: OwnedUserId,
    #[serde(default)]
    content: Value,
}

impl Calls {
    /// Hands the media keys among `events` to the calls they are for.
    pub(crate) fn on_to_device_events(&self, events: &[ProcessedToDeviceEvent]) {
        for event in events {
            match event {
                ProcessedToDeviceEvent::Decrypted {
                    raw,
                    encryption_info,
                } => {
                    let Ok(event) = raw.deserialize_as_unchecked::<ToDeviceEvent>() else {
                        continue;
                    };
                    let Some(message) = KeyMessage::parse(&event.event_type, &event.content) else {
                        continue;
                    };
                    let Ok(room_id) = RoomId::parse(&message.room_id) else {
                        continue;
                    };
                    self.to_media_keys(
                        &room_id,
                        MediaInput::Key {
                            info: Box::new(encryption_info.clone()),
                            message,
                        },
                    );
                }
                ProcessedToDeviceEvent::PlainText(raw) => {
                    let Ok(event) = raw.deserialize_as_unchecked::<ToDeviceEvent>() else {
                        continue;
                    };
                    if MEDIA_KEY_EVENT_TYPES.contains(&event.event_type.as_str()) {
                        eprintln!(
                            "meteor: dropping a call media key {} sent unencrypted",
                            event.sender
                        );
                    }
                }
                ProcessedToDeviceEvent::UnableToDecrypt { .. }
                | ProcessedToDeviceEvent::Invalid(_) => {}
            }
        }
    }
}

/// The media keys of one call.
pub(crate) struct MediaKeys {
    pub(crate) account: Arc<Account>,
    pub(crate) session: Arc<Session>,
    /// Tells this call's keys from those of an earlier or later one.
    pub(crate) generation: u64,
    pub(crate) room_id: OwnedRoomId,
    pub(crate) own_user_id: OwnedUserId,
    pub(crate) device_id: String,
}

/// Where the keys of the call stand.
struct Keys {
    member_id: Option<String>,
    /// The members, each with the device that can be held to its membership.
    members: Vec<CallMember>,
    /// The devices that sent the encrypted memberships, by event.
    sealed: BTreeMap<OwnedEventId, String>,
    /// Unknown counts as encrypted until the members say otherwise, as with
    /// the call itself.
    encrypted: bool,
    outbound: Outbound,
    inbound: Inbound,
    /// A key handed out, to encrypt with once it had time to arrive.
    pending: Option<(Instant, MediaKey)>,
}

/// What the courier of a call's keys is told.
pub(crate) enum Order {
    /// Send `parcel` to `to`.
    Ship {
        parcel: Parcel,
        to: BTreeSet<Recipient>,
    },
    /// These are the others in the call now.
    Present(BTreeSet<Recipient>),
    /// This device is a new member, whose earlier keys nobody needs.
    Reset,
}

impl MediaKeys {
    fn own(&self) -> OwnDevice<'_> {
        OwnDevice {
            user_id: &self.own_user_id,
            device_id: &self.device_id,
        }
    }

    /// Until the call ends, which takes along whatever is still being sent.
    pub(crate) async fn run(self, inputs: mpsc::UnboundedReceiver<MediaInput>) {
        let (orders, taken) = mpsc::unbounded_channel();
        let security = self.session.security.clone();
        let room_id = self.room_id.clone();
        let device_id = self.device_id.clone();
        let send = move |shipment: Shipment| {
            let security = security.clone();
            let room_id = room_id.clone();
            let device_id = device_id.clone();
            async move { ship(&security, &room_id, &device_id, &shipment).await }
        };
        let again = NextAnswer {
            answers: self.session.net.subscribe_to_answers(),
            reachable: self.session.sync.subscribe_to_reachable(),
        };
        tokio::select! {
            () = self.keep(inputs, orders) => {}
            () = courier(taken, send, again) => {}
        }
        self.session
            .calls
            .forget_media_keys(&self.room_id, self.generation);
    }

    async fn keep(
        &self,
        mut inputs: mpsc::UnboundedReceiver<MediaInput>,
        orders: mpsc::UnboundedSender<Order>,
    ) {
        let mut keys = Keys {
            member_id: None,
            members: Vec::new(),
            sealed: BTreeMap::new(),
            encrypted: true,
            outbound: Outbound::default(),
            inbound: Inbound::default(),
            pending: None,
        };
        loop {
            let use_at = keys.pending.as_ref().map(|(at, _)| *at);
            tokio::select! {
                input = inputs.recv() => match input {
                    None => return,
                    Some(MediaInput::Members { member_id, members, encrypted, room_encrypted }) => {
                        let members = Members { member_id, members, room_encrypted };
                        self.members_changed(&mut keys, &orders, members, encrypted).await;
                    }
                    Some(MediaInput::Key { info, message }) => {
                        self.receive(&mut keys, &info, message).await;
                    }
                },
                () = until(use_at) => {
                    if let Some((_, key)) = keys.pending.take() {
                        self.tell(None, &key, false);
                    }
                }
            }
        }
    }

    async fn members_changed(
        &self,
        keys: &mut Keys,
        orders: &mpsc::UnboundedSender<Order>,
        Members {
            member_id,
            members,
            room_encrypted,
        }: Members,
        encrypted: bool,
    ) {
        keys.encrypted = encrypted;
        if !encrypted {
            return;
        }
        if keys
            .member_id
            .as_ref()
            .is_some_and(|known| *known != member_id)
        {
            // A new member, whose key nobody has.
            keys.outbound = Outbound::default();
            keys.pending = None;
            let _ = orders.send(Order::Reset);
        }
        keys.member_id = Some(member_id.clone());
        keys.members = self
            .sealed_members(&mut keys.sealed, members, room_encrypted)
            .await;
        for released in keys.inbound.members_changed(&keys.members) {
            self.tell(
                Some(released.identity.clone()),
                &released.key,
                released.unverified,
            );
        }
        let recipients = recipients(&keys.members, self.own());
        let _ = orders.send(Order::Present(recipients.clone()));
        let rollout = match keys.outbound.plan(Instant::now(), &recipients) {
            Ok(Some(rollout)) => rollout,
            Ok(None) => return,
            Err(error) => {
                eprintln!("meteor: making a media key for a call failed: {error}");
                return;
            }
        };
        let Rollout { key, to, use_after } = rollout;
        if !to.is_empty() {
            let parcel = Parcel {
                member_id,
                key: key.clone(),
            };
            let _ = orders.send(Order::Ship { parcel, to });
        }
        match use_after {
            Some(delay) if delay.is_zero() => {
                keys.pending = None;
                self.tell(None, &key, false);
            }
            Some(delay) => keys.pending = Some((Instant::now() + delay, key)),
            None => {}
        }
    }

    /// `members`, each held to the device that sent its membership if it came
    /// encrypted. `sealed` keeps those devices, which don't change.
    async fn sealed_members(
        &self,
        sealed: &mut BTreeMap<OwnedEventId, String>,
        members: Vec<CallMember>,
        room_encrypted: bool,
    ) -> Vec<CallMember> {
        sealed.retain(|event_id, _| members.iter().any(|member| member.event_id == *event_id));
        let mut held = Vec::new();
        for member in members {
            let seal = match &member.encrypted_event {
                None => MembershipSeal::in_the_clear(&member, room_encrypted),
                Some(event) => match sealed.get(&member.event_id) {
                    Some(device) => MembershipSeal::Megolm {
                        sender: member.user_id.clone(),
                        device: Some(device.clone()),
                    },
                    None => self.megolm_seal(event).await,
                },
            };
            let event_id = member.event_id.clone();
            let Some(member) = sealed_member(member, seal.clone()) else {
                continue;
            };
            if let (MembershipSeal::Megolm { .. }, Some(device)) = (&seal, &member.device_id) {
                sealed.insert(event_id, device.clone());
            }
            held.push(member);
        }
        held
    }

    async fn megolm_seal(&self, event: &str) -> MembershipSeal {
        let sender = match Raw::<EncryptedEvent>::from_json_string(event.to_owned()) {
            Ok(event) => {
                self.session
                    .security
                    .megolm_sender(&self.room_id, &event)
                    .await
            }
            Err(error) => Err(error.into()),
        };
        match sender {
            Ok((sender, device)) => MembershipSeal::Megolm {
                sender,
                device: device.map(String::from),
            },
            Err(error) => {
                eprintln!("meteor: telling who sent a call membership failed: {error}");
                MembershipSeal::Megolm {
                    sender: self.own_user_id.clone(),
                    device: None,
                }
            }
        }
    }

    async fn receive(&self, keys: &mut Keys, info: &EncryptionInfo, message: KeyMessage) {
        if !keys.encrypted {
            return;
        }
        let received = match vouched_key(&self.session.security, info, message).await {
            Ok(Some(vouched)) => vouched,
            Ok(None) => {
                eprintln!(
                    "meteor: dropping a call media key from {} that no device of theirs vouches for",
                    info.sender
                );
                return;
            }
            Err(error) => {
                eprintln!("meteor: checking the sender of a call media key failed: {error}");
                return;
            }
        };
        for changed in keys.inbound.receive(received, &keys.members) {
            let ParticipantKey {
                identity,
                key,
                unverified,
            } = changed;
            self.tell(Some(identity), &key, unverified);
        }
    }

    /// Tells Dart of a key: `identity`'s, or this device's own for `None`,
    /// and whether it came from a device nobody can vouch for.
    fn tell(&self, identity: Option<String>, key: &MediaKey, unverified: bool) {
        let data = CallMediaKeyData {
            room_id: self.room_id.to_string(),
            participant_identity: identity,
            index: key.index,
            key: key.base64().to_string(),
            unverified_device: unverified,
        };
        let calls = &self.session.calls;
        if calls.note_media_key(&self.room_id, self.generation, data.clone()) {
            self.account.emit(AccountEvent::CallMediaKey(data));
        }
    }
}

/// Sends `shipment` from `device_id`, the device of the call's member in
/// `room_id`.
async fn ship(
    security: &Security,
    room_id: &RoomId,
    device_id: &str,
    shipment: &Shipment,
) -> Result<(), CryptoError> {
    let devices: BTreeSet<DeviceOf> = shipment
        .to
        .iter()
        .map(|recipient| {
            (
                recipient.user_id.clone(),
                OwnedDeviceId::from(recipient.device_id.as_str()),
            )
        })
        .collect();
    let Parcel { member_id, key } = &shipment.parcel;
    let content = key_content(room_id, member_id, device_id, key);
    security
        .send_encrypted_to_devices(shipment.event_type, &content, &devices)
        .await?;
    Ok(())
}

/// When a send that failed for now is worth trying again.
pub(crate) trait Again {
    /// From now on: what came before doesn't count.
    fn arm(&mut self);
    /// Returns once worth trying again.
    fn wanted(&mut self) -> impl Future<Output = ()> + Send;
}

/// The next answer the server gives anyone, or the account hearing that the
/// server can be reached, as when someone asks to try again now.
struct NextAnswer {
    answers: watch::Receiver<u64>,
    reachable: watch::Receiver<u64>,
}

impl Again for NextAnswer {
    fn arm(&mut self) {
        self.answers.mark_unchanged();
        self.reachable.mark_unchanged();
    }

    async fn wanted(&mut self) {
        tokio::select! {
            changed = self.answers.changed() => if changed.is_err() {
                std::future::pending::<()>().await;
            },
            changed = self.reachable.changed() => if changed.is_err() {
                std::future::pending::<()>().await;
            },
        }
    }
}

/// Sends the keys that `orders` hand out, one message after the other, for as
/// long as there are orders, apart from the key keeping, which goes on while a
/// message is under way. A message that failed for now goes again with
/// `again`, whatever else changes, and no longer to those who left meanwhile.
pub(crate) async fn courier<S, F>(
    mut orders: mpsc::UnboundedReceiver<Order>,
    send: S,
    mut again: impl Again,
) where
    S: Fn(Shipment) -> F,
    F: Future<Output = Result<(), CryptoError>>,
{
    let mut owed = Deliveries::default();
    let mut sending: Option<(Shipment, Pin<Box<F>>)> = None;
    let mut stalled = false;
    loop {
        if sending.is_none()
            && !stalled
            && let Some(shipment) = owed.next()
        {
            let attempt = Box::pin(send(shipment.clone()));
            sending = Some((shipment, attempt));
        }
        // Orders first: whoever left meanwhile is owed nothing more.
        tokio::select! {
            biased;
            order = orders.recv() => match order {
                None => return,
                Some(Order::Ship { parcel, to }) => owed.add(&parcel, &to),
                Some(Order::Present(recipients)) => owed.retain_recipients(&recipients),
                Some(Order::Reset) => owed.clear(),
            },
            sent = attempt_of(&mut sending) => {
                let Some((shipment, _)) = sending.take() else {
                    continue;
                };
                match sent {
                    Ok(()) => owed.done(&shipment),
                    Err(error) if worth_trying_again(&error) => {
                        eprintln!("meteor: sending a call media key failed for now: {error}");
                        again.arm();
                        stalled = true;
                    }
                    Err(error) => {
                        eprintln!("meteor: sending a call media key failed: {error}");
                        owed.done(&shipment);
                    }
                }
            }
            () = wanted_again(&mut again, stalled) => stalled = false,
        }
    }
}

async fn attempt_of<F: Future + Unpin>(sending: &mut Option<(Shipment, F)>) -> F::Output {
    match sending {
        Some((_, attempt)) => attempt.await,
        None => std::future::pending().await,
    }
}

async fn wanted_again(again: &mut impl Again, stalled: bool) {
    match stalled {
        true => again.wanted().await,
        false => std::future::pending().await,
    }
}

/// Whether a send failed in a way that may not last: the connection or the
/// server, or another process having the crypto store meanwhile.
fn worth_trying_again(error: &CryptoError) -> bool {
    match error {
        CryptoError::Net(error) => error.is_transient(),
        CryptoError::Outrun => true,
        _ => false,
    }
}

/// The key of `message`, which Olm decrypted with `info`, as from the
/// device that sent it: one keys may come from, and the one the message
/// names, if it names one. `None` for a message nobody can be held to.
pub(crate) async fn vouched_key(
    security: &Security,
    info: &EncryptionInfo,
    message: KeyMessage,
) -> Result<Option<ReceivedKey>, CryptoError> {
    let claimed = message.claimed_device_id.as_deref().map(<&DeviceId>::from);
    let Some((device_id, trust)) = security.trusted_sender(info, claimed).await? else {
        return Ok(None);
    };
    if !message.is_from(device_id.as_str()) {
        return Ok(None);
    }
    Ok(Some(ReceivedKey {
        sender: KeySender {
            user_id: info.sender.clone(),
            device_id: device_id.to_string(),
        },
        member_id: message.member_id,
        key: message.key,
        unverified: trust == KeyTrust::Unverified,
    }))
}

/// Returns at `at`, or never without it.
async fn until(at: Option<Instant>) {
    match at {
        Some(at) => sleep_until(at).await,
        None => std::future::pending().await,
    }
}

#[cfg(test)]
#[path = "calls_media_tests.rs"]
mod tests;
