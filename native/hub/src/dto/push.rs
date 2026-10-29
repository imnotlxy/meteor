use super::MessagePreviewData;
use serde::Serialize;

/// Resolved content of a push notification received as `event_id_only`.
///
/// Produced by `meteor_fetch_notification` for the iOS/macOS Notification
/// Service Extension and the Android background isolate, and mirrored by
/// `PushNotificationContent` in `lib/services/push/push_notification_content.dart`.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PushNotificationData {
    pub status: PushNotificationStatus,
    pub room_id: String,
    pub event_id: String,
    pub room_name: Option<String>,
    pub room_avatar_url: Option<String>,
    /// Local file holding a small thumbnail of the room avatar, ready for the
    /// platform notification API. Absent when the room has no avatar or the
    /// download did not finish within the notification time budget.
    pub room_avatar_path: Option<String>,
    pub is_direct: bool,
    pub sender_id: Option<String>,
    pub sender_name: Option<String>,
    pub preview: Option<MessagePreviewData>,
    pub is_mention: bool,
    pub is_noisy: bool,
    pub error: Option<String>,
}

#[derive(Serialize, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum PushNotificationStatus {
    /// The event was fetched and should be shown.
    Event,
    /// The event could not be found on the homeserver.
    NotFound,
    /// Push rules or the ignore list filtered the event out; show nothing.
    FilteredOut,
    /// The event was redacted; show nothing.
    Redacted,
    /// Fetching failed; a generic notification may be shown instead.
    Failed,
}

impl PushNotificationData {
    pub fn empty(
        status: PushNotificationStatus,
        room_id: impl AsRef<str>,
        event_id: impl AsRef<str>,
    ) -> Self {
        Self {
            status,
            room_id: room_id.as_ref().to_owned(),
            event_id: event_id.as_ref().to_owned(),
            room_name: None,
            room_avatar_url: None,
            room_avatar_path: None,
            is_direct: false,
            sender_id: None,
            sender_name: None,
            preview: None,
            is_mention: false,
            is_noisy: false,
            error: None,
        }
    }

    pub fn failed(
        room_id: impl AsRef<str>,
        event_id: impl AsRef<str>,
        error: impl Into<String>,
    ) -> Self {
        Self {
            error: Some(error.into()),
            ..Self::empty(PushNotificationStatus::Failed, room_id, event_id)
        }
    }
}
