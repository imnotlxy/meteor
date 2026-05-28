use super::*;

#[derive(Deserialize, DartSignal)]
pub struct RequestRoomList;

#[derive(Deserialize, DartSignal)]
pub struct RequestRoomAvatar {
    pub room_id: String,
    pub avatar_url: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Deserialize, DartSignal)]
pub struct AcceptRoomInviteRequest {
    pub room_id: String,
}

#[derive(Deserialize, DartSignal)]
pub struct RejectRoomInviteRequest {
    pub room_id: String,
}

#[derive(Deserialize, DartSignal)]
pub struct LeaveRoomRequest {
    pub room_id: String,
}

#[derive(Deserialize, DartSignal)]
pub struct SetRoomPinnedRequest {
    pub room_id: String,
    pub is_pinned: bool,
}

#[derive(Deserialize, DartSignal)]
pub struct CreateRoomRequest {
    pub name: String,
    pub topic: Option<String>,
    pub room_alias_name: Option<String>,
    pub invite_user_ids: Vec<String>,
    pub is_public: bool,
    pub is_encrypted: bool,
}

#[derive(Deserialize, DartSignal)]
pub struct CreateDirectChatRequest {
    pub user_id: String,
}

#[derive(Deserialize, DartSignal)]
pub struct InviteUserToRoomRequest {
    pub room_id: String,
    pub user_id: String,
}

#[derive(Serialize, RustSignal)]
pub struct RoomListResponse {
    pub rooms: Vec<RoomSummaryData>,
}

#[derive(Serialize, RustSignal)]
pub struct RoomAvatarResponse {
    pub room_id: String,
    pub avatar_url: String,
    pub success: bool,
    pub bytes: Option<Vec<u8>>,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct AcceptRoomInviteResponse {
    pub room_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct RejectRoomInviteResponse {
    pub room_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct LeaveRoomResponse {
    pub room_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct SetRoomPinnedResponse {
    pub room_id: String,
    pub is_pinned: bool,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct CreateRoomResponse {
    pub success: bool,
    pub room_id: Option<String>,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct CreateDirectChatResponse {
    pub user_id: String,
    pub success: bool,
    pub room_id: Option<String>,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct InviteUserToRoomResponse {
    pub room_id: String,
    pub user_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Serialize, SignalPiece)]
pub struct RoomSummaryData {
    pub id: String,
    pub name: String,
    pub avatar_url: Option<String>,
    pub is_invited: bool,
    pub is_encrypted: bool,
    pub is_pinned: bool,
    pub last_message: Option<RoomMessageBriefData>,
    pub unread_count: u32,
    pub unread_mentions_count: u32,
    pub presence_state: PresenceStateData,
}

#[derive(Serialize, SignalPiece)]
pub struct RoomMessageBriefData {
    pub content: String,
    pub timestamp_millis: i64,
    pub sender_name: String,
}

#[allow(dead_code)]
#[derive(Serialize, SignalPiece)]
pub enum PresenceStateData {
    Online,
    Offline,
    Unknown,
}
