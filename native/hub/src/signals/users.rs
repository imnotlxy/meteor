use super::{DartSignal, Deserialize, RustSignal, Serialize, SignalPiece};

#[derive(Deserialize, DartSignal)]
pub struct RequestDirectChatUsers {
    pub query: String,
}

#[derive(Serialize, RustSignal)]
pub struct DirectChatUsersResponse {
    pub query: String,
    pub users: Vec<DirectChatUserData>,
    pub is_search_result: bool,
}

#[derive(Serialize, SignalPiece)]
pub struct DirectChatUserData {
    pub display_name: String,
    pub mxid: String,
    pub avatar_url: Option<String>,
}
