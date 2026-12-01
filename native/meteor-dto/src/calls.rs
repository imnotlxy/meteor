use super::ErrorCode;
use crate::Dart;
use serde::{Deserialize, Serialize};

/// The call of one room as this account sees it: who is in it, whether this
/// device is, and whether it may be started or joined.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct CallSessionData {
    pub room_id: String,
    pub slot: CallSlotData,
    /// Whether the call's media is end-to-end encrypted. It is not in rooms
    /// that aren't, which the user is warned of.
    pub media_encrypted: bool,
    /// In the order they joined. This device is among them once its
    /// membership came back through sync.
    pub participants: Vec<CallParticipantData>,
    pub own: OwnCallData,
    /// Whether this device may join the call now, or start it if nobody is
    /// in it: the slot allows it and the power levels allow publishing the
    /// membership.
    pub can_join: bool,
    pub membership: CallMembershipData,
    /// `None` until the server was asked what it supports.
    pub capabilities: Option<CallCapabilitiesData>,
    /// The ring this device sent when it started the call, until someone
    /// else is in it or this device leaves.
    pub ring: Option<OutgoingRingData>,
}

/// What became of the notification this device rang the others with.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct OutgoingRingData {
    pub event_id: String,
    pub state: OutgoingRingStateData,
    /// When it stops ringing by its own lifetime.
    #[dart(name = "expiresAt", reads_as = "DateTime")]
    pub expires_at_millis: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum OutgoingRingStateData {
    Ringing,
    /// Everyone a direct chat rang declined it.
    Declined,
    /// Its lifetime ran out with nobody else in the call.
    Unanswered,
}

/// Who the power levels let write call memberships, which joining needs, in
/// the form the server takes them in (a state event until known otherwise).
/// Telling these apart tells a room an admin has yet to open for calls from
/// one whose calls the user was kept out of.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CallMembershipData {
    /// This user may.
    pub may_publish: bool,
    /// Every member may.
    pub members_may_publish: bool,
    /// This user may let every member, which `open_call_slot` does.
    pub can_open_to_members: bool,
}

/// What `open_call_slot` did.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct CallSlotOpenedData {
    /// Every member may write call memberships now. `false` when the user
    /// may open the slot but not change the power levels.
    pub members_may_publish: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub enum CallSlotStatusData {
    /// The room was never opened for calls. One that is going on anyway can
    /// still be joined.
    Absent,
    Open,
    Closed,
    /// An open slot without encryption in an encrypted room, as one left
    /// from before the room was encrypted: closed until it is opened again,
    /// which `canOpen` says the user may.
    EncryptionMissing,
    /// An open slot whose media encryption Meteor doesn't know: nobody can
    /// join from Meteor, and opening it again would overrule its choice.
    UnknownEncryption,
}

/// Whether the room is open for calls, and whether the user may open it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CallSlotData {
    pub status: CallSlotStatusData,
    /// Whether the user's power level allows opening the slot, as admins and
    /// moderators may by default.
    pub can_open: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Dart)]
#[serde(rename_all = "camelCase")]
pub enum CallIntentData {
    Audio,
    Video,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct CallParticipantData {
    pub user_id: String,
    /// Absent from memberships of clients that leave the device out.
    pub device_id: Option<String>,
    pub member_id: String,
    pub intent: Option<CallIntentData>,
    /// The identities the participant may have on the SFU, the one its
    /// transport derives first.
    pub livekit_identities: Vec<String>,
    pub is_own_device: bool,
    #[dart(name = "joinedAt", reads_as = "DateTime")]
    pub joined_at_millis: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum OwnCallStateData {
    Idle,
    Joining,
    Joined,
    Leaving,
    /// The last join failed with `errorCode`.
    Failed,
    /// The call ended without this device hanging up, as `endReason` says.
    Ended,
}

/// Why the call ended for this device.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum CallEndReasonData {
    /// The slot was closed, or counts as closed now, as after the room was
    /// encrypted.
    SlotClosed,
    /// The membership was ended by someone else: another device of the user
    /// leaving for it, or a moderator removing it.
    RemovedElsewhere,
}

/// Where this device is with the room's call.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OwnCallData {
    pub state: OwnCallStateData,
    pub intent: Option<CallIntentData>,
    /// The member this device is in the call, which its LiveKit identity is
    /// derived from.
    pub member_id: Option<String>,
    /// Why the last join failed, or why joining again after the membership was
    /// lost keeps failing.
    pub error_code: Option<ErrorCode>,
    /// Set while [state] is [OwnCallState.ended].
    pub end_reason: Option<CallEndReasonData>,
}

/// What the server offers calls. Without delayed events a member whose
/// device drops out stays in the call until its membership expires.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CallCapabilitiesData {
    pub delayed_leave: bool,
    /// The membership is a sticky event rather than a state event.
    pub sticky_membership: bool,
    /// The server names an SFU, without which no call has media.
    pub sfu: bool,
}

/// A token for the SFU of this device's membership.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct CallTokenData {
    pub url: String,
    pub jwt: String,
    /// The identity the token gives this device, which the other
    /// participants know it by.
    pub identity: String,
    pub livekit_room: String,
}

/// How an incoming call asks to be told of.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub enum IncomingCallKindData {
    /// Audibly, as in a direct chat.
    Ring,
    /// Visibly only, as in a group room.
    Notification,
}

/// A call someone started and rang this account into: its caller is in the
/// call, and none of the account's devices answered or declined it yet.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct IncomingCallData {
    pub room_id: String,
    /// The notification, which declining names.
    pub event_id: String,
    pub caller: String,
    pub kind: IncomingCallKindData,
    /// What the caller came for. Answering never turns the camera on by
    /// itself.
    pub intent: Option<CallIntentData>,
    /// When it stops ringing unless something stops it first.
    #[dart(name = "expiresAt", reads_as = "DateTime")]
    pub expires_at_millis: u64,
}

/// A key to decrypt a call participant's media with, or to encrypt this
/// device's own with. The key stays out of `Debug`.
#[derive(Clone, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(with = "CallMediaKeyText@models/call_session.dart")]
pub struct CallMediaKeyData {
    pub room_id: String,
    /// The LiveKit identity of the participant whose media the key is for,
    /// `None` for this device's own: from now on, it encrypts with it.
    pub participant_identity: Option<String>,
    /// Where the key goes in the participant's key ring, from 0 to 255.
    pub index: u8,
    /// Base64 of the raw key, which LiveKit derives the frame key from.
    pub key: String,
    /// The key came from a device nobody can vouch for: its user has no
    /// cross-signing identity. Never so for this device's own key.
    #[dart(default = "false")]
    pub unverified_device: bool,
}

impl std::fmt::Debug for CallMediaKeyData {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("CallMediaKeyData")
            .field("room_id", &self.room_id)
            .field("participant_identity", &self.participant_identity)
            .field("index", &self.index)
            .field("unverified_device", &self.unverified_device)
            .finish_non_exhaustive()
    }
}

/// One call of the call log, which holds the calls of all the account's
/// joined rooms.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CallLogEntryData {
    pub room_id: String,
    /// Where the room's timeline shows the call.
    pub event_id: String,
    pub call: super::ChatCallData,
}

/// A page of the call log, the newest call first.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct CallLogPageData {
    pub entries: Vec<CallLogEntryData>,
    /// Older calls follow the last entry.
    pub has_more: bool,
}

/// The entry a page of the call log goes on after.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CallLogPositionData {
    pub room_id: String,
    pub event_id: String,
    pub started_at_millis: u64,
}

/// The call log reads differently, or a call may have started or ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CallLogChangedData {
    /// The missed calls the user has not seen since opening the calls.
    pub unseen_missed: u64,
}
