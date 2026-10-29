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
