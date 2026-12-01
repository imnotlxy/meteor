use super::{
    JoinSpaceRoomOutcomeData, SpaceJoinActionData, SpaceJoinRuleData, SpaceRoomMembershipData,
};
use crate::ChatMessageData;
use crate::Dart;
use serde::Serialize;

/// A public room or space returned by the room directory, or the room an
/// entered address points to.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "DiscoverRoomEntry")]
pub struct DiscoverRoomData {
    pub room_id: String,
    pub name: String,
    pub alias: String,
    pub avatar_url: Option<String>,
    #[dart(default = "false")]
    pub is_space: bool,
    /// The user's own membership, as far as this client knows it.
    #[dart(default = "SpaceRoomMembership.none")]
    pub membership: SpaceRoomMembershipData,
    /// `Unknown` for an address that could not be previewed.
    #[dart(default = "SpaceJoinRule.unknown")]
    pub join_rule: SpaceJoinRuleData,
    #[dart(default = "SpaceJoinAction.join")]
    pub join_action: SpaceJoinActionData,
    /// Servers to join through besides the one in the room ID or alias: the
    /// directory that listed the room, or those a link named. A room ID
    /// without a server, or one whose server left the room, needs them.
    #[dart(default = "const []")]
    pub via: Vec<String>,
}

/// What can be seen of a room before joining it, besides what the lookup
/// of its address told.
#[derive(Serialize, Default, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomPreviewData {
    pub topic: Option<String>,
    pub joined_members: Option<u64>,
    /// The recent messages, oldest first, of a room that lets anyone read
    /// its history; `None` when it can't be read without joining.
    pub history: Option<Vec<ChatMessageData>>,
}

/// What a link to a room or one of its events is built from: the alias to
/// prefer for links to the room, and the servers that can route its ID.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "RoomPermalinkTarget")]
pub struct RoomPermalinkData {
    pub room_id: String,
    /// Preferred over [roomId] for links to the room itself.
    pub alias: Option<String>,
    /// Servers that can route [roomId] for someone not in the room yet.
    #[dart(default = "const []")]
    pub via: Vec<String>,
}

/// Where asking to join a room left the user.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct KnockOutcomeData {
    pub room_id: String,
    pub outcome: JoinSpaceRoomOutcomeData,
}
