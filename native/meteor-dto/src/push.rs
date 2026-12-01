use super::{IncomingCallData, MessagePreviewData};
use crate::Dart;
use serde::{Deserialize, Serialize};

/// What to tell of an event, all of it: whether anything shows, in which
/// words, and with which pictures. Whoever shows notifications (the app, its
/// push handler, the notification service extensions of iOS and macOS, the
/// UnifiedPush helper) presents this and decides nothing more of it.
///
/// Produced by `meteor_fetch_notification` for a push and with the
/// `notification` event for what sync brings, and mirrored by
/// `PushNotificationContent` in `lib/services/push/push_notification_content.dart`.
#[derive(Serialize, Clone, Dart)]
#[cfg_attr(test, derive(Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(
    name = "PushNotificationContent",
    external = "services/push/push_notification_content.dart"
)]
pub struct PushNotificationData {
    pub status: PushNotificationStatus,
    pub room_id: String,
    pub event_id: String,
    pub room_name: Option<String>,
    pub room_avatar_url: Option<String>,
    /// Local file holding a small thumbnail of the room avatar, ready for the
    /// platform notification API. Absent when the room has no avatar or the
    /// download did not finish before the platform ended the work.
    pub room_avatar_path: Option<String>,
    pub is_direct: bool,
    pub sender_id: Option<String>,
    pub sender_name: Option<String>,
    /// When the sender sent the event, which tells it apart in a
    /// notification as the room list's latest message does.
    pub timestamp_millis: Option<i64>,
    pub preview: Option<MessagePreviewData>,
    pub is_mention: bool,
    pub is_noisy: bool,
    /// The event is encrypted and its key is not here yet, so that this shows
    /// it as such. Resolving again with the wait for the key gets what to
    /// replace it with.
    pub awaiting_key: bool,
    /// The call the event rings this account into, while it rings.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ringing: Option<IncomingCallData>,
    pub error: Option<String>,
    /// The notification's heading, in the user's language like `body` and
    /// `text`. `None` where nothing shows.
    pub title: Option<String>,
    /// What the notification says, naming the sender where the title does
    /// not.
    pub body: Option<String>,
    /// `body` without the sender, for a platform that shows the sender by
    /// itself.
    pub text: Option<String>,
    pub sender_avatar_url: Option<String>,
    /// Like `room_avatar_path`, of the sender's picture.
    pub sender_avatar_path: Option<String>,
    /// What shows says nothing of what the message says: it is encrypted
    /// still, or could not be looked at.
    pub is_unreadable: bool,
}

#[derive(Serialize, Clone, Copy, Debug, PartialEq, Eq)]
#[cfg_attr(test, derive(Deserialize))]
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

/// What sync brought that the app is to tell of, or to take back: the
/// `notification` event.
#[derive(Serialize, Clone, Dart)]
#[serde(rename_all = "camelCase")]
pub struct NotificationNewsData {
    pub action: NotificationActionData,
    pub notification: PushNotificationData,
}

#[derive(Serialize, Clone, Copy, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum NotificationActionData {
    /// Nothing told of the event before.
    Tell,
    /// The event was told of and reads differently now: it got its key, or
    /// the call it tells of started or stopped ringing. Nothing alerts the
    /// user again.
    Replace,
    /// The event was told of and is nothing to tell of after all: it was
    /// redacted, or turned out to be something the rules leave out.
    Withdraw,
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
            timestamp_millis: None,
            preview: None,
            is_mention: false,
            is_noisy: false,
            awaiting_key: false,
            ringing: None,
            error: None,
            title: None,
            body: None,
            text: None,
            sender_avatar_url: None,
            sender_avatar_path: None,
            is_unreadable: status != PushNotificationStatus::Event,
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

#[cfg(test)]
mod tests {
    use super::{PushNotificationData, PushNotificationStatus};
    use crate::{
        CallIntentData, IncomingCallData, IncomingCallKindData, MessagePreviewData,
        PreviewTextSpanData, PreviewThumbnailData, RoomEventData, RoomEventKind,
    };
    use std::collections::HashSet;

    /// Golden JSON shared with the Swift contract test
    /// (`test/services/push/notification_service_contract_test.dart`), which
    /// checks every key the Notification Service Extensions read against it.
    /// `UPDATE_PUSH_GOLDEN=1` writes it anew.
    const GOLDEN: &str = include_str!("fixtures/push_notification_data.json");

    /// Exhaustive so a new variant fails to compile here until it gets a
    /// sample in [`previews`] and the golden JSON.
    fn preview_type(preview: &MessagePreviewData) -> &'static str {
        match preview {
            MessagePreviewData::Text { .. } => "text",
            MessagePreviewData::Image { .. } => "image",
            MessagePreviewData::Video { .. } => "video",
            MessagePreviewData::Audio => "audio",
            MessagePreviewData::VoiceMessage => "voiceMessage",
            MessagePreviewData::File { .. } => "file",
            MessagePreviewData::Sticker { .. } => "sticker",
            MessagePreviewData::Poll { .. } => "poll",
            MessagePreviewData::UnableToDecrypt => "unableToDecrypt",
            MessagePreviewData::Encrypted => "encrypted",
            MessagePreviewData::Deleted => "deleted",
            MessagePreviewData::IncomingCall => "incomingCall",
            MessagePreviewData::Call { .. } => "call",
            MessagePreviewData::Sending => "sending",
            MessagePreviewData::Invitation => "invitation",
            MessagePreviewData::Message => "message",
            MessagePreviewData::RoomEvent { .. } => "roomEvent",
            MessagePreviewData::Reaction { .. } => "reaction",
        }
    }

    fn thumbnail() -> PreviewThumbnailData {
        PreviewThumbnailData {
            source: r#"{"url":"mxc://localhost/image"}"#.to_owned(),
            thumbnail_source: Some(r#"{"url":"mxc://localhost/thumbnail"}"#.to_owned()),
            blurhash: Some("LEHV6nWB2yk8pyo0adR*.7kCMdnj".to_owned()),
            is_spoiler: false,
        }
    }

    fn previews() -> Vec<MessagePreviewData> {
        vec![
            MessagePreviewData::Text {
                body: "hi :wave:".to_owned(),
                spans: vec![
                    PreviewTextSpanData::Text {
                        text: "hi ".to_owned(),
                    },
                    PreviewTextSpanData::Emoticon {
                        url: "mxc://localhost/wave".to_owned(),
                        shortcode: ":wave:".to_owned(),
                    },
                ],
                is_emote: true,
            },
            MessagePreviewData::Image {
                caption: Some("Sunset".to_owned()),
                thumbnail: Some(thumbnail()),
            },
            MessagePreviewData::Video {
                caption: None,
                thumbnail: None,
            },
            MessagePreviewData::Audio,
            MessagePreviewData::VoiceMessage,
            MessagePreviewData::File {
                name: "report.pdf".to_owned(),
            },
            MessagePreviewData::Sticker {
                body: Some("👍".to_owned()),
                thumbnail: Some(thumbnail()),
            },
            MessagePreviewData::Poll {
                question: "Lunch?".to_owned(),
            },
            MessagePreviewData::UnableToDecrypt,
            MessagePreviewData::Encrypted,
            MessagePreviewData::Deleted,
            MessagePreviewData::IncomingCall,
            MessagePreviewData::Call { is_video: true },
            MessagePreviewData::Sending,
            MessagePreviewData::Invitation,
            MessagePreviewData::Message,
            MessagePreviewData::RoomEvent {
                event: RoomEventData {
                    kind: RoomEventKind::MemberJoined,
                    sender_name: "Alice".to_owned(),
                    sender_is_me: false,
                    target_name: Some("Alice".to_owned()),
                    target_is_me: false,
                    target_id: None,
                    value: None,
                    previous_value: None,
                },
            },
            MessagePreviewData::Reaction {
                key: "👍".to_owned(),
                shortcode: Some(":thumbsup:".to_owned()),
                message: Box::new(MessagePreviewData::Text {
                    body: "hi".to_owned(),
                    spans: Vec::new(),
                    is_emote: false,
                }),
            },
        ]
    }

    fn event(preview: MessagePreviewData) -> PushNotificationData {
        PushNotificationData {
            room_name: Some("Lounge".to_owned()),
            room_avatar_url: Some("mxc://localhost/room".to_owned()),
            room_avatar_path: Some("/data/meteor/push_avatars/room.png".to_owned()),
            sender_id: Some("@alice:localhost".to_owned()),
            sender_name: Some("Alice".to_owned()),
            timestamp_millis: Some(1_700_000_000_000),
            awaiting_key: matches!(preview, MessagePreviewData::Encrypted),
            is_unreadable: matches!(
                preview,
                MessagePreviewData::Encrypted | MessagePreviewData::UnableToDecrypt
            ),
            preview: Some(preview),
            is_mention: true,
            is_noisy: true,
            title: Some("Lounge".to_owned()),
            body: Some("@ Alice: hi".to_owned()),
            text: Some("@ hi".to_owned()),
            sender_avatar_url: Some("mxc://localhost/alice".to_owned()),
            sender_avatar_path: Some("/data/meteor/push_avatars/alice.png".to_owned()),
            ..PushNotificationData::empty(
                PushNotificationStatus::Event,
                "!room:localhost",
                "$event",
            )
        }
    }

    fn samples() -> Vec<PushNotificationData> {
        let mut samples: Vec<_> = previews().into_iter().map(event).collect();
        samples.push(PushNotificationData {
            is_direct: true,
            ..PushNotificationData::empty(
                PushNotificationStatus::Event,
                "!direct:localhost",
                "$event",
            )
        });
        for status in [
            PushNotificationStatus::NotFound,
            PushNotificationStatus::FilteredOut,
            PushNotificationStatus::Redacted,
        ] {
            samples.push(PushNotificationData::empty(
                status,
                "!room:localhost",
                "$event",
            ));
        }
        samples.push(PushNotificationData {
            ringing: Some(IncomingCallData {
                room_id: "!direct:localhost".to_owned(),
                event_id: "$ring".to_owned(),
                caller: "@alice:localhost".to_owned(),
                kind: IncomingCallKindData::Ring,
                intent: Some(CallIntentData::Video),
                expires_at_millis: 90_000,
            }),
            ..event(MessagePreviewData::IncomingCall)
        });
        samples.push(PushNotificationData {
            title: Some("Meteor".to_owned()),
            body: Some("You have a new message".to_owned()),
            text: Some("You have a new message".to_owned()),
            ..PushNotificationData::failed("!room:localhost", "$event", "timed out")
        });
        samples
    }

    #[test]
    fn samples_cover_every_preview_variant_once() {
        let previews = previews();
        let types: HashSet<_> = previews.iter().map(preview_type).collect();
        assert_eq!(types.len(), previews.len());
    }

    #[test]
    fn push_notifications_serialize_like_the_golden_json() -> Result<(), serde_json::Error> {
        let samples = serde_json::to_value(samples())?;
        if std::env::var_os("UPDATE_PUSH_GOLDEN").is_some() {
            let path = concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/src/fixtures/push_notification_data.json"
            );
            let written = std::fs::write(path, serde_json::to_string_pretty(&samples)? + "\n");
            assert!(written.is_ok(), "{written:?}");
            return Ok(());
        }
        let golden: serde_json::Value = serde_json::from_str(GOLDEN)?;
        assert_eq!(samples, golden);
        Ok(())
    }
}

/// The account's notification defaults, as kept in its server-side push
/// rules and read the way Element X reads them, so that both show the same.
#[derive(Serialize, Clone, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct NotificationDefaultsData {
    pub direct_chats: DefaultNotificationModeData,
    pub group_chats: DefaultNotificationModeData,
    /// Whether `@room` notifies; absent where the server has no such rule.
    pub room_mentions: Option<bool>,
    pub invites: Option<bool>,
    pub calls: Option<bool>,
}

/// What a kind of chat notifies for when the room has no rule of its own.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum DefaultNotificationModeData {
    AllMessages,
    MentionsOnly,
    /// The rules for the encrypted and the unencrypted chats of the kind
    /// disagree. Only ever read, never set.
    Mismatched,
}

/// The chats a default is for.
#[derive(Deserialize, Clone, Copy, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum ChatKindData {
    Direct,
    Group,
}

/// The kinds of notification that have a switch of their own.
#[derive(Deserialize, Clone, Copy, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub enum NotificationSwitchData {
    RoomMentions,
    Invites,
    Calls,
}

/// What the server of a UnifiedPush endpoint says about a Matrix push gateway
/// of its own.
#[derive(Serialize, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct PushGatewayData {
    /// The gateway's `/_matrix/push/v1/notify`, or `None` where the server
    /// has none.
    pub gateway_url: Option<String>,
}

/// A push as a Matrix push gateway hands it on to a UnifiedPush endpoint: the
/// homeserver's `/_matrix/push/v1/notify` body, read by
/// `meteor_matrix::notify::parse_gateway_push`.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct GatewayPushData {
    pub room_id: String,
    pub event_id: String,
    /// The account directory the pusher was registered for, `None` where the
    /// push names none.
    pub account_id: Option<String>,
    pub unread_count: Option<u64>,
}
