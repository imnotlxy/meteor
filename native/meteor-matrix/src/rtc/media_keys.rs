//! The media keys of an encrypted call (MSC4143 `m.per_member`): each member
//! encrypts its media under a key of its own and hands it to the others over
//! Olm to-device messages, which name the room, the member and an index
//! from 0 to 255 under which the others keep the key.
//!
//! Only what can be worked out without I/O is here: the messages, who a key
//! is for, which keys to hand out to whom as members come and go, and which
//! received key belongs to which member. Sending and the checks of who sent a
//! key are in `ops::calls_media`.
//!
//! The reference implementation's to-device messages differ from MSC4143:
//! they are `io.element.call.encryption_keys`, and repeat the key as `keys`
//! and the member as `member.id` with `member.claimed_device_id`. Keys go out
//! as both event types, and either is read.

use super::members::{CallMember, MembershipKind};
use super::own::OwnDevice;
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedUserId, RoomId,
    serde::{Base64, base64::Standard},
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
    time::Duration,
};
use tokio::time::Instant;
use zeroize::Zeroizing;

/// The to-device event of MSC4143.
pub const RTC_ENCRYPTION_KEY: &str = "m.rtc.encryption_key";
/// The to-device event the reference implementation sends and reads.
pub const ELEMENT_ENCRYPTION_KEYS: &str = "io.element.call.encryption_keys";
/// Every media key goes out as each of these.
pub const MEDIA_KEY_EVENT_TYPES: [&str; 2] = [RTC_ENCRYPTION_KEY, ELEMENT_ENCRYPTION_KEYS];

/// MSC4143 asks for keys of at least 32 bytes, which LiveKit derives the
/// frame key from with HKDF.
pub const MEDIA_KEY_LENGTH: usize = 32;

/// How long a new key is handed out before this device encrypts with it, so
/// that it reaches the others first: the `useKeyDelay` the reference
/// implementation's `RTCEncryptionManager.join` defaults to, which Element
/// Call keeps. MSC4143 recommends 5 seconds, which only that class's field
/// initializer still has.
pub const USE_KEY_DELAY: Duration = Duration::from_millis(1000);

/// A key younger than this is handed to newcomers rather than replaced, to
/// save rotations when several join in a row: `keyRotationGracePeriodMs` of
/// the same class.
pub const ROTATION_GRACE: Duration = Duration::from_secs(10);

/// A media key under its index. The bytes stay out of `Debug`, and are wiped
/// once dropped.
#[derive(Clone, PartialEq, Eq)]
pub struct MediaKey {
    pub index: u8,
    pub bytes: Zeroizing<Vec<u8>>,
}

impl fmt::Debug for MediaKey {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("MediaKey")
            .field("index", &self.index)
            .finish_non_exhaustive()
    }
}

impl MediaKey {
    /// A new random key.
    pub fn generate(index: u8) -> Result<Self, getrandom::Error> {
        let mut bytes = Zeroizing::new(vec![0; MEDIA_KEY_LENGTH]);
        getrandom::fill(&mut bytes)?;
        Ok(Self { index, bytes })
    }

    /// Padded standard base64, as the reference implementation writes it.
    pub fn base64(&self) -> Zeroizing<String> {
        let mut encoded = Zeroizing::new(Base64::<Standard>::new(self.bytes.to_vec()).encode());
        while !encoded.len().is_multiple_of(4) {
            encoded.push('=');
        }
        encoded
    }

    fn parse(value: &Value) -> Option<Self> {
        let object = value.as_object()?;
        let index = u8::try_from(object.get("index")?.as_u64()?).ok()?;
        let encoded = object.get("key")?.as_str()?;
        let bytes = Base64::<Standard>::parse(encoded).ok()?.into_inner();
        if bytes.is_empty() {
            return None;
        }
        Some(Self {
            index,
            bytes: Zeroizing::new(bytes),
        })
    }
}

/// The content of the to-device messages that hand `key` of the member
/// `member_id` on `device_id` to the others in the call of `room_id`.
pub fn key_content(room_id: &RoomId, member_id: &str, device_id: &str, key: &MediaKey) -> Value {
    let media_key = json!({ "index": key.index, "key": key.base64().as_str() });
    json!({
        "room_id": room_id,
        "member_id": member_id,
        "media_key": media_key,
        "keys": media_key,
        "member": { "id": member_id, "claimed_device_id": device_id },
    })
}

/// A media key as a to-device message carries it, before anything is known
/// of who sent it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KeyMessage {
    pub room_id: String,
    /// The membership the key is for. A key that names none could be taken
    /// for any membership of its device, a later one included, so it counts
    /// for nothing.
    pub member_id: String,
    /// The device the message says it is from, which only counts once Olm
    /// confirmed it.
    pub claimed_device_id: Option<String>,
    pub key: MediaKey,
}

impl KeyMessage {
    /// `None` for what is no media key message.
    pub fn parse(event_type: &str, content: &Value) -> Option<Self> {
        if !MEDIA_KEY_EVENT_TYPES.contains(&event_type) {
            return None;
        }
        let room_id = content.get("room_id")?.as_str()?.to_owned();
        let key = content
            .get("media_key")
            .and_then(MediaKey::parse)
            .or_else(|| content.get("keys").and_then(MediaKey::parse))?;
        let member = content.get("member");
        let member_id = content
            .get("member_id")
            .or_else(|| member.and_then(|member| member.get("id")))?
            .as_str()?
            .to_owned();
        let claimed_device_id = match member.and_then(|member| member.get("claimed_device_id")) {
            None => None,
            Some(id) => Some(id.as_str()?.to_owned()),
        };
        Some(Self {
            room_id,
            member_id,
            claimed_device_id,
            key,
        })
    }

    /// Whether the message is from `device_id` as far as it says, which a
    /// sender that Olm vouches for may not contradict.
    pub fn is_from(&self, device_id: &str) -> bool {
        self.claimed_device_id
            .as_deref()
            .is_none_or(|claimed| claimed == device_id)
    }
}

/// What vouches for the device a membership names.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MembershipSeal {
    /// The membership came in the clear, as `call.member` state events do,
    /// and sticky ones in a room without encryption: nothing but its sender's
    /// word ties it to a device, so only a device that user's own device list
    /// has, and that the user may be trusted with keys from, can stand for
    /// it, which the sending and the checks of a sender see to.
    Plain,
    /// A sticky membership that came in the clear in an encrypted room, where
    /// every client sends them encrypted: only a server could have made it
    /// up, so it counts for nothing.
    Unsealed,
    /// The membership came Megolm-encrypted, and its session is `sender`'s
    /// on `device`, if the machine can tell whose.
    Megolm {
        sender: OwnedUserId,
        device: Option<String>,
    },
}

impl MembershipSeal {
    /// The seal of `member`, which came in the clear, in a room that is
    /// `room_encrypted` or not.
    pub fn in_the_clear(member: &CallMember, room_encrypted: bool) -> Self {
        match (member.kind, room_encrypted) {
            (MembershipKind::Sticky, true) => Self::Unsealed,
            _ => Self::Plain,
        }
    }
}

/// `member` as far as keys go: one that came encrypted counts for the device
/// that sent it, which it may leave unnamed but not contradict, and not at all
/// without one.
pub fn sealed_member(mut member: CallMember, seal: MembershipSeal) -> Option<CallMember> {
    match seal {
        MembershipSeal::Plain => Some(member),
        MembershipSeal::Unsealed => None,
        MembershipSeal::Megolm { sender, device } => {
            let device = device?;
            if sender != member.user_id
                || member
                    .device_id
                    .as_ref()
                    .is_some_and(|named| *named != device)
            {
                return None;
            }
            member.device_id = Some(device);
            Some(member)
        }
    }
}

/// A device in the call that a key went to or came from.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Recipient {
    pub user_id: OwnedUserId,
    pub device_id: String,
    pub member_id: String,
    /// When a state membership began, which tells a device that joined again
    /// from one that stayed. A sticky one gets a new member ID instead.
    pub since: Option<MilliSecondsSinceUnixEpoch>,
}

impl Recipient {
    fn same_device(&self, other: &Self) -> bool {
        self.user_id == other.user_id && self.device_id == other.device_id
    }
}

/// The members a key has to reach: everyone in the call but this device,
/// and those that name no device, which nothing can be sent to.
pub fn recipients(members: &[CallMember], own: OwnDevice<'_>) -> BTreeSet<Recipient> {
    members
        .iter()
        .filter_map(|member| {
            let device_id = member.device_id.clone()?;
            if member.user_id == own.user_id && device_id == own.device_id {
                return None;
            }
            Some(Recipient {
                user_id: member.user_id.clone(),
                device_id,
                member_id: member.member_id.clone(),
                since: (member.kind == MembershipKind::State).then_some(member.joined_at),
            })
        })
        .collect()
}

/// This device's current key and who has it: everyone it was handed to
/// counts, from the moment it is handed out and whether or not it arrives,
/// as someone it may have reached who leaves makes for a new key.
struct OwnKey {
    key: MediaKey,
    created: Instant,
    shared_with: BTreeSet<Recipient>,
}

/// What to do about the members of the call: hand `key` to `to`, and
/// encrypt with it after `use_after`, unless it is the key already in use.
#[derive(Debug, PartialEq, Eq)]
pub struct Rollout {
    pub key: MediaKey,
    pub to: BTreeSet<Recipient>,
    pub use_after: Option<Duration>,
}

/// The keys this device encrypts with, as the reference implementation's
/// `RTCEncryptionManager` hands them out: the first one at once, to all; to
/// newcomers the current one while it is young, else a new one to all; and a
/// new one to all once anyone it went to has left, so that they can't follow
/// the call any more.
#[derive(Default)]
pub struct Outbound {
    current: Option<OwnKey>,
}

impl Outbound {
    /// What the call's members being `recipients` at `now` calls for.
    pub fn plan(
        &mut self,
        now: Instant,
        recipients: &BTreeSet<Recipient>,
    ) -> Result<Option<Rollout>, getrandom::Error> {
        let Some(current) = &mut self.current else {
            let key = MediaKey::generate(0)?;
            self.current = Some(OwnKey {
                key: key.clone(),
                created: now,
                shared_with: recipients.clone(),
            });
            return Ok(Some(Rollout {
                key,
                to: recipients.clone(),
                use_after: Some(Duration::ZERO),
            }));
        };
        // A device that joined again may have lost the key.
        current.shared_with.retain(|shared| {
            !recipients
                .iter()
                .any(|recipient| recipient.same_device(shared) && recipient != shared)
        });
        let anyone_left = current
            .shared_with
            .iter()
            .any(|shared| !recipients.contains(shared));
        let joined: BTreeSet<Recipient> = recipients
            .difference(&current.shared_with)
            .cloned()
            .collect();
        let young = now.saturating_duration_since(current.created) < ROTATION_GRACE;
        if !anyone_left && joined.is_empty() {
            return Ok(None);
        }
        if !anyone_left && young {
            current.shared_with.extend(joined.iter().cloned());
            return Ok(Some(Rollout {
                key: current.key.clone(),
                to: joined,
                use_after: None,
            }));
        }
        let key = MediaKey::generate(current.key.index.wrapping_add(1))?;
        self.current = Some(OwnKey {
            key: key.clone(),
            created: now,
            shared_with: recipients.clone(),
        });
        Ok(Some(Rollout {
            key,
            to: recipients.clone(),
            use_after: Some(USE_KEY_DELAY),
        }))
    }
}

/// Who sent a key, as Olm vouches for it.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct KeySender {
    pub user_id: OwnedUserId,
    pub device_id: String,
}

/// A key from a device trusted with keys, for the call of this device's room.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReceivedKey {
    pub sender: KeySender,
    pub member_id: String,
    pub key: MediaKey,
    /// The sender's device is trusted only as one of a user without a
    /// cross-signing identity.
    pub unverified: bool,
}

/// A key for the LiveKit participant `identity` to decrypt with.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParticipantKey {
    pub identity: String,
    pub key: MediaKey,
    /// The key came from a device nobody can vouch for, as that of a user
    /// without a cross-signing identity.
    pub unverified: bool,
}

/// The keys of the others: each goes to the member whose membership its
/// sender sent from the same device, under the member ID the key names, and
/// from there to the member's LiveKit identities. Keys that
/// arrive before the membership wait for it, the latest one of each index of
/// the last member ID each device named.
#[derive(Default)]
pub struct Inbound {
    waiting: BTreeMap<KeySender, (String, BTreeMap<u8, Held>)>,
    known: BTreeMap<(String, u8), Held>,
}

/// A key, and whether it came from an unverified device.
type Held = (MediaKey, bool);

impl Inbound {
    /// Takes in a key and returns what changed for whom.
    pub fn receive(
        &mut self,
        received: ReceivedKey,
        members: &[CallMember],
    ) -> Vec<ParticipantKey> {
        let Some(member) = member_of(members, &received.sender, &received.member_id) else {
            let waiting = self.waiting.entry(received.sender).or_default();
            if waiting.0 != received.member_id {
                *waiting = (received.member_id, BTreeMap::new());
            }
            waiting
                .1
                .insert(received.key.index, (received.key, received.unverified));
            return Vec::new();
        };
        self.know(member, received.key, received.unverified)
    }

    /// The members are now `members`: keys waiting for them apply.
    pub fn members_changed(&mut self, members: &[CallMember]) -> Vec<ParticipantKey> {
        let mut changed = Vec::new();
        let waiting = std::mem::take(&mut self.waiting);
        for (sender, (member_id, keys)) in waiting {
            match member_of(members, &sender, &member_id) {
                Some(member) => {
                    for (key, unverified) in keys.into_values() {
                        changed.extend(self.know(member, key, unverified));
                    }
                }
                None => {
                    self.waiting.insert(sender, (member_id, keys));
                }
            }
        }
        changed
    }

    /// Every key known, for whoever comes to use them late.
    pub fn known(&self) -> impl Iterator<Item = ParticipantKey> + '_ {
        self.known
            .iter()
            .map(|((identity, _), (key, unverified))| ParticipantKey {
                identity: identity.clone(),
                key: key.clone(),
                unverified: *unverified,
            })
    }

    fn know(
        &mut self,
        member: &CallMember,
        key: MediaKey,
        unverified: bool,
    ) -> Vec<ParticipantKey> {
        let mut changed = Vec::new();
        let known = (key, unverified);
        for identity in &member.livekit_identities {
            let slot = (identity.clone(), known.0.index);
            if self.known.get(&slot) == Some(&known) {
                continue;
            }
            self.known.insert(slot, known.clone());
            changed.push(ParticipantKey {
                identity: identity.clone(),
                key: known.0.clone(),
                unverified,
            });
        }
        changed
    }
}

fn member_of<'a>(
    members: &'a [CallMember],
    sender: &KeySender,
    member_id: &str,
) -> Option<&'a CallMember> {
    members.iter().find(|member| {
        member.user_id == sender.user_id
            && member.device_id.as_deref() == Some(sender.device_id.as_str())
            && member.member_id == member_id
    })
}

/// This device's key for the membership `member_id`, as it goes out.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Parcel {
    pub member_id: String,
    pub key: MediaKey,
}

/// One message to send: `parcel` as `event_type`, to the devices of `to`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Shipment {
    pub parcel: Parcel,
    pub event_type: &'static str,
    pub to: BTreeSet<Recipient>,
}

/// The key messages owed to the others, each kind to each recipient, in the
/// order they were handed out, until sent or no longer wanted.
#[derive(Default)]
pub struct Deliveries {
    owed: Vec<(Recipient, Parcel, &'static str)>,
}

impl Deliveries {
    /// `parcel` is owed to `to`, as every kind of key message. It replaces
    /// what is still owed of an earlier key under the same index.
    pub fn add(&mut self, parcel: &Parcel, to: &BTreeSet<Recipient>) {
        self.owed.retain(|(recipient, owed, _)| {
            !(to.contains(recipient)
                && owed.member_id == parcel.member_id
                && owed.key.index == parcel.key.index)
        });
        for event_type in MEDIA_KEY_EVENT_TYPES {
            for recipient in to {
                self.owed
                    .push((recipient.clone(), parcel.clone(), event_type));
            }
        }
    }

    /// Only `recipients` are in the call now: nothing is owed to the others.
    pub fn retain_recipients(&mut self, recipients: &BTreeSet<Recipient>) {
        self.owed
            .retain(|(recipient, _, _)| recipients.contains(recipient));
    }

    /// This device is a new member, whose earlier keys nobody needs.
    pub fn clear(&mut self) {
        self.owed.clear();
    }

    /// The first message owed, to all who are owed it.
    pub fn next(&self) -> Option<Shipment> {
        let (_, parcel, event_type) = self.owed.first()?;
        let to = self
            .owed
            .iter()
            .filter(|(_, owed, kind)| owed == parcel && kind == event_type)
            .map(|(recipient, _, _)| recipient.clone())
            .collect();
        Some(Shipment {
            parcel: parcel.clone(),
            event_type,
            to,
        })
    }

    /// `shipment` went out, or is not to go out ever.
    pub fn done(&mut self, shipment: &Shipment) {
        self.owed.retain(|(recipient, parcel, event_type)| {
            !(*parcel == shipment.parcel
                && *event_type == shipment.event_type
                && shipment.to.contains(recipient))
        });
    }
}

#[cfg(test)]
#[path = "media_keys_tests.rs"]
mod tests;
