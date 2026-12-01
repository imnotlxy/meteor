//! The arguments of the timeline commands.

use crate::Dart;
use crate::RoomMediaPageDirection;
use serde::Deserialize;

/// A room's main timeline, or one of its thread timelines when
/// `threadRootEventId` is set; with `focusedEventId` the timeline loaded
/// around that event instead of the live one.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TimelineArgs {
    pub room_id: String,
    #[serde(default)]
    pub thread_root_event_id: Option<String>,
    #[serde(default)]
    pub focused_event_id: Option<String>,
}

/// The timeline loaded around `focusedEventId`, of a room or of one of its
/// threads.
#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FocusedTimelineArgs {
    pub room_id: String,
    #[serde(default)]
    pub thread_root_event_id: Option<String>,
    #[dart(name = "eventId")]
    pub focused_event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TimelineEventArgs {
    #[serde(flatten)]
    pub timeline: TimelineArgs,
    pub event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TimelinePageArgs {
    #[serde(flatten)]
    pub timeline: TimelineArgs,
    pub limit: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ThreadArgs {
    pub room_id: String,
    pub thread_root_event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MarkRoomReadUpToArgs {
    pub room_id: String,
    pub event_id: String,
    pub reached_latest: bool,
    pub shows_deleted_messages: bool,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomEventAtArgs {
    pub room_id: String,
    #[dart(name = "time", reads_as = "DateTime")]
    pub timestamp_ms: u64,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomThreadsArgs {
    pub room_id: String,
    #[serde(default)]
    #[dart(default = "false")]
    pub load_more: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomMediaPageArgs {
    pub room_id: String,
    pub anchor_message_id: Option<String>,
    pub direction: RoomMediaPageDirection,
    pub limit: u32,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MessageEditHistoryArgs {
    pub room_id: String,
    pub event_id: String,
    #[serde(default)]
    #[dart(skip_if_null)]
    pub shown_edit_event_id: Option<String>,
}
