//! Projection of Matrix timeline events into Dart-facing message models.

use crate::client::{
    media::animation::media_animation_hints,
    media::blurhash::{media_blurhash, valid_blurhash},
    messages::actions::{is_forwardable, message_type_supports_edit},
    messages::content::{
        MediaPreviewHints, VisualMedia, custom_formatted_body, duration_millis_u32,
        media_source_json, room_preview_from_msgtype, sticker_preview, visual_media,
    },
    messages::html::{displayed_formatted_body, is_plain_text_html},
    messages::poll_outcomes::{ResolvedPoll, resolve_poll},
    messages::reaction_shortcodes::reaction_group_shortcode,
    messages::redactions::chat_redaction,
    messages::spoilers::{
        MediaSpoiler, forget_pending_media_spoiler, media_spoiler_from_event_json,
        pending_media_spoiler, spoiler_safe_body,
    },
    timeline::room_events::{RoomEventDraft, membership_event, other_state_event, profile_event},
    timeline::unknown_msgtypes,
};
use crate::dto::{
    ChatMessageData, ChatMessageReactionData, ChatMessageReactionSenderData, ChatMessageSendState,
    ChatPollAnswerData, ChatPollData, ChatPollVoterData, ChatReadReceiptData, ChatReplyDetailsData,
    ChatTextKind, ChatThreadSummaryData, ChatVideoData, MessageContentKind, MessagePreviewData,
    RoomEventData, RoomMediaKind, ThreadEventPreviewData,
};
use matrix_sdk::{
    Room,
    ruma::{
        OwnedUserId, UserId,
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, MessageLikeEventType, StateEventType,
            SyncMessageLikeEvent,
            poll::start::PollKind,
            room::{
                MediaSource,
                message::{
                    FormattedBody, MessageType, Relation, sanitize::remove_plain_reply_fallback,
                },
            },
            sticker::StickerEventContent,
        },
        serde::Raw,
    },
};
use matrix_sdk_ui::timeline::{
    EmbeddedEvent, EventSendState, Message, Profile, ReactionInfo, ThreadSummary, TimelineDetails,
    TimelineEventItemId, TimelineItem, TimelineItemContent,
};
use std::collections::{BTreeSet, HashSet};

pub(in crate::client) async fn room_message_permissions(room: &Room) -> RoomMessagePermissions {
    match room.power_levels().await {
        Ok(power_levels) => {
            let own_user_id = room.own_user_id();
            RoomMessagePermissions {
                can_redact_own: power_levels.user_can_redact_own_event(own_user_id),
                can_redact_others: power_levels.user_can_redact_event_of_other(own_user_id),
                can_send_room_message: power_levels
                    .user_can_send_message(own_user_id, MessageLikeEventType::RoomMessage),
                can_pin: power_levels
                    .user_can_send_state(own_user_id, StateEventType::RoomPinnedEvents),
            }
        }
        Err(_) => RoomMessagePermissions {
            can_redact_own: true,
            can_redact_others: false,
            can_send_room_message: true,
            can_pin: false,
        },
    }
}

pub(in crate::client) fn timeline_item_is_visible_message(item: &TimelineItem) -> bool {
    let Some(event) = item.as_event() else {
        return false;
    };
    let content = event.content();
    if content
        .as_message()
        .is_some_and(timeline_message_is_visible)
        || content.is_sticker()
        || content.is_poll()
        || content.is_unable_to_decrypt()
        || content.is_redacted()
    {
        return true;
    }

    timeline_room_event(content).is_some()
}

fn timeline_message_is_visible(message: &Message) -> bool {
    !matches!(message.msgtype(), MessageType::VerificationRequest(_))
}

fn chat_thread_summary_data(summary: ThreadSummary) -> ChatThreadSummaryData {
    let latest_reply = match summary.latest_event {
        TimelineDetails::Ready(event) if !is_hidden_content(&event.content) => {
            Some(embedded_event_preview(&event))
        }
        _ => None,
    };
    ChatThreadSummaryData {
        num_replies: summary.num_replies,
        latest_reply,
    }
}

fn chat_reply_details(details: &TimelineDetails<Box<EmbeddedEvent>>) -> ChatReplyDetailsData {
    match details {
        TimelineDetails::Unavailable => ChatReplyDetailsData::Unavailable,
        TimelineDetails::Pending => ChatReplyDetailsData::Pending,
        TimelineDetails::Ready(event) => ChatReplyDetailsData::Ready {
            preview: Box::new(embedded_event_preview(event)),
        },
        TimelineDetails::Error(_) => ChatReplyDetailsData::Error,
    }
}

fn embedded_event_preview(event: &EmbeddedEvent) -> ThreadEventPreviewData {
    let event_id = match &event.identifier {
        TimelineEventItemId::EventId(event_id) => Some(event_id.to_string()),
        TimelineEventItemId::TransactionId(_) => None,
    };
    thread_event_preview(
        event_id,
        event.sender.as_str(),
        &event.sender_profile,
        Some(&event.content),
        event.timestamp.get().into(),
    )
}

/// A message the "Hide unknown events" setting keeps out of the timeline,
/// and so out of what previews it elsewhere.
pub(in crate::client) fn is_hidden_content(content: &TimelineItemContent) -> bool {
    content
        .as_message()
        .is_some_and(|message| unknown_msgtypes::hides(message.msgtype()))
}

/// Preview of an event shown outside the timeline, like the room list preview.
fn content_preview(content: &TimelineItemContent) -> MessagePreviewData {
    if let Some(message) = content.as_message() {
        room_preview_from_msgtype(
            message.msgtype(),
            message.is_edited(),
            &MediaPreviewHints::default(),
        )
    } else if let Some(poll) = content.as_poll() {
        MessagePreviewData::Poll {
            question: poll.results().question,
        }
    } else if content.is_unable_to_decrypt() {
        MessagePreviewData::UnableToDecrypt
    } else if content.is_redacted() {
        MessagePreviewData::Deleted
    } else if let Some(sticker) = content.as_sticker() {
        sticker_preview(sticker.content())
    } else {
        MessagePreviewData::Message
    }
}

pub(in crate::client) fn html_formatted_body(formatted: &FormattedBody) -> Option<String> {
    if formatted.format.as_str() == "org.matrix.custom.html" {
        Some(formatted.body.clone())
    } else {
        None
    }
}

fn timeline_room_event(content: &TimelineItemContent) -> Option<RoomEventDraft> {
    match content {
        TimelineItemContent::MembershipChange(change) => membership_event(change),
        TimelineItemContent::ProfileChange(change) => profile_event(change),
        TimelineItemContent::OtherState(state) => other_state_event(state.content()),
        _ => None,
    }
}
