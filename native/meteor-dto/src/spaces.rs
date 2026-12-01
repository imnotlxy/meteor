use crate::Dart;
use serde::{Deserialize, Serialize};

/// A space or a room inside a space, as listed by the space service or the
/// `/hierarchy` endpoint.
#[derive(Serialize, Debug, Clone, PartialEq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct SpaceRoomData {
    pub room_id: String,
    pub name: String,
    pub canonical_alias: Option<String>,
    pub topic: Option<String>,
    pub avatar_url: Option<String>,
    #[dart(default = "false")]
    pub is_space: bool,
    #[dart(default = "0")]
    pub joined_members_count: u64,
    /// Number of `m.space.child` entries, only meaningful for spaces.
    #[dart(default = "0")]
    pub children_count: u64,
    #[dart(default = "SpaceRoomMembership.none")]
    pub membership: SpaceRoomMembershipData,
    #[dart(default = "SpaceJoinRule.unknown")]
    pub join_rule: SpaceJoinRuleData,
    /// How the current user can become a member when not joined yet.
    #[dart(default = "SpaceJoinAction.join")]
    pub join_action: SpaceJoinActionData,
    #[dart(default = "false")]
    pub suggested: bool,
    /// Servers to route the join through, taken from the parent's `m.space.child`.
    #[dart(default = "const []")]
    pub via: Vec<String>,
}

#[derive(Serialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum SpaceRoomMembershipData {
    Joined,
    Invited,
    Knocked,
    Left,
    Banned,
    /// The room is unknown to this client.
    None,
}

#[derive(Serialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum SpaceJoinRuleData {
    Public,
    Invite,
    Knock,
    Restricted,
    KnockRestricted,
    Private,
    Unknown,
}

/// How the current user can enter a room they are not a member of yet.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum SpaceJoinActionData {
    Join,
    Knock,
    /// Try joining (the user may satisfy the restriction) and knock otherwise.
    JoinOrKnock,
    /// Only an invite lets the user in.
    Unavailable,
}

/// Snapshot of an opened space room list, pushed on every change.
#[derive(Serialize, Debug, Clone, PartialEq, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "SpaceRoomListSnapshot")]
pub struct SpaceRoomListData {
    pub space_id: String,
    pub space: Option<SpaceRoomData>,
    #[dart(default = "const []")]
    pub rooms: Vec<SpaceRoomData>,
    #[dart(default = "false")]
    pub is_loading: bool,
    #[dart(default = "false")]
    pub end_reached: bool,
    /// Whether the user may add rooms to the space.
    #[dart(default = "false")]
    pub can_manage_children: bool,
}

/// What adding rooms to a space did. Each room is added on its own, so some
/// may be listed while others failed; the error is that of the first failure.
#[derive(Serialize, Debug, Clone, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(name = "AddRoomsToSpaceResult", external = "models/space.dart")]
pub struct AddRoomsToSpaceData {
    pub added_room_ids: Vec<String>,
    pub failed_room_ids: Vec<String>,
    pub error_code: Option<crate::error::ErrorCode>,
    pub error_details: Option<String>,
}

/// A joined room that would be left together with a space.
#[derive(Serialize, Debug, Clone, Dart)]
#[serde(rename_all = "camelCase")]
pub struct LeaveSpaceRoomData {
    pub room: SpaceRoomData,
    /// Leaving would leave the room without any joined administrator.
    pub is_last_owner: bool,
}

#[derive(Serialize, Debug, Clone, Copy, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum JoinSpaceRoomOutcomeData {
    Joined,
    Knocked,
}
