use super::{
    JoinSpaceRoomOutcomeData, SpaceJoinActionData, SpaceJoinRuleData, SpaceRoomMembershipData,
};
use serde::Serialize;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoverRoomData {
    pub room_id: String,
    pub name: String,
    pub alias: String,
    pub avatar_url: Option<String>,
    pub is_space: bool,
    /// The user's own membership, as far as this client knows it.
    pub membership: SpaceRoomMembershipData,
    /// `Unknown` for an address that could not be previewed.
    pub join_rule: SpaceJoinRuleData,
    pub join_action: SpaceJoinActionData,
    /// Servers to join through besides the one in the room ID or alias: the
    /// directory that listed the room, or those a link named. A room ID
    /// without a server, or one whose server left the room, needs them.
    pub via: Vec<String>,
}

/// What a link to a room or one of its events is built from: the alias to
/// prefer for links to the room, and the servers that can route its ID.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RoomPermalinkData {
    pub room_id: String,
    pub alias: Option<String>,
    pub via: Vec<String>,
}

/// Where asking to join a room left the user.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct KnockOutcomeData {
    pub room_id: String,
    pub outcome: JoinSpaceRoomOutcomeData,
}
