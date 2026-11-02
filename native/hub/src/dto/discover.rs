use serde::Serialize;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoverRoomData {
    pub room_id: String,
    pub name: String,
    pub alias: String,
    pub avatar_url: Option<String>,
    pub is_space: bool,
    pub is_joined: bool,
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
