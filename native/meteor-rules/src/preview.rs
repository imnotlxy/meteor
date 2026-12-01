//! The one place where what an event shows turns into a preview, for the
//! room list, notifications and the timeline's own previews of an item. They
//! differ where [`Audience`] says so and nowhere else.

use crate::{
    calls::{CallIntent, invite_of, is_notification_type},
    content::{MediaPreviewHints, poll_start_question, room_preview_from_msgtype, sticker_preview},
    room_events::{RoomEventDraft, sync_state_event},
    unknown_msgtypes::hides_msgtype,
};
use meteor_dto::MessagePreviewData;
use ruma::{
    MilliSecondsSinceUnixEpoch,
    events::{
        AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
        room::message::MessageType, sticker::StickerEventContent,
    },
    serde::{JsonObject, Raw},
};
use serde::Deserialize;

/// What an event shows, once what relates to it is applied.
pub enum Shown<'a> {
    Message {
        msgtype: &'a MessageType,
        is_edited: bool,
        hints: MediaPreviewHints,
    },
    Sticker(&'a StickerEventContent),
    Poll {
        question: String,
    },
    /// A call of the room, which this event stands for.
    Call {
        is_video: bool,
    },
    /// A call ringing the user in.
    IncomingCall,
    /// The key is missing where the user is looking at the room.
    UnableToDecrypt,
    /// Encrypted, for whoever only hears of the event.
    Encrypted,
    Deleted,
}

impl Shown<'_> {
    pub fn preview(&self) -> MessagePreviewData {
        match self {
            Self::Message {
                msgtype,
                is_edited,
                hints,
            } => room_preview_from_msgtype(msgtype, *is_edited, hints),
            Self::Sticker(sticker) => sticker_preview(sticker),
            Self::Poll { question } => MessagePreviewData::Poll {
                question: question.clone(),
            },
            Self::Call { is_video } => MessagePreviewData::Call {
                is_video: *is_video,
            },
            Self::IncomingCall => MessagePreviewData::IncomingCall,
            Self::UnableToDecrypt => MessagePreviewData::UnableToDecrypt,
            Self::Encrypted => MessagePreviewData::Encrypted,
            Self::Deleted => MessagePreviewData::Deleted,
        }
    }
}

/// Who a preview of an event is for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Audience {
    /// The room's row: a call's notification stands for the call, whoever
    /// it rings.
    RoomList,
    /// A notification: a call's notification is the call ringing the user,
    /// as are the invites of older kinds of calls, and a payload that is
    /// itself encrypted is told of as an encrypted message.
    Notification,
}

pub struct PreviewOptions {
    pub audience: Audience,
    pub hide_unknown_msgtypes: bool,
}

/// The edit in effect on a message, which its holder has checked.
pub struct AppliedEdit<'a> {
    pub raw: &'a Raw<AnySyncTimelineEvent>,
    pub new_msgtype: MessageType,
}

/// A preview that may still have to name who sent the event, whose display
/// name is only looked up for the event that ends up shown.
pub enum EventPreview {
    Message(MessagePreviewData),
    RoomEvent(RoomEventDraft),
}

impl EventPreview {
    pub fn resolve(
        self,
        sender_id: &str,
        sender_name: String,
        own_user_id: &str,
    ) -> MessagePreviewData {
        match self {
            Self::Message(preview) => preview,
            Self::RoomEvent(draft) => MessagePreviewData::RoomEvent {
                event: draft.into_data(sender_id, sender_name, own_user_id),
            },
        }
    }
}

/// A call shows in the room list by the notification that rang others in:
/// its memberships say nothing on their own of whether they started it.
fn call_of_notification(raw: &Raw<AnySyncTimelineEvent>) -> Option<Shown<'static>> {
    #[derive(Deserialize)]
    struct Notification {
        origin_server_ts: MilliSecondsSinceUnixEpoch,
        content: JsonObject,
    }
    let event: Notification = raw.deserialize_as_unchecked().ok()?;
    let invite = invite_of(&event.content, event.origin_server_ts)?;
    Some(Shown::Call {
        is_video: invite.intent == Some(CallIntent::Video),
    })
}

/// How `event`, which `raw` is the readable form of, previews. `None` for
/// what the timeline does not show either, like a message it hides by
/// `hide_unknown_msgtypes`.
///
/// `edit` is only asked for a message that shows, as reading what an edit
/// says takes parsing it: the walk for a room's preview passes many events
/// that show nothing.
pub fn event_preview<'a>(
    raw: &Raw<AnySyncTimelineEvent>,
    event: &AnySyncTimelineEvent,
    edit_in_effect: impl FnOnce() -> Option<AppliedEdit<'a>>,
    options: &PreviewOptions,
) -> Option<EventPreview> {
    let message_like = match event {
        AnySyncTimelineEvent::MessageLike(message_like) => message_like,
        AnySyncTimelineEvent::State(state) => {
            return sync_state_event(state).map(EventPreview::RoomEvent);
        }
    };
    let for_notification = options.audience == Audience::Notification;
    let edit;
    let shown = match message_like {
        AnySyncMessageLikeEvent::RoomMessage(SyncMessageLikeEvent::Original(message)) => {
            let msgtype = &message.content.msgtype;
            if matches!(msgtype, MessageType::VerificationRequest(_))
                || hides_msgtype(msgtype, options.hide_unknown_msgtypes)
            {
                return None;
            }
            edit = edit_in_effect();
            Shown::Message {
                msgtype: edit.as_ref().map_or(msgtype, |edit| &edit.new_msgtype),
                is_edited: edit.is_some(),
                hints: MediaPreviewHints::for_event(raw, edit.as_ref().map(|edit| edit.raw)),
            }
        }
        AnySyncMessageLikeEvent::Sticker(SyncMessageLikeEvent::Original(sticker)) => {
            Shown::Sticker(&sticker.content)
        }
        AnySyncMessageLikeEvent::RoomEncrypted(_) if for_notification => Shown::Encrypted,
        AnySyncMessageLikeEvent::CallInvite(_) | AnySyncMessageLikeEvent::CallNotify(_)
            if for_notification =>
        {
            Shown::IncomingCall
        }
        other if is_notification_type(&other.event_type().to_string()) => {
            if for_notification {
                Shown::IncomingCall
            } else {
                call_of_notification(raw)?
            }
        }
        other => Shown::Poll {
            question: poll_start_question(other)?,
        },
    };
    Some(EventPreview::Message(shown.preview()))
}

#[cfg(test)]
#[path = "preview_tests.rs"]
mod tests;
