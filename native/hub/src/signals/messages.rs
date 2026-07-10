use super::{DartSignal, Deserialize, RustSignal, RustSignalBinary, Serialize, SignalPiece};

#[derive(Deserialize, DartSignal)]
pub struct RequestChatMessages {
    pub room_id: String,
}

#[derive(Deserialize, DartSignal)]
pub struct MarkRoomAsRead {
    pub room_id: String,
}

#[derive(Deserialize, DartSignal)]
pub struct LoadPreviousMessagesRequest {
    pub room_id: String,
    pub limit: u32,
}

#[derive(Deserialize, DartSignal)]
pub struct RequestMessageSearch {
    pub room_id: String,
    pub query: String,
    pub request_id: u32,
    pub anchor_message_id: Option<String>,
    pub limit: u32,
    pub search_backwards_limit: u32,
}

#[derive(Serialize, RustSignal)]
pub struct MessageSearchResponse {
    pub room_id: String,
    pub query: String,
    pub request_id: u32,
    pub anchor_message_id: Option<String>,
    pub messages: Vec<ChatMessageData>,
    pub reached_start: bool,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct LoadPreviousMessagesResponse {
    pub room_id: String,
    pub success: bool,
    pub reached_start: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct RequestRoomMediaPage {
    pub room_id: String,
    pub anchor_message_id: Option<String>,
    pub direction: RoomMediaPageDirection,
    pub limit: u32,
}

#[derive(Serialize, RustSignal)]
pub struct RoomMediaPageResponse {
    pub room_id: String,
    pub direction: RoomMediaPageDirection,
    pub items: Vec<RoomMediaItemData>,
    pub reached_boundary: bool,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Clone, Copy, Deserialize, Serialize, SignalPiece)]
pub enum RoomMediaPageDirection {
    Older,
    Newer,
}

#[derive(Clone, PartialEq, Serialize, SignalPiece)]
pub struct RoomMediaItemData {
    pub message_id: String,
    pub image_source: String,
    pub image_thumbnail_source: Option<String>,
    pub image_width: Option<u32>,
    pub image_height: Option<u32>,
    pub timestamp_millis: i64,
}

#[derive(Serialize, RustSignal)]
pub struct ChatMessagesResponse {
    pub room_id: String,
    pub messages: Vec<ChatMessageData>,
    pub current_user_id: String,
    pub current_user_name: String,
    pub typing_users: Vec<String>,
}

#[derive(Serialize, RustSignal)]
pub struct ChatMessagesDiffResponse {
    pub room_id: String,
    pub kind: ChatMessagesDiffKind,
    pub index: u32,
    pub length: u32,
    pub messages: Vec<ChatMessageData>,
    pub typing_users: Vec<String>,
}

#[derive(Serialize, SignalPiece)]
pub enum ChatMessagesDiffKind {
    Reset,
    Clear,
    Prepend,
    Append,
    Insert,
    Set,
    Remove,
    Truncate,
}

#[derive(Clone, PartialEq, Serialize, SignalPiece)]
pub struct ChatMessageData {
    pub id: String,
    pub event_id: Option<String>,
    pub is_system: bool,
    pub sender_id: String,
    pub sender_name: String,
    pub sender_avatar_url: Option<String>,
    pub body: String,
    pub formatted_body: Option<String>,
    pub image_source: Option<String>,
    pub image_thumbnail_source: Option<String>,
    pub image_width: Option<u32>,
    pub image_height: Option<u32>,
    pub audio_source: Option<String>,
    pub audio_mime_type: Option<String>,
    pub audio_duration_millis: Option<u32>,
    pub audio_size: Option<u64>,
    pub audio_waveform: Vec<u32>,
    pub is_voice_message: bool,
    pub file_source: Option<String>,
    pub file_name: Option<String>,
    pub file_mime_type: Option<String>,
    pub file_size: Option<u64>,
    pub poll: Option<ChatPollData>,
    pub timestamp_millis: i64,
    pub is_me: bool,
    pub can_delete: bool,
    pub can_edit: bool,
    pub is_edited: bool,
    pub reactions: Vec<ChatMessageReactionData>,
    pub read_receipt_user_ids: Vec<String>,
    pub reply_to_event_id: Option<String>,
}

#[derive(Clone, PartialEq, Serialize, SignalPiece)]
pub struct ChatPollData {
    pub question: String,
    pub answers: Vec<ChatPollAnswerData>,
    pub total_votes: u32,
    pub max_selections: u32,
    pub results_visible: bool,
    pub is_closed: bool,
}

#[derive(Clone, PartialEq, Serialize, SignalPiece)]
pub struct ChatPollAnswerData {
    pub id: String,
    pub text: String,
    pub vote_count: u32,
    pub is_selected: bool,
}

#[derive(Clone, PartialEq, Serialize, SignalPiece)]
pub struct ChatMessageReactionData {
    pub key: String,
    pub count: u32,
    pub is_me: bool,
}

#[derive(Deserialize, DartSignal)]
pub struct RequestMessageImage {
    pub room_id: String,
    pub image_source: String,
    pub image_thumbnail_source: Option<String>,
    pub width: u32,
    pub height: u32,
}

#[derive(Serialize, RustSignalBinary)]
pub struct MessageImageResponse {
    pub room_id: String,
    pub image_source: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct RequestMessageAudio {
    pub room_id: String,
    pub audio_source: String,
}

#[derive(Serialize, RustSignalBinary)]
pub struct MessageAudioResponse {
    pub room_id: String,
    pub audio_source: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct SendChatMessage {
    pub room_id: String,
    pub body: String,
    pub formatted_body: Option<String>,
    pub mentions: Vec<String>,
    pub reply_to_event_id: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct SendChatImage {
    pub room_id: String,
    pub file_name: String,
    pub mime_type: String,
    pub bytes: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub reply_to_event_id: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct SendChatAudio {
    pub room_id: String,
    pub file_name: String,
    pub mime_type: String,
    pub bytes: Vec<u8>,
    pub duration_millis: u32,
    pub reply_to_event_id: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct SendChatFile {
    pub room_id: String,
    pub request_id: u32,
    pub file_name: String,
    pub mime_type: String,
    pub source_path: String,
    pub file_size: u64,
    pub reply_to_event_id: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct SendChatFileResponse {
    pub room_id: String,
    pub request_id: u32,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct RequestMessageFile {
    pub room_id: String,
    pub request_id: u32,
    pub file_source: String,
    pub destination_path: String,
    pub file_name: String,
    pub mime_type: String,
}

#[derive(Serialize, RustSignal)]
pub struct MessageFileResponse {
    pub room_id: String,
    pub request_id: u32,
    pub file_source: String,
    pub destination_path: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct EditChatMessage {
    pub room_id: String,
    pub event_id: String,
    pub body: String,
    pub formatted_body: Option<String>,
    pub mentions: Vec<String>,
}

#[derive(Serialize, RustSignal)]
pub struct EditChatMessageResponse {
    pub room_id: String,
    pub event_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct DeleteChatMessage {
    pub room_id: String,
    pub event_id: String,
}

#[derive(Serialize, RustSignal)]
pub struct DeleteChatMessageResponse {
    pub room_id: String,
    pub event_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct ReportChatMessage {
    pub room_id: String,
    pub event_id: String,
    pub reason: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct ReportChatMessageResponse {
    pub room_id: String,
    pub event_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct ForwardChatMessage {
    pub source_room_id: String,
    pub source_event_id: String,
    pub target_room_id: String,
}

#[derive(Serialize, RustSignal)]
pub struct ForwardChatMessageResponse {
    pub source_room_id: String,
    pub source_event_id: String,
    pub target_room_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct ToggleMessageReaction {
    pub room_id: String,
    pub event_id: String,
    pub key: String,
}

#[derive(Serialize, RustSignal)]
pub struct ToggleMessageReactionResponse {
    pub room_id: String,
    pub event_id: String,
    pub key: String,
    pub added: bool,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct SendPollRequest {
    pub room_id: String,
    pub question: String,
    pub answers: Vec<String>,
    pub hide_results_until_closed: bool,
}

#[derive(Serialize, RustSignal)]
pub struct SendPollResponse {
    pub room_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct SendPollVoteRequest {
    pub room_id: String,
    pub poll_event_id: String,
    pub answer_id: String,
}

#[derive(Serialize, RustSignal)]
pub struct SendPollVoteResponse {
    pub room_id: String,
    pub poll_event_id: String,
    pub answer_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct EndPollRequest {
    pub room_id: String,
    pub poll_event_id: String,
}

#[derive(Serialize, RustSignal)]
pub struct EndPollResponse {
    pub room_id: String,
    pub poll_event_id: String,
    pub success: bool,
    pub error: Option<String>,
}
