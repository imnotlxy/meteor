//! What several domains name a room, a user or an event by.

use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomArgs {
    pub room_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct UserArgs {
    pub user_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomUserArgs {
    pub room_id: String,
    pub user_id: String,
}

/// An event of a room, as the commands name one that take no timeline.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomEventArgs {
    pub room_id: String,
    pub event_id: String,
}
