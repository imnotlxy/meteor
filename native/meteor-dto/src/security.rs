use crate::Dart;
use crate::error::ErrorCode;
use serde::{Deserialize, Serialize};

/// Who may access a room and how its history and addresses are exposed,
/// shown on the room's security and privacy page.
#[derive(Debug, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomSecuritySettingsData {
    pub join_rule: JoinRuleData,
    /// The spaces whose members may join a `restricted` or `knockRestricted`
    /// room without an invite.
    #[dart(default = "const []")]
    pub allowed_space_ids: Vec<String>,
    /// Whether the room version allows the `restricted` join rule.
    #[dart(default = "true")]
    pub supports_restricted: bool,
    pub history_visibility: HistoryVisibilityData,
    /// `None` while neither sync nor the homeserver has confirmed it, as
    /// right after enabling encryption when sync is slow.
    pub is_encrypted: Option<bool>,
    /// `None` when the homeserver could not be asked.
    pub is_published_in_directory: Option<bool>,
    pub canonical_alias: Option<String>,
    #[dart(default = "const []")]
    pub alt_aliases: Vec<String>,
    /// The addresses the user's homeserver resolves to this room; `None`
    /// when they could not be loaded.
    #[dart(loose)]
    pub local_aliases: Option<Vec<String>>,
    /// The server part of addresses the user can add.
    pub alias_server_name: String,
    /// The joined spaces a restricted room can let in.
    #[dart(default = "const []")]
    pub joined_spaces: Vec<SpaceChoiceData>,
    pub permissions: RoomSecurityPermissionsData,
}

/// Who may join a room. [other] is a rule this client cannot set or name.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "RoomJoinRule")]
pub enum JoinRuleData {
    Invite,
    Knock,
    Public,
    Restricted,
    KnockRestricted,
    /// A rule this client does not know, which it can only show.
    Other,
}

/// Who may read the messages sent before they joined.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "RoomHistoryVisibility")]
pub enum HistoryVisibilityData {
    WorldReadable,
    Shared,
    Invited,
    Joined,
}

/// A joined space a restricted room can let in.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpaceChoiceData {
    pub room_id: String,
    pub name: String,
}

/// Which of the settings the current user's power level allows changing.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(constants(
    none = "RoomSecurityPermissions( canChangeJoinRule: false, canChangeHistoryVisibility: false, canEnableEncryption: false, canChangeMainAddress: false)"
))]
pub struct RoomSecurityPermissionsData {
    pub can_change_join_rule: bool,
    pub can_change_history_visibility: bool,
    pub can_enable_encryption: bool,
    /// Choosing the main and alternative addresses, and publishing the room
    /// in the directory, which homeservers gate on the same level. Adding and
    /// removing addresses on the homeserver is up to the homeserver itself.
    pub can_change_main_address: bool,
}

/// The outcome of adding an address to a room.
#[derive(Debug, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct AddedRoomAliasData {
    pub alias: String,
    /// `false` when the address already belongs to another room.
    pub added: bool,
    /// Why the address, though added, could not become the main address of
    /// a room that had none.
    pub main_address_error: Option<ErrorCode>,
}
