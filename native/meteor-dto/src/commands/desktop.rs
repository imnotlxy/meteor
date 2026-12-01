//! The arguments of the commands of the Linux desktop (`hub/src/ffi/desktop`):
//! the notifications of rooms and ringing calls, and UnifiedPush.

use crate::{Dart, IncomingCallKindData};
use serde::Deserialize;

/// The app's data directory, where the desktop keeps what it writes down.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DataDirArgs {
    pub data_dir: String,
}

/// The words on a room's notification, in the language of the app.
#[derive(Clone, Debug, Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DesktopRoomLabelsData {
    pub open: String,
    pub mark_read: String,
    pub reply: String,
    pub reply_placeholder: String,
}

/// One message of a room's notification.
#[derive(Clone, Debug, Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DesktopLineData {
    /// `None` for the user's own line.
    pub sender_id: Option<String>,
    pub body: String,
    pub timestamp_millis: i64,
    pub event_id: Option<String>,
}

/// A message for a room's notification, as Dart has it.
#[derive(Clone, Debug, Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DesktopMessageData {
    /// `None` for the account in front.
    pub account_id: Option<String>,
    pub room_id: String,
    pub room_name: String,
    pub event_id: Option<String>,
    pub avatar_url: Option<String>,
    pub avatar_path: Option<String>,
    pub sender_avatar_path: Option<String>,
    /// Says only that the message is encrypted.
    #[serde(default)]
    #[dart(default = "false")]
    pub is_unreadable: bool,
    pub line: DesktopLineData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DesktopPresenceArgs {
    /// The app shows notifications at all: it runs and is signed in.
    pub shows: bool,
    pub in_front: bool,
    pub open_room_id: Option<String>,
    /// The user wants notifications while the app is in front.
    pub notifies_in_front: bool,
    /// The kinds of calls whose own alerts tell of them.
    pub alerted_calls: Vec<IncomingCallKindData>,
    pub labels: DesktopRoomLabelsData,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ShowDesktopMessageArgs {
    pub room_id: String,
    pub event_id: Option<String>,
    /// Left out to show the event as it stands by then.
    #[dart(skip_if_null)]
    pub message: Option<DesktopMessageData>,
    /// Given to ask how the event stands before it shows: the kinds of calls
    /// whose own alerts tell of them.
    #[dart(skip_if_null)]
    pub standing_but_for_calls: Option<Vec<IncomingCallKindData>>,
    /// Tells of a message again that was taken back.
    #[serde(default)]
    #[dart(default = "false")]
    pub in_place_of_withdrawn: bool,
    pub labels: DesktopRoomLabelsData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ChangeDesktopMessageArgs {
    pub message: DesktopMessageData,
    pub labels: DesktopRoomLabelsData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WithdrawDesktopMessageArgs {
    pub room_id: String,
    pub line: DesktopLineData,
    pub labels: DesktopRoomLabelsData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DesktopOwnLineArgs {
    /// The account of the notification the user wrote in.
    pub account_id: Option<String>,
    pub room_id: String,
    /// The conversation the user wrote in, as its event named it.
    pub conversation: Option<u64>,
    pub text: String,
    pub labels: DesktopRoomLabelsData,
}

/// The words on the buttons of a call's notification.
#[derive(Clone, Debug, Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DesktopCallLabelsData {
    pub open: String,
    pub answer: String,
    pub decline: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ShowDesktopCallArgs {
    pub account_id: Option<String>,
    pub room_id: String,
    pub call_id: String,
    pub title: String,
    pub body: String,
    pub labels: DesktopCallLabelsData,
    /// The app rings for the call itself.
    pub rings_here: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DesktopCallArgs {
    pub call_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct UnifiedPushRegisterArgs {
    pub data_dir: String,
    pub distributor: String,
}
