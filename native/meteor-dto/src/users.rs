use serde::Serialize;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DirectChatUserData {
    pub display_name: String,
    pub mxid: String,
    pub avatar_url: Option<String>,
}
