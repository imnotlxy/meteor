use crate::Dart;
use serde::Serialize;

/// A user returned by the direct-chat user search.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "DirectChatUserEntry")]
pub struct DirectChatUserData {
    pub display_name: String,
    pub mxid: String,
    pub avatar_url: Option<String>,
}
