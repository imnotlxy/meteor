//! The call slot of a room (MSC4143): the state event that opens the room
//! for calls and says how their media is encrypted.
//!
//! Rooms from before slots have none, and Element Call calls in them all the
//! same, so a call that is already going on there can be joined. Starting
//! one needs the slot, which only those whose power level allows sending it
//! can add: by default the admins and moderators.

use super::members::{CALL_APPLICATION, CALL_SLOT_ID};
use ruma::{
    UserId,
    events::{StateEventType, room::power_levels::RoomPowerLevels},
    serde::JsonObject,
};
use serde_json::{Value, json};

/// The slot state event as servers and clients send it so far.
pub const RTC_SLOT: &str = "org.matrix.msc4143.rtc.slot";
const STABLE_RTC_SLOT: &str = "m.rtc.slot";
const PER_MEMBER: &str = "org.matrix.msc4143.per_member";
const STABLE_PER_MEMBER: &str = "m.per_member";

/// Where the slot of the room's call may be, the one Element Call reads
/// first: its type and key are those of the reference implementation.
pub const SLOT_PLACES: [(&str, &str); 4] = [
    (RTC_SLOT, CALL_SLOT_ID),
    (STABLE_RTC_SLOT, CALL_SLOT_ID),
    (STABLE_RTC_SLOT, "m.call#room"),
    (RTC_SLOT, "m.call#room"),
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SlotStatus {
    /// The room has no slot for calls.
    Absent,
    Open,
    Closed,
}

/// How the slot says the media of its calls is encrypted.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SlotEncryption {
    /// The slot names no encryption: the media is not encrypted.
    None,
    /// Each member encrypts its media with keys of its own (MSC4143).
    PerMember,
    /// An encryption Meteor doesn't know, which is no reason to go without.
    Unknown,
}

/// The room's call slot.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Slot {
    pub status: SlotStatus,
    pub encryption: SlotEncryption,
}

/// What the slot lets this device do, given whether the room is encrypted
/// (MSC4143: "Relation between MatrixRTC encryption and room encryption").
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SlotAccess {
    /// No slot: a call that others hold anyway can be joined, with media
    /// encrypted as the room is.
    Absent,
    Open {
        media_encrypted: bool,
    },
    Closed,
    /// An open slot without encryption in an encrypted room, which counts as
    /// closed until it is opened again with encryption: as after the room
    /// was encrypted.
    EncryptionMissing,
    /// An open slot whose encryption Meteor doesn't know, which it must not
    /// connect to.
    UnknownEncryption,
}

impl Slot {
    /// The slot of the first of [`SLOT_PLACES`] that has a state event, given
    /// as the content of each.
    pub fn of(contents: impl IntoIterator<Item = Option<JsonObject>>) -> Self {
        let Some(content) = contents.into_iter().flatten().next() else {
            return Self {
                status: SlotStatus::Absent,
                encryption: SlotEncryption::None,
            };
        };
        let application = content
            .get("application")
            .and_then(|application| application.get("type"))
            .and_then(Value::as_str);
        let open = content.get("status").and_then(Value::as_str) == Some("open")
            && application == Some(CALL_APPLICATION);
        let encryption = match content.get("encryption") {
            None | Some(Value::Null) => SlotEncryption::None,
            Some(encryption) => match encryption.get("type").and_then(Value::as_str) {
                Some(PER_MEMBER | STABLE_PER_MEMBER) => SlotEncryption::PerMember,
                _ => SlotEncryption::Unknown,
            },
        };
        Self {
            status: match open {
                true => SlotStatus::Open,
                false => SlotStatus::Closed,
            },
            encryption,
        }
    }

    /// What the slot allows in a room that is encrypted or not. A slot with
    /// encryption in a room without stays encrypted: media is never sent in
    /// the clear but where both say so.
    pub fn access(self, room_encrypted: bool) -> SlotAccess {
        match (self.status, self.encryption) {
            (SlotStatus::Absent, _) => SlotAccess::Absent,
            (SlotStatus::Closed, _) => SlotAccess::Closed,
            (SlotStatus::Open, SlotEncryption::Unknown) => SlotAccess::UnknownEncryption,
            (SlotStatus::Open, SlotEncryption::None) if room_encrypted => {
                SlotAccess::EncryptionMissing
            }
            (SlotStatus::Open, SlotEncryption::None) => SlotAccess::Open {
                media_encrypted: false,
            },
            (SlotStatus::Open, SlotEncryption::PerMember) => SlotAccess::Open {
                media_encrypted: true,
            },
        }
    }
}

impl SlotAccess {
    /// Whether the media of the room's call is encrypted. Only a slot that
    /// allows unencrypted media, or a room without slot or encryption, says
    /// it is not.
    pub fn media_encrypted(self, room_encrypted: bool) -> bool {
        match self {
            Self::Open { media_encrypted } => media_encrypted,
            Self::Absent | Self::Closed => room_encrypted,
            Self::EncryptionMissing | Self::UnknownEncryption => true,
        }
    }

    /// Whether a call may be started or joined: in an open slot, or in a room
    /// without one where `ongoing` says that others called anyway.
    pub fn allows_joining(self, ongoing: bool) -> bool {
        match self {
            Self::Open { .. } => true,
            Self::Absent => ongoing,
            Self::Closed | Self::EncryptionMissing | Self::UnknownEncryption => false,
        }
    }

    /// Whether members are in the call at all: not in a slot that is closed
    /// or counts as closed, so that they don't come back when it opens.
    pub fn holds_members(self) -> bool {
        matches!(self, Self::Open { .. } | Self::Absent)
    }

    /// Whether opening the slot as Meteor does would change it: not for an
    /// open one, nor for one encrypted in a way Meteor doesn't know.
    pub fn may_be_opened(self) -> bool {
        matches!(self, Self::Absent | Self::Closed | Self::EncryptionMissing)
    }
}

/// The content of an open slot for calls, asking for encrypted media in an
/// encrypted room, and for none in any other (MSC4143).
pub fn open_slot_content(room_encrypted: bool) -> Value {
    let mut content = json!({
        "status": "open",
        "application": { "type": CALL_APPLICATION },
    });
    if room_encrypted {
        content["encryption"] = json!({ "type": PER_MEMBER });
    }
    content
}

/// Whether `user_id` may open the room's slot for calls.
pub fn may_open_slot(power_levels: &RoomPowerLevels, user_id: &UserId) -> bool {
    power_levels.user_can_send_state(user_id, StateEventType::from(RTC_SLOT))
}

#[cfg(test)]
#[path = "slot_tests.rs"]
mod tests;
