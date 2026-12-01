//! The arguments of the messages commands.

use crate::{ComposerDraftData, ComposerDraftSlotData, Dart, ImagePackImageData};
use serde::{Deserialize, Serialize};

/// A room's main timeline, or one of its threads when `threadRootEventId`
/// is set: where something is sent to.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomOrThreadArgs {
    pub room_id: String,
    #[serde(default)]
    pub thread_root_event_id: Option<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendMessageArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub body: String,
    pub formatted_body: Option<String>,
    #[dart(default = "const []")]
    pub mentions: Vec<String>,
    /// Mentions everyone in the room, as `@room` does.
    #[serde(default)]
    #[dart(default = "false")]
    pub mentions_room: bool,
    pub reply_to_event_id: Option<String>,
    /// Sends an `m.emote`, which the composer's `/me` asks for.
    #[serde(default)]
    #[dart(default = "false")]
    pub is_emote: bool,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendImageArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub file_name: String,
    pub mime_type: String,
    /// Absent for images that only exist in memory, which come as the payload.
    pub source_path: Option<String>,
    pub width: u32,
    pub height: u32,
    pub reply_to_event_id: Option<String>,
    #[serde(default)]
    #[dart(default = "false")]
    pub is_spoiler: bool,
    pub spoiler_reason: Option<String>,
    pub caption: Option<String>,
    #[serde(default)]
    #[dart(default = "false")]
    pub send_original: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendAudioArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub file_name: String,
    pub mime_type: String,
    pub source_path: String,
    pub duration_millis: u32,
    pub reply_to_event_id: Option<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendFileArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub file_name: String,
    pub mime_type: String,
    pub source_path: String,
    pub file_size: u64,
    pub caption: Option<String>,
    pub reply_to_event_id: Option<String>,
    #[serde(default)]
    #[dart(default = "false")]
    pub is_temporary: bool,
}

/// A still frame taken from a video about to be sent, as `send_video`
/// expects it.
#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
#[dart(name = "VideoThumbnailFile")]
pub struct VideoThumbnailArgs {
    pub path: String,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendVideoArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub file_name: String,
    pub mime_type: String,
    pub source_path: String,
    pub file_size: u64,
    pub width: u32,
    pub height: u32,
    #[dart(name = "duration", reads_as = "Duration")]
    pub duration_millis: Option<u64>,
    pub thumbnail: Option<VideoThumbnailArgs>,
    pub caption: Option<String>,
    pub reply_to_event_id: Option<String>,
    #[serde(default)]
    #[dart(default = "false")]
    pub is_temporary: bool,
    #[serde(default)]
    #[dart(default = "false")]
    pub send_original: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendStickerArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub image: ImagePackImageData,
    pub reply_to_event_id: Option<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct EditMessageArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub event_id: String,
    pub body: String,
    pub formatted_body: Option<String>,
    #[dart(default = "const []")]
    pub mentions: Vec<String>,
    #[serde(default)]
    #[dart(default = "false")]
    pub mentions_room: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomOrThreadEventArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TransactionArgs {
    pub transaction_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ReportMessageArgs {
    pub room_id: String,
    pub event_id: String,
    pub reason: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ForwardMessagesArgs {
    pub source_room_id: String,
    pub source_event_ids: Vec<String>,
    pub target_room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ToggleReactionArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub event_id: String,
    pub key: String,
    /// Sent along when adding an image reaction (MSC4027).
    #[serde(default)]
    pub shortcode: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendPollArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    #[serde(flatten)]
    pub poll: PollFields,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PollFields {
    pub question: String,
    pub answers: Vec<String>,
    pub hide_results_until_closed: bool,
    pub max_selections: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct EditPollArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub poll_event_id: String,
    #[serde(flatten)]
    pub poll: PollFields,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PollArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub poll_event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PollAnswerArgs {
    #[serde(flatten)]
    pub timeline: RoomOrThreadArgs,
    pub poll_event_id: String,
    pub answer_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DraftArgs {
    pub room_id: String,
    #[serde(default)]
    pub thread_root_event_id: Option<String>,
    #[serde(default)]
    pub slot: ComposerDraftSlotData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SaveDraftArgs {
    #[serde(flatten)]
    pub location: DraftArgs,
    pub draft: ComposerDraftData,
}

/// What `send_message_accepted` answers with.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AcceptedMessage {
    pub event_id: String,
}
