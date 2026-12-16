use super::{IncomingCallKindData, MessagePreviewData, UserVerificationStatusData};
use crate::Dart;
use serde::{Deserialize, Serialize};

/// A room just created. Creating it inside a space also links it from the
/// space; that can fail after the room exists, which must not read as if no
/// room had been created.
#[derive(Debug, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct CreatedRoomData {
    pub room_id: String,
    #[dart(default = "true")]
    pub added_to_space: bool,
}

/// The room list has a new revision, which the app reads from the room list
/// snapshot: the event carries no rows.
#[derive(Serialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RoomListChangedData {
    pub revision: u64,
    /// Whether the listener is to take the list as new, every room of it, as
    /// it may have missed what came before.
    pub whole_list: bool,
}

/// The one other person of a chat that `m.direct` has with them alone.
#[derive(Serialize, Clone, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct DirectPartnerData {
    pub user_id: String,
    /// Whether they are in the chat or invited to it. Once they left, nobody
    /// reads what is written there, and messaging them takes another chat.
    pub is_present: bool,
}

/// A summary of a Matrix room's current state.
///
/// Contains information needed to display the room in a list, such as
/// name, avatar, last message, unread counts, and the direct chat partner.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(root, copy_with)]
pub struct RoomSummaryData {
    pub id: String,
    pub name: String,
    pub avatar_url: Option<String>,
    #[dart(default = "false")]
    pub is_invited: bool,
    #[dart(default = "false")]
    pub is_encrypted: bool,
    /// Whether [`Self::is_encrypted`] was proven either way. Right after
    /// joining, or rejoining a room that may have turned encrypted meanwhile,
    /// it is not, and what would reveal a room's content to the homeserver
    /// must wait until it is.
    #[dart(default = "true")]
    pub is_encryption_known: bool,
    #[dart(default = "false")]
    pub is_pinned: bool,
    /// Whether the room carries `m.lowpriority`. A room can carry it along
    /// with `m.favourite` when another client put both, or when a write of
    /// [`RoomPriorityData`] stopped half way; it then counts as a favourite.
    #[dart(default = "false")]
    pub is_low_priority: bool,
    /// The `order` of the room's `m.favourite` tag, if it has one.
    pub favourite_order: Option<f64>,
    /// The custom folders the room is in: its `u.*` tags without the prefix.
    #[dart(default = "const []")]
    pub folders: Vec<String>,
    #[dart(default = "false")]
    pub is_direct: bool,
    #[dart(default = "false")]
    pub is_space: bool,
    #[dart(default = "0")]
    pub active_members_count: u32,
    /// Shown under a group chat's name; unlike the active count, it leaves
    /// out invited users.
    #[dart(default = "0")]
    pub joined_members_count: u32,
    pub last_message: Option<RoomMessageBriefData>,
    #[dart(default = "0")]
    pub unread_count: u32,
    #[dart(default = "0")]
    pub unread_mentions_count: u32,
    /// The user's own `m.marked_unread` flag, kept apart from the counts so a
    /// room marked for later never pretends to hold unread messages.
    #[dart(default = "false")]
    pub is_marked_unread: bool,
    /// The other member of a direct chat, whose presence the room list shows.
    pub direct_user_id: Option<String>,
    /// Set only while the room is a chat with one person. [`Self::direct_user_id`]
    /// names somebody in any room marked as direct, whoever else is in it.
    pub direct_partner: Option<DirectPartnerData>,
    /// The canonical alias first, then the alternative ones.
    #[dart(default = "const []")]
    pub aliases: Vec<String>,
    /// Display names of the members the server picked to describe the room.
    #[dart(default = "const []")]
    pub hero_names: Vec<String>,
    /// One-line preview of the unsent draft in the room's main timeline.
    pub draft_preview: Option<String>,
    /// The mode in effect: the room's own push rule, else the account default.
    #[dart(default = "RoomNotificationMode.allMessages")]
    pub notification_mode: RoomNotificationModeData,
    /// Who sent a pending invite, so declining can block them.
    pub inviter: Option<InviterData>,
    /// The room that replaced this one through an upgrade.
    pub successor: Option<RoomSuccessorData>,
    /// The room this one replaced through an upgrade.
    pub predecessor: Option<RoomPredecessorData>,
    /// Whether the user has moved on to the successor, which then stands in
    /// for this room in the room list.
    #[dart(default = "false")]
    pub is_outdated_version: bool,
    /// MSC4278: whether the timeline shows others' images and videos here
    /// before the user asks for each of them.
    #[dart(default = "true")]
    pub shows_media_previews: bool,
    /// Whether the user's power level lets them send messages; false for an
    /// invite.
    #[dart(default = "true")]
    pub can_send_messages: bool,
}

/// A favourite room's new place in the favourites, written to the `order`
/// of its `m.favourite` tag.
#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FavouriteOrderData {
    pub room_id: String,
    pub order: f64,
}

/// Where a room is sorted in the room list, written as its `m.favourite`
/// and `m.lowpriority` tags, of which a room has at most one.
#[derive(Deserialize, Clone, Copy, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum RoomPriorityData {
    Favourite,
    Normal,
    LowPriority,
}

/// What is left of a folder rename that stopped part way: the name it was
/// heading for and the rooms it did not get to add or remove.
#[derive(Serialize, Debug, Clone, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct InterruptedRoomFolderSaveData {
    pub name: String,
    #[dart(default = "const []")]
    pub added_room_ids: Vec<String>,
    #[dart(default = "const []")]
    pub removed_room_ids: Vec<String>,
}

/// The room that replaced an upgraded one.
#[derive(Serialize, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(equality)]
pub struct RoomSuccessorData {
    pub room_id: String,
}

/// The room an upgraded room replaced, whose history stays there.
#[derive(Serialize, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(equality)]
pub struct RoomPredecessorData {
    pub room_id: String,
    /// Servers to reach the old room through; since room version 12 its ID
    /// names none.
    #[dart(default = "const []")]
    pub via: Vec<String>,
}

/// The user who sent a pending invite.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct InviterData {
    pub user_id: String,
    /// Falls back to the user ID when the inviter's member event is unknown.
    pub display_name: String,
    pub avatar_url: Option<String>,
}

/// Per-room notification mode, stored as the account's Matrix push rules.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum RoomNotificationModeData {
    AllMessages,
    MentionsOnly,
    Mute,
}

/// A brief summary of a message in a room.
#[derive(Clone, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomMessageBriefData {
    /// Absent for local echoes and invites. With the timestamp it identifies
    /// the message across re-emissions, unlike the preview, which Dart words
    /// in the current language.
    pub event_id: Option<String>,
    pub preview: MessagePreviewData,
    #[dart(name = "timestamp", reads_as = "DateTime")]
    pub timestamp_millis: i64,
    pub sender_id: String,
    pub sender_name: String,
    pub sender_avatar_url: Option<String>,
    #[dart(default = "false")]
    pub is_own_message: bool,
    #[dart(default = "false")]
    pub is_system: bool,
    /// Whether this event itself highlights the current user per their push
    /// rules, unlike the room's cumulative unread mention count.
    #[dart(default = "false")]
    pub is_mention: bool,
    /// The latest event was an edit whose original is not loaded: the
    /// event id is the original's but the timestamp is the edit's, so this is
    /// no new message.
    #[dart(default = "false")]
    pub is_replacement: bool,
    /// Undecryptable so far, with the key likely on its way: the row counts
    /// the message already, and what it says is yet to be settled.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    #[dart(default = "false", lenient)]
    pub awaits_key: bool,
    /// How the call the message tells of rang for the user when the row was
    /// made, which the incoming call alerts tell of in its place.
    #[serde(skip_serializing_if = "Option::is_none")]
    #[dart(lenient)]
    pub ringing: Option<IncomingCallKindData>,
    /// Under a reaction, the room's latest message, which the reaction shows
    /// in place of: it keeps the row's place in the list, and is what
    /// notifications go by.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub covered: Option<Box<RoomMessageBriefData>>,
}

impl RoomMessageBriefData {
    /// The room's latest message, which a reaction is not.
    pub fn latest_message(&self) -> Option<&Self> {
        match self.preview {
            MessagePreviewData::Reaction { .. } => self.covered.as_deref(),
            _ => Some(self),
        }
    }
}

/// UI-facing Matrix room member data, with what the current user's power
/// level allows doing to this member.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomMemberData {
    pub user_id: String,
    pub display_name: String,
    pub avatar_url: Option<String>,
    pub membership: RoomMemberMembershipData,
    pub role: RoomMemberRoleData,
    pub is_current_user: bool,
    /// `None` for the creators of a v12 room, who rank above every level.
    #[dart(default = "0")]
    pub power_level: Option<i64>,
    /// What the current user's power level allows doing to this member.
    #[dart(default = "false")]
    pub can_kick: bool,
    #[dart(default = "false")]
    pub can_ban: bool,
    #[dart(default = "false")]
    pub can_unban: bool,
    #[dart(default = "false")]
    pub can_change_power_level: bool,
    /// How far the user trusts this member's identity; `unknown` for the
    /// user themselves, members no longer in the room and unencrypted rooms.
    #[dart(default = "UserVerificationStatus.unknown")]
    pub verification: UserVerificationStatusData,
}

/// How a room shows one member: their room display name, or the localpart of
/// their user id when they set none, and their avatar.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RoomMemberProfileData {
    pub user_id: String,
    pub display_name: String,
    pub avatar_url: Option<String>,
}

/// Someone a search across rooms can be narrowed to. `profile_room_id`
/// names a room to look their profile up in (`room_member_profiles`), for
/// one the device has no membership of: their profile then is only their
/// user id.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct MessageSenderData {
    #[serde(flatten)]
    pub profile: RoomMemberProfileData,
    pub profile_room_id: Option<String>,
}

/// The profiles found of the users asked for. A user in neither list has no
/// member event in the room; looking up those in `failed_user_ids` failed
/// and may be retried.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomMemberProfilesData {
    pub profiles: Vec<RoomMemberProfileData>,
    #[dart(default = "const []")]
    pub failed_user_ids: Vec<String>,
}

/// A room's member list together with the room-wide limits on changing
/// members' power levels.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomMembersData {
    pub members: Vec<RoomMemberData>,
    /// Whether the current user's power level allows changing anyone's.
    #[dart(default = "false")]
    pub can_change_power_levels: bool,
    /// The highest level the current user may grant, which is their own;
    /// `None` for the creators of a v12 room, who may grant any.
    pub max_grantable_power_level: Option<i64>,
    /// The level of everyone the power levels do not list.
    #[dart(default = "0")]
    pub default_power_level: i64,
    /// Whether the current user's power level lets them notify the whole
    /// room with `@room`.
    #[dart(default = "false")]
    pub can_notify_room: bool,
}

/// Room-level metadata shown on the room details page.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomDetailsData {
    pub id: String,
    /// The name to show, computed from the members when the room has none.
    pub name: String,
    /// The room's own `m.room.name`, which is what editing the name changes.
    pub explicit_name: Option<String>,
    /// The address people share the room by, shown in place of its ID.
    pub canonical_alias: Option<String>,
    pub topic: Option<String>,
    /// The avatar to show, the other member's in a direct chat.
    pub avatar_url: Option<String>,
    /// The room's own `m.room.avatar`, which is what editing the avatar
    /// changes even in a direct chat.
    pub room_avatar_url: Option<String>,
    pub is_encrypted: bool,
    pub is_direct: bool,
    pub direct_partner: Option<DirectPartnerData>,
    pub joined_members_count: u64,
    /// The `displayname` of the current user's `m.room.member` state in this room.
    pub my_room_nickname: Option<String>,
    /// The account-wide display name, used as the fallback when no room nickname is set.
    pub my_global_display_name: Option<String>,
    #[dart(default = "RoomNotificationMode.allMessages")]
    pub notification_mode: RoomNotificationModeData,
    #[dart(default = "RoomProfilePermissions.none")]
    pub profile_permissions: RoomProfilePermissionsData,
    /// Offered when the user may upgrade the room and the server recommends
    /// a newer room version than the room's.
    pub upgrade: Option<RoomUpgradeOfferData>,
}

/// The room version a room is on and the one an upgrade would move it to.
#[derive(Serialize, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RoomUpgradeOfferData {
    pub current_version: String,
    pub target_version: String,
}

/// Which parts of the room profile the current user's power level allows
/// changing.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(constants(
    none = "RoomProfilePermissions( canEditName: false, canEditTopic: false, canEditAvatar: false)"
))]
pub struct RoomProfilePermissionsData {
    pub can_edit_name: bool,
    pub can_edit_topic: bool,
    pub can_edit_avatar: bool,
}

/// Represents a member's current membership state in the room.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub enum RoomMemberMembershipData {
    Joined,
    Invited,
    Banned,
    Left,
}

/// Represents a member's effective role derived from room power levels.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub enum RoomMemberRoleData {
    Creator,
    Administrator,
    Moderator,
    User,
}

/// Who may join a room made with `create_room`, and whether the room
/// directory lists it.
#[derive(Deserialize, Clone, Copy, Debug)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NewRoomAccessData {
    pub join_rule: super::JoinRuleData,
    pub publish_in_directory: bool,
}
