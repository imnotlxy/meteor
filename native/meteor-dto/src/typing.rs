use crate::Dart;
use serde::Serialize;

/// Who is currently typing in a room, excluding the signed-in user.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct TypingUsersData {
    pub room_id: String,
    pub users: Vec<TypingUserData>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TypingUserData {
    pub user_id: String,
    pub display_name: String,
}
