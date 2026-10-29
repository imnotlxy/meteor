//! Locale-independent descriptions of events. Rust only says what happened;
//! Dart words it in the current locale (`lib/models/message_preview.dart`).

use serde::Serialize;

/// What a membership, profile or room state event did.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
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
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RoomEventData {
    pub kind: RoomEventKind,
    pub sender_name: String,
    pub sender_is_me: bool,
    pub target_name: Option<String>,
    pub target_is_me: bool,
    /// New display name, room name or topic.
    pub value: Option<String>,
    /// Previous display name.
    pub previous_value: Option<String>,
}

/// Single-line summary of an event for the room list, thread previews and
/// notifications.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum MessagePreviewData {
    Text {
        body: String,
    },
    Image,
    Audio,
    VoiceMessage,
    File {
        name: String,
    },
    Sticker,
    Poll {
        question: String,
    },
    UnableToDecrypt,
    Encrypted,
    Deleted,
    IncomingCall,
    Sending,
    Invitation,
    /// Any message whose content has no dedicated preview.
    Message,
    RoomEvent {
        event: RoomEventData,
    },
}

#[cfg(test)]
mod tests {
    use super::{MessagePreviewData, RoomEventData, RoomEventKind};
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
}
