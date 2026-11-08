//! The line a notification shows of an event, matching the room list's.

use crate::rtc::is_notification_type;
use meteor_dto::MessagePreviewData;
use meteor_rules::{
    content::{MediaPreviewHints, poll_start_question, room_preview_from_msgtype, sticker_preview},
    room_events::{RoomEventDraft, sync_state_event},
    unknown_msgtypes::hides_msgtype,
};
use ruma::events::{
    AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
    room::message::SyncRoomMessageEvent,
};

/// A preview that may still have to name who sent the event.
pub(super) enum PreviewDraft {
    Ready(MessagePreviewData),
    RoomEvent(RoomEventDraft),
}

impl PreviewDraft {
    pub(super) fn resolve(
        self,
        sender_id: &str,
        sender_name: String,
        own_user_id: &str,
    ) -> MessagePreviewData {
        match self {
            Self::Ready(preview) => preview,
            Self::RoomEvent(draft) => MessagePreviewData::RoomEvent {
                event: draft.into_data(sender_id, sender_name, own_user_id),
            },
        }
    }
}

/// `None` for an event that shows nothing, like a message the timeline hides
/// by `hides_unknown_msgtypes`.
pub(super) fn describe(
    event: &AnySyncTimelineEvent,
    hides_unknown_msgtypes: bool,
) -> Option<PreviewDraft> {
    let message_like = match event {
        AnySyncTimelineEvent::MessageLike(message_like) => message_like,
        AnySyncTimelineEvent::State(state) => {
            return sync_state_event(state).map(PreviewDraft::RoomEvent);
        }
    };
    let preview = match message_like {
        AnySyncMessageLikeEvent::RoomMessage(SyncRoomMessageEvent::Original(message)) => {
            if hides_msgtype(&message.content.msgtype, hides_unknown_msgtypes) {
                return None;
            }
            room_preview_from_msgtype(
                &message.content.msgtype,
                false,
                &MediaPreviewHints::default(),
            )
        }
        AnySyncMessageLikeEvent::RoomEncrypted(_) => MessagePreviewData::Encrypted,
        AnySyncMessageLikeEvent::Sticker(SyncMessageLikeEvent::Original(sticker)) => {
            sticker_preview(&sticker.content)
        }
        AnySyncMessageLikeEvent::Sticker(_) => MessagePreviewData::Sticker {
            body: None,
            thumbnail: None,
        },
        AnySyncMessageLikeEvent::CallInvite(_) | AnySyncMessageLikeEvent::CallNotify(_) => {
            MessagePreviewData::IncomingCall
        }
        other if is_notification_type(other.event_type().to_string().as_str()) => {
            MessagePreviewData::IncomingCall
        }
        other => MessagePreviewData::Poll {
            question: poll_start_question(other)?,
        },
    };
    Some(PreviewDraft::Ready(preview))
}

#[cfg(test)]
#[path = "preview_tests.rs"]
mod tests;
