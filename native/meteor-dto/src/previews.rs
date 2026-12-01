//! Locale-independent descriptions of events. Rust only says what happened;
//! Dart words it in the current locale (`lib/models/message_preview.dart`).

use crate::Dart;
use serde::Serialize;

/// What a membership, profile or room state event did.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(external = "models/message_preview.dart")]
pub enum RoomEventKind {
    MemberJoined,
    MemberLeft,
    MemberInvited,
    InvitationAccepted,
    InvitationRejected,
    InvitationRevoked,
    MemberKicked,
    MemberBanned,
    MemberUnbanned,
    MemberKickedAndBanned,
    KnockRequested,
    KnockAccepted,
    KnockRetracted,
    KnockDenied,
    DisplayNameChanged,
    DisplayNameRemoved,
    AvatarChanged,
    AvatarRemoved,
    RoomCreated,
    RoomNameChanged,
    RoomNameRemoved,
    TopicChanged,
    TopicRemoved,
    RoomAvatarChanged,
    RoomAvatarRemoved,
    EncryptionEnabled,
    MessagePinned,
    MessageUnpinned,
    PinnedMessagesChanged,
}

/// A state event shown as a system line. The sender is whoever sent the
/// event; the target is the member a membership change applies to.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(external = "models/message_preview.dart")]
pub struct RoomEventData {
    pub kind: RoomEventKind,
    pub sender_name: String,
    pub sender_is_me: bool,
    pub target_name: Option<String>,
    pub target_is_me: bool,
    /// For tools, which go by user ids: the app shows the name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_id: Option<String>,
    /// New display name, room name or topic.
    pub value: Option<String>,
    /// Previous display name.
    pub previous_value: Option<String>,
}

/// Media drawn as a small thumbnail in front of a preview.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(root)]
pub struct PreviewThumbnailData {
    /// `MediaSource` JSON, loaded like `ChatMessageData::image_source`.
    pub source: String,
    pub thumbnail_source: Option<String>,
    /// Already validated, so Dart can decode it without further checks.
    pub blurhash: Option<String>,
    /// MSC4193: the thumbnail must not show the media in the clear.
    #[dart(default = "false")]
    pub is_spoiler: bool,
}

/// A run of a text preview whose formatted body has custom emoticons.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(tag = "type", rename_all = "camelCase")]
#[dart(external = "models/message_preview.dart")]
pub enum PreviewTextSpanData {
    Text {
        text: String,
    },
    /// An MSC2545 `<img data-mx-emoticon>`.
    Emoticon {
        url: String,
        shortcode: String,
    },
}

/// Single-line summary of an event for the room list, thread previews and
/// notifications.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(tag = "type", rename_all = "camelCase")]
#[dart(external = "models/message_preview.dart")]
pub enum MessagePreviewData {
    Text {
        /// Plain text, with emoticons written as their shortcode.
        body: String,
        /// Empty unless the text has custom emoticons; then the runs spell
        /// out `body` with the emoticons as images.
        #[serde(skip_serializing_if = "Vec::is_empty")]
        spans: Vec<PreviewTextSpanData>,
        /// `m.emote`: the text is an action of the sender, which the
        /// preview names in front of it.
        #[serde(rename = "isEmote", skip_serializing_if = "std::ops::Not::not")]
        is_emote: bool,
    },
    Image {
        caption: Option<String>,
        thumbnail: Option<PreviewThumbnailData>,
    },
    Video {
        caption: Option<String>,
        /// Only the event's own thumbnail: servers cannot thumbnail videos.
        thumbnail: Option<PreviewThumbnailData>,
    },
    Audio,
    VoiceMessage,
    File {
        name: String,
    },
    Sticker {
        /// The sticker's description, often its emoji.
        body: Option<String>,
        thumbnail: Option<PreviewThumbnailData>,
    },
    Poll {
        question: String,
    },
    UnableToDecrypt,
    Encrypted,
    Deleted,
    IncomingCall,
    /// A call of the room, which its first notification or membership
    /// stands for.
    Call {
        #[serde(rename = "isVideo")]
        is_video: bool,
    },
    Sending,
    Invitation,
    /// Someone's reaction to a message of the user.
    Reaction {
        /// The emoji, or the `mxc://` URI of an MSC4027 custom image.
        key: String,
        /// MSC4027 shortcode of a custom image, e.g. `:party:`.
        #[serde(skip_serializing_if = "Option::is_none")]
        shortcode: Option<String>,
        /// The message reacted to.
        message: Box<MessagePreviewData>,
    },
    /// Any message whose content has no dedicated preview.
    Message,
    RoomEvent {
        event: RoomEventData,
    },
}

#[cfg(test)]
mod tests {
    use super::{
        MessagePreviewData, PreviewTextSpanData, PreviewThumbnailData, RoomEventData, RoomEventKind,
    };
    use serde_json::json;

    #[test]
    fn previews_serialize_with_a_type_tag() -> Result<(), serde_json::Error> {
        let preview = MessagePreviewData::RoomEvent {
            event: RoomEventData {
                kind: RoomEventKind::DisplayNameChanged,
                sender_name: "Alicia".to_owned(),
                sender_is_me: false,
                target_name: None,
                target_is_me: false,
                target_id: None,
                value: Some("Alicia".to_owned()),
                previous_value: Some("Alice".to_owned()),
            },
        };
        assert_eq!(
            serde_json::to_value(&preview)?,
            json!({
                "type": "roomEvent",
                "event": {
                    "kind": "displayNameChanged",
                    "senderName": "Alicia",
                    "senderIsMe": false,
                    "targetName": null,
                    "targetIsMe": false,
                    "value": "Alicia",
                    "previousValue": "Alice",
                },
            })
        );
        assert_eq!(
            serde_json::to_value(MessagePreviewData::VoiceMessage)?,
            json!({ "type": "voiceMessage" })
        );
        assert_eq!(
            serde_json::to_value(MessagePreviewData::File {
                name: "a.pdf".to_owned()
            })?,
            json!({ "type": "file", "name": "a.pdf" })
        );
        Ok(())
    }

    #[test]
    fn a_reaction_carries_the_preview_of_its_message() -> Result<(), serde_json::Error> {
        assert_eq!(
            serde_json::to_value(MessagePreviewData::Reaction {
                key: "👍".to_owned(),
                shortcode: None,
                message: Box::new(MessagePreviewData::VoiceMessage),
            })?,
            json!({ "type": "reaction", "key": "👍", "message": { "type": "voiceMessage" } })
        );
        Ok(())
    }

    #[test]
    fn text_previews_only_carry_spans_with_emoticons() -> Result<(), serde_json::Error> {
        assert_eq!(
            serde_json::to_value(MessagePreviewData::Text {
                body: "hi".to_owned(),
                spans: Vec::new(),
                is_emote: false,
            })?,
            json!({ "type": "text", "body": "hi" })
        );
        assert_eq!(
            serde_json::to_value(MessagePreviewData::Text {
                body: "hi :wave:".to_owned(),
                spans: vec![
                    PreviewTextSpanData::Text {
                        text: "hi ".to_owned()
                    },
                    PreviewTextSpanData::Emoticon {
                        url: "mxc://localhost/wave".to_owned(),
                        shortcode: ":wave:".to_owned(),
                    },
                ],
                is_emote: false,
            })?,
            json!({
                "type": "text",
                "body": "hi :wave:",
                "spans": [
                    { "type": "text", "text": "hi " },
                    { "type": "emoticon", "url": "mxc://localhost/wave", "shortcode": ":wave:" },
                ],
            })
        );
        Ok(())
    }

    #[test]
    fn media_previews_carry_their_thumbnail() -> Result<(), serde_json::Error> {
        assert_eq!(
            serde_json::to_value(MessagePreviewData::Image {
                caption: Some("Sunset".to_owned()),
                thumbnail: Some(PreviewThumbnailData {
                    source: "\"mxc://localhost/a\"".to_owned(),
                    thumbnail_source: None,
                    blurhash: None,
                    is_spoiler: true,
                }),
            })?,
            json!({
                "type": "image",
                "caption": "Sunset",
                "thumbnail": {
                    "source": "\"mxc://localhost/a\"",
                    "thumbnailSource": null,
                    "blurhash": null,
                    "isSpoiler": true,
                },
            })
        );
        Ok(())
    }
}
