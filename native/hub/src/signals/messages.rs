use super::*;

#[derive(Deserialize, DartSignal)]
pub struct RequestChatMessages {
    pub room_id: String,
}

#[derive(Serialize, RustSignal)]
pub struct ChatMessagesResponse {
    pub room_id: String,
    pub messages: Vec<ChatMessageData>,
    pub current_user_id: String,
    pub current_user_name: String,
    pub typing_users: Vec<String>,
}

#[derive(Serialize, SignalPiece)]
pub struct ChatMessageData {
    pub id: String,
    pub sender_id: String,
    pub sender_name: String,
    pub body: String,
    pub timestamp_millis: i64,
    pub is_me: bool,
}

#[derive(Deserialize, DartSignal)]
pub struct SendChatMessage {
    pub room_id: String,
    pub body: String,
}

#[derive(Serialize, RustSignal)]
pub struct ChatMessageSent {
    pub room_id: String,
    pub message: ChatMessageData,
}
