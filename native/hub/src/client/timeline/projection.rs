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

#[derive(Clone, Copy, PartialEq)]
pub(in crate::client) struct RoomMessagePermissions {
    can_redact_own: bool,
    can_redact_others: bool,
    can_send_room_message: bool,
    pub(in crate::client) can_pin: bool,
}

struct MessageImagePreviewData {
    source: String,
    thumbnail_source: Option<String>,
    width: Option<u32>,
    height: Option<u32>,
    file_name: Option<String>,
    mime_type: Option<String>,
    size: Option<u64>,
}

struct MessageAudioPreviewData {
    source: String,
    mime_type: Option<String>,
    duration_millis: Option<u32>,
    size: Option<u64>,
    file_name: String,
    waveform: Vec<u32>,
    is_voice_message: bool,
}

struct MessageFilePreviewData {
    source: String,
    name: String,
    mime_type: Option<String>,
    size: Option<u64>,
}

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

pub(in crate::client) fn timeline_item_to_chat_message(
    item: &TimelineItem,
    permissions: RoomMessagePermissions,
    own_user_id: &UserId,
    pinned_event_ids: &HashSet<String>,
    send_queue_paused: bool,
) -> Option<ChatMessageData> {
    let event = item.as_event()?;
    let content = event.content();
    let sender_id = event.sender().to_string();
    let (sender_name, sender_avatar_url) =
        sender_name_and_avatar(&sender_id, event.sender_profile());
    let resolved_poll = content
        .as_poll()
        .map(|poll_state| resolve_poll(event.event_id(), &poll_state.results()));
    let mut room_event = None;
    let mut redaction = None;
    let (body, formatted_body, image_preview, audio_preview, file_preview, is_edited) =
        if let Some(message) = content.as_message() {
            if !timeline_message_is_visible(message) {
                return None;
            }
            message_body_and_media_previews(
                message.msgtype(),
                message.is_edited(),
                content.in_reply_to().is_some(),
            )
        } else if let Some(sticker) = content.as_sticker() {
            let sticker = sticker.content();
            (
                sticker.body.clone(),
                None,
                sticker_preview_data(sticker),
                None,
                None,
                false,
            )
        } else if let Some(poll) = &resolved_poll {
            (
                poll.content.question.clone(),
                None,
                None,
                None,
                None,
                poll.content.is_edited,
            )
        } else if content.is_unable_to_decrypt() {
            (String::new(), None, None, None, None, false)
        } else if content.is_redacted() {
            redaction = Some(chat_redaction(event, own_user_id));
            (String::new(), None, None, None, None, false)
        } else {
            let draft = timeline_room_event(content)?;
            room_event =
                Some(draft.into_data(&sender_id, sender_name.clone(), own_user_id.as_str()));
            (String::new(), None, None, None, None, false)
        };

    // Judged on the HTML as shown: the SDK's sanitizing alone leaves the source
    // of a `<script>`, which would pass for plain text.
    let formatted_body = formatted_body
        .map(|html| displayed_formatted_body(event, html))
        .filter(|html| !(is_edited && is_plain_text_html(html, &body)));
    let body = spoiler_safe_body(&body, formatted_body.as_deref());
    let media_spoiler = content
        .as_message()
        .and_then(|message| media_spoiler_for_event(event, message));

    // The SDK recycles the unique id when a local echo is replaced by its
    // remote echo, so the Dart list keeps the same keyed element instead of
    // remounting the bubble when the event id becomes known.
    let id = item.unique_id().0.clone();

    let event_id = event.event_id().map(ToString::to_string);
    let reactions = content
        .reactions()
        .map(|reactions| {
            reactions
                .iter()
                .filter(|(_, by_sender)| !by_sender.is_empty())
                .map(|(key, by_sender)| ChatMessageReactionData {
                    key: key.clone(),
                    shortcode: reaction_group_shortcode(key, by_sender.values()),
                    count: by_sender.len() as u32,
                    is_me: by_sender.contains_key(own_user_id),
                    senders: reaction_senders(by_sender, own_user_id),
                })
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let is_sticker = content.is_sticker();
    let is_system = !content.is_message()
        && !is_sticker
        && !content.is_poll()
        && !content.is_unable_to_decrypt();
    let can_delete = event_id.is_some()
        && !is_system
        && !content.is_redacted()
        && if event.is_own() {
            permissions.can_redact_own
        } else {
            permissions.can_redact_others
        };
    let is_poll = resolved_poll.is_some();
    let poll = resolved_poll
        .as_ref()
        .map(|poll| chat_poll_data(poll, own_user_id));
    // Changing the answers of a poll someone already voted in would turn
    // their vote into one for something else, so polls are only editable
    // until the first vote.
    let is_supported_edit_type = match &poll {
        Some(poll) => !poll.is_closed && !poll.has_votes,
        None => content
            .as_message()
            .is_some_and(|message| message_type_supports_edit(message.msgtype())),
    };
    let can_edit = event_id.is_some()
        && !is_system
        && !content.is_redacted()
        && permissions.can_send_room_message
        && is_supported_edit_type
        // Not `event.is_editable()`: it leaves out notices, which the spec and
        // `Timeline::edit` both allow to be replaced.
        && event.is_own();
    let can_forward = event_id.is_some() && is_forwardable(content);
    let is_pinned = event_id
        .as_ref()
        .is_some_and(|event_id| pinned_event_ids.contains(event_id));
    let can_pin = event_id.is_some() && !is_system && !content.is_redacted() && permissions.can_pin;
    let read_receipts = event
        .read_receipts()
        .iter()
        .filter(|(user_id, _)| user_id.as_str() != own_user_id.as_str())
        .map(|(user_id, receipt)| ChatReadReceiptData {
            user_id: user_id.to_string(),
            timestamp: receipt.ts.map(|ts| ts.get().into()),
        })
        .collect();
    let reply_to_event_id = reply_to_event_id(event);
    let media = content
        .as_message()
        .and_then(|message| visual_media(message.msgtype()));
    let blurhash = media.as_ref().and_then(|media| {
        media_blurhash(
            event
                .latest_edit_json()
                .into_iter()
                .chain(event.original_json()),
            media.info_blurhash,
        )
    });
    let image_blurhash = match (&media, content.as_sticker()) {
        (Some(media), _) if media.kind == RoomMediaKind::Image => blurhash.clone(),
        (_, Some(sticker)) => valid_blurhash(sticker.content().info.blurhash.as_deref()),
        _ => None,
    };
    let animation_hints = media.as_ref().map(|_| {
        media_animation_hints(
            event
                .latest_edit_json()
                .into_iter()
                .chain(event.original_json()),
        )
    });
    let image_is_animated = media
        .as_ref()
        .filter(|media| media.kind == RoomMediaKind::Image)
        .and(animation_hints)
        .and_then(|hints| hints.is_animated);
    let video = media.as_ref().and_then(|media| {
        video_data(
            media,
            blurhash.clone(),
            animation_hints.is_some_and(|hints| hints.loops),
        )
    });

    let preview = chat_message_preview(
        content,
        room_event.as_ref(),
        is_poll.then_some(body.as_str()),
        &MediaPreviewHints {
            is_spoiler: media_spoiler.is_some(),
            blurhash: blurhash.clone().or_else(|| image_blurhash.clone()),
        },
    );

    Some(ChatMessageData {
        id,
        event_id,
        is_system,
        sender_id,
        sender_name,
        sender_avatar_url,
        body,
        room_event,
        is_unable_to_decrypt: content.is_unable_to_decrypt(),
        redaction,
        formatted_body,
        text_kind: content.as_message().map_or(ChatTextKind::Text, |message| {
            chat_text_kind(message.msgtype())
        }),
        image_source: image_preview.as_ref().map(|image| image.source.clone()),
        image_thumbnail_source: image_preview
            .as_ref()
            .and_then(|image| image.thumbnail_source.clone()),
        image_blurhash,
        image_width: image_preview.as_ref().and_then(|image| image.width),
        image_height: image_preview.as_ref().and_then(|image| image.height),
        image_file_name: image_preview
            .as_ref()
            .and_then(|image| image.file_name.clone()),
        image_mime_type: image_preview
            .as_ref()
            .and_then(|image| image.mime_type.clone()),
        image_size: image_preview.and_then(|image| image.size),
        image_is_animated,
        is_sticker,
        is_spoiler: media_spoiler.is_some(),
        spoiler_reason: media_spoiler.and_then(|spoiler| spoiler.reason),
        audio_source: audio_preview.as_ref().map(|audio| audio.source.clone()),
        audio_mime_type: audio_preview
            .as_ref()
            .and_then(|audio| audio.mime_type.clone()),
        audio_duration_millis: audio_preview
            .as_ref()
            .and_then(|audio| audio.duration_millis),
        audio_size: audio_preview.as_ref().and_then(|audio| audio.size),
        audio_file_name: audio_preview.as_ref().map(|audio| audio.file_name.clone()),
        audio_waveform: audio_preview
            .as_ref()
            .map(|audio| audio.waveform.clone())
            .unwrap_or_default(),
        is_voice_message: audio_preview
            .as_ref()
            .is_some_and(|audio| audio.is_voice_message),
        file_source: file_preview.as_ref().map(|file| file.source.clone()),
        file_name: file_preview.as_ref().map(|file| file.name.clone()),
        file_mime_type: file_preview
            .as_ref()
            .and_then(|file| file.mime_type.clone()),
        file_size: file_preview.as_ref().and_then(|file| file.size),
        video,
        poll,
        timestamp_millis: event.timestamp().get().into(),
        is_me: event.is_own(),
        is_highlighted: !event.is_own() && event.is_highlighted(),
        content_kind: content
            .as_message()
            .and_then(|message| message_content_kind(message.msgtype())),
        can_delete,
        can_edit,
        can_forward,
        is_pinned,
        can_pin,
        is_edited,
        latest_edit_event_id: event
            .latest_edit_json()
            .and_then(|edit| edit.get_field::<String>("event_id").ok().flatten()),
        reactions,
        read_receipts,
        reply_details: reply_to_event_id
            .as_ref()
            .and(content.in_reply_to())
            .map(|in_reply_to| chat_reply_details(&in_reply_to.event)),
        reply_to_event_id,
        thread_summary: content.thread_summary().map(chat_thread_summary_data),
        send_state: event
            .send_state()
            .and_then(|state| chat_message_send_state(state, send_queue_paused)),
        transaction_id: event.transaction_id().map(ToString::to_string),
        preview,
    })
}

/// The own reaction first, then the others in the order they were sent, so
/// Dart can show the first few names without reordering every sender. The
/// SDK keeps senders in the order their reactions arrived, which for
/// back-paginated events need not be the order they were sent in.
fn reaction_senders<'a>(
    by_sender: impl IntoIterator<Item = (&'a OwnedUserId, &'a ReactionInfo)>,
    own_user_id: &UserId,
) -> Vec<ChatMessageReactionSenderData> {
    let mut senders = by_sender
        .into_iter()
        .map(|(user_id, info)| ChatMessageReactionSenderData {
            user_id: user_id.to_string(),
            timestamp: info.timestamp.get().into(),
            is_me: user_id == own_user_id,
        })
        .collect::<Vec<_>>();
    senders.sort_by_key(|sender| (!sender.is_me, sender.timestamp));
    senders
}

fn message_content_kind(msgtype: &MessageType) -> Option<MessageContentKind> {
    match msgtype {
        MessageType::Text(_)
        | MessageType::Notice(_)
        | MessageType::Emote(_)
        | MessageType::_Custom(_) => Some(MessageContentKind::Text),
        MessageType::Image(_) => Some(MessageContentKind::Image),
        MessageType::Video(_) => Some(MessageContentKind::Video),
        MessageType::Audio(audio) if audio.voice.is_some() => Some(MessageContentKind::Voice),
        MessageType::File(_) | MessageType::Audio(_) => Some(MessageContentKind::File),
        _ => None,
    }
}

fn video_data(
    media: &VisualMedia<'_>,
    blurhash: Option<String>,
    loops: bool,
) -> Option<ChatVideoData> {
    (media.kind == RoomMediaKind::Video).then(|| ChatVideoData {
        thumbnail_source: media.thumbnail_source.and_then(media_source_json),
        blurhash,
        duration_millis: media.duration_millis,
        width: media.width,
        height: media.height,
        loops,
    })
}

/// Must agree with the event cache scan in `rooms::latest_message`, which
/// previews rooms whose timeline is not open.
fn chat_message_preview(
    content: &TimelineItemContent,
    room_event: Option<&RoomEventData>,
    poll_question: Option<&str>,
    hints: &MediaPreviewHints,
) -> MessagePreviewData {
    if let Some(event) = room_event {
        return MessagePreviewData::RoomEvent {
            event: event.clone(),
        };
    }
    if content.is_unable_to_decrypt() {
        return MessagePreviewData::UnableToDecrypt;
    }
    if content.is_redacted() {
        return MessagePreviewData::Deleted;
    }
    if let Some(message) = content.as_message() {
        return room_preview_from_msgtype(message.msgtype(), message.is_edited(), hints);
    }
    if let Some(sticker) = content.as_sticker() {
        return sticker_preview(sticker.content());
    }
    if let Some(question) = poll_question {
        return MessagePreviewData::Poll {
            question: question.to_owned(),
        };
    }
    MessagePreviewData::Message
}

/// A recoverable failure keeps the request queued and the room's send queue
/// resumes on its own, so only a wedged request is shown as failed.
fn chat_message_send_state(
    state: &EventSendState,
    send_queue_paused: bool,
) -> Option<ChatMessageSendState> {
    match state {
        EventSendState::Sent { .. } => None,
        EventSendState::SendingFailed {
            is_recoverable: false,
            ..
        } => Some(ChatMessageSendState::Failed),
        EventSendState::NotSentYet { .. } | EventSendState::SendingFailed { .. } => {
            Some(if send_queue_paused {
                ChatMessageSendState::Waiting
            } else {
                ChatMessageSendState::Sending
            })
        }
    }
}

pub(in crate::client) fn sender_name_and_avatar(
    sender_id: &str,
    profile: &TimelineDetails<Profile>,
) -> (String, Option<String>) {
    match profile {
        TimelineDetails::Ready(profile) => (
            profile
                .display_name
                .clone()
                .unwrap_or_else(|| sender_id.to_owned()),
            profile.avatar_url.as_ref().map(ToString::to_string),
        ),
        _ => (sender_id.to_owned(), None),
    }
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

pub(in crate::client) fn thread_event_preview(
    event_id: Option<String>,
    sender_id: &str,
    sender_profile: &TimelineDetails<Profile>,
    content: Option<&TimelineItemContent>,
    timestamp_millis: i64,
) -> ThreadEventPreviewData {
    let (sender_name, sender_avatar_url) = sender_name_and_avatar(sender_id, sender_profile);
    ThreadEventPreviewData {
        event_id,
        sender_id: sender_id.to_owned(),
        sender_name,
        sender_avatar_url,
        preview: content.map_or(MessagePreviewData::Message, content_preview),
        timestamp_millis,
    }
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

/// `total_votes` counts voters, not selections, so a multiple choice voter
/// counts once. MSC3381 treats a kind it does not know as undisclosed, so
/// only a disclosed poll shows its results while open; until then counts and
/// voters stay in the hub, and only `has_votes` and the user's own choice
/// leave it.
fn chat_poll_data(poll: &ResolvedPoll, own_user_id: &UserId) -> ChatPollData {
    let hide_results_until_closed = !matches!(poll.content.kind(), PollKind::Disclosed);
    let results_visible = poll.is_closed || !hide_results_until_closed;
    let own_user_id = own_user_id.as_str();
    let answers = poll
        .content
        .answers
        .iter()
        .map(|answer| {
            let voters = poll
                .votes
                .get(&answer.id)
                .map(Vec::as_slice)
                .unwrap_or_default();
            ChatPollAnswerData {
                id: answer.id.clone(),
                text: answer.text.clone(),
                vote_count: results_visible.then_some(voters.len() as u32),
                is_selected: voters.iter().any(|user_id| user_id == own_user_id),
                voters: if results_visible {
                    poll_voters(voters, own_user_id)
                } else {
                    Vec::new()
                },
            }
        })
        .collect::<Vec<_>>();
    let voter_count = poll.votes.values().flatten().collect::<BTreeSet<_>>().len() as u32;

    ChatPollData {
        question: poll.content.question.clone(),
        answers,
        total_votes: results_visible.then_some(voter_count),
        has_votes: voter_count > 0,
        max_selections: u32::try_from(poll.content.max_selections).unwrap_or(1),
        hide_results_until_closed,
        results_visible,
        is_closed: poll.is_closed,
    }
}

fn poll_voters(voters: &[String], own_user_id: &str) -> Vec<ChatPollVoterData> {
    let mut voters = voters
        .iter()
        .map(|user_id| ChatPollVoterData {
            user_id: user_id.clone(),
            is_me: user_id == own_user_id,
        })
        .collect::<Vec<_>>();
    voters.sort_by_key(|voter| !voter.is_me);
    voters
}

/// Local echoes have no original JSON, so the SDK's parsed reply details are
/// preferred; the raw JSON still covers events whose content could not be
/// parsed as a message, e.g. ones that failed to decrypt.
fn reply_to_event_id(event: &matrix_sdk_ui::timeline::EventTimelineItem) -> Option<String> {
    if let Some(in_reply_to) = event.content().in_reply_to() {
        return Some(in_reply_to.event_id.to_string());
    }
    let raw_json_str = event.original_json()?.json().get();
    let json: serde_json::Value = serde_json::from_str(raw_json_str).ok()?;
    reply_to_event_id_from_event_json(&json)
}

/// Thread replies carry an `m.in_reply_to` to the previous thread event only
/// as a fallback for clients without thread support (`is_falling_back`); that
/// is not a reply the user chose to make.
fn reply_to_event_id_from_event_json(json: &serde_json::Value) -> Option<String> {
    let relates_to = json.get("content")?.get("m.relates_to")?;
    let is_thread_fallback = relates_to.get("rel_type").and_then(|value| value.as_str())
        == Some("m.thread")
        && relates_to
            .get("is_falling_back")
            .and_then(|value| value.as_bool())
            .unwrap_or(false);
    if is_thread_fallback {
        return None;
    }
    relates_to
        .get("m.in_reply_to")?
        .get("event_id")?
        .as_str()
        .map(String::from)
}

/// The spoiler flag belongs to the media, so it is read from the original
/// event: caption edits (ours included) rebuild the content without it.
fn media_spoiler_for_event(
    event: &matrix_sdk_ui::timeline::EventTimelineItem,
    message: &Message,
) -> Option<MediaSpoiler> {
    let source = match message.msgtype() {
        MessageType::Image(image) => &image.source,
        MessageType::Video(video) => &video.source,
        _ => return None,
    };
    let media_uri = match source {
        MediaSource::Plain(uri) => uri.to_string(),
        MediaSource::Encrypted(file) => file.url.to_string(),
    };
    match event.original_json() {
        Some(json) => {
            forget_pending_media_spoiler(&media_uri);
            media_spoiler_from_event_json(json.json().get())
        }
        None => pending_media_spoiler(&media_uri),
    }
}

fn message_body_and_media_previews(
    msgtype: &MessageType,
    is_edited: bool,
    is_reply: bool,
) -> (
    String,
    Option<String>,
    Option<MessageImagePreviewData>,
    Option<MessageAudioPreviewData>,
    Option<MessageFilePreviewData>,
    bool,
) {
    match msgtype {
        MessageType::Image(image) => {
            let body = image.caption().unwrap_or("").to_owned();
            let formatted_body = image.formatted_caption().and_then(html_formatted_body);
            (
                body,
                formatted_body,
                image_preview_data(msgtype),
                None,
                None,
                is_edited,
            )
        }
        MessageType::Audio(audio) => {
            let body = audio.caption().unwrap_or("").to_owned();
            let formatted_body = audio.formatted_caption().and_then(html_formatted_body);
            (
                body,
                formatted_body,
                None,
                audio_preview_data(audio),
                None,
                is_edited,
            )
        }
        MessageType::File(file) => (
            file.caption().unwrap_or("").to_owned(),
            file.formatted_caption().and_then(html_formatted_body),
            None,
            None,
            file_preview_data(file),
            is_edited,
        ),
        MessageType::Video(video) => (
            video.caption().unwrap_or("").to_owned(),
            video.formatted_caption().and_then(html_formatted_body),
            None,
            None,
            video_file_preview_data(msgtype),
            is_edited,
        ),
        MessageType::Text(text) => (
            text.body.clone(),
            text.formatted.as_ref().and_then(html_formatted_body),
            None,
            None,
            None,
            is_edited,
        ),
        MessageType::Notice(notice) => (
            notice.body.clone(),
            notice.formatted.as_ref().and_then(html_formatted_body),
            None,
            None,
            None,
            is_edited,
        ),
        MessageType::Emote(emote) => (
            emote.body.clone(),
            emote.formatted.as_ref().and_then(html_formatted_body),
            None,
            None,
            None,
            is_edited,
        ),
        // The SDK strips reply fallbacks from text, notice and emote bodies
        // only, so a reply of a custom msgtype still carries its own.
        other => (
            if is_reply {
                remove_plain_reply_fallback(msgtype.body()).to_owned()
            } else {
                msgtype.body().to_owned()
            },
            custom_formatted_body(other)
                .as_ref()
                .and_then(html_formatted_body),
            None,
            None,
            None,
            is_edited,
        ),
    }
}

/// A message the homeserver's `/search` found, as the search page lists it.
/// It is not part of any timeline, so it carries no reactions, receipts or
/// permissions; opening it loads it into a focused timeline. `None` for
/// anything but an original `m.room.message`, and for edits, whose original
/// is what the timeline shows.
pub(in crate::client) fn search_result_to_chat_message(
    raw: &Raw<AnySyncTimelineEvent>,
    sender_name: String,
    sender_avatar_url: Option<String>,
    own_user_id: &UserId,
) -> Option<ChatMessageData> {
    let AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(event),
    )) = raw.deserialize().ok()?
    else {
        return None;
    };
    let is_reply = match &event.content.relates_to {
        Some(Relation::Replacement(_)) => return None,
        Some(Relation::Reply { .. }) => true,
        // Falling back is what a thread client does to any message of a
        // thread, with no quote of what it points at.
        Some(Relation::Thread(thread)) => thread.in_reply_to.is_some() && !thread.is_falling_back,
        _ => false,
    };
    let msgtype = &event.content.msgtype;
    if matches!(msgtype, MessageType::VerificationRequest(_)) {
        return None;
    }
    let (body, formatted_body, image_preview, audio_preview, file_preview, _) =
        message_body_and_media_previews(msgtype, false, false);
    // Unlike the timeline, raw events still carry their reply fallback.
    let body = if is_reply {
        remove_plain_reply_fallback(&body).to_owned()
    } else {
        body
    };
    let body = spoiler_safe_body(&body, formatted_body.as_deref());
    let media = visual_media(msgtype);
    let media_spoiler = media
        .as_ref()
        .and_then(|_| media_spoiler_from_event_json(raw.json().get()));
    let blurhash = media
        .as_ref()
        .and_then(|media| media_blurhash([raw], media.info_blurhash));
    let animation_hints = media.as_ref().map(|_| media_animation_hints([raw]));
    let is_image = media
        .as_ref()
        .is_some_and(|media| media.kind == RoomMediaKind::Image);
    let video = media.as_ref().and_then(|media| {
        video_data(
            media,
            blurhash.clone(),
            animation_hints.is_some_and(|hints| hints.loops),
        )
    });
    let image_blurhash = blurhash.clone().filter(|_| is_image);
    let preview = room_preview_from_msgtype(
        msgtype,
        false,
        &MediaPreviewHints {
            is_spoiler: media_spoiler.is_some(),
            blurhash,
        },
    );
    let event_id = event.event_id.to_string();
    let sender_id = event.sender.to_string();

    Some(ChatMessageData {
        id: event_id.clone(),
        event_id: Some(event_id),
        is_system: false,
        is_me: event.sender == own_user_id,
        sender_id,
        sender_name,
        sender_avatar_url,
        body,
        room_event: None,
        is_unable_to_decrypt: false,
        redaction: None,
        // Search results show plain text only.
        formatted_body: None,
        text_kind: chat_text_kind(msgtype),
        image_source: image_preview.as_ref().map(|image| image.source.clone()),
        image_thumbnail_source: image_preview
            .as_ref()
            .and_then(|image| image.thumbnail_source.clone()),
        image_blurhash,
        image_width: image_preview.as_ref().and_then(|image| image.width),
        image_height: image_preview.as_ref().and_then(|image| image.height),
        image_file_name: image_preview
            .as_ref()
            .and_then(|image| image.file_name.clone()),
        image_mime_type: image_preview
            .as_ref()
            .and_then(|image| image.mime_type.clone()),
        image_size: image_preview.and_then(|image| image.size),
        image_is_animated: animation_hints
            .filter(|_| is_image)
            .and_then(|hints| hints.is_animated),
        is_sticker: false,
        is_spoiler: media_spoiler.is_some(),
        spoiler_reason: media_spoiler.and_then(|spoiler| spoiler.reason),
        audio_source: audio_preview.as_ref().map(|audio| audio.source.clone()),
        audio_mime_type: audio_preview
            .as_ref()
            .and_then(|audio| audio.mime_type.clone()),
        audio_duration_millis: audio_preview
            .as_ref()
            .and_then(|audio| audio.duration_millis),
        audio_size: audio_preview.as_ref().and_then(|audio| audio.size),
        audio_file_name: audio_preview.as_ref().map(|audio| audio.file_name.clone()),
        audio_waveform: audio_preview
            .as_ref()
            .map(|audio| audio.waveform.clone())
            .unwrap_or_default(),
        is_voice_message: audio_preview
            .as_ref()
            .is_some_and(|audio| audio.is_voice_message),
        file_source: file_preview.as_ref().map(|file| file.source.clone()),
        file_name: file_preview.as_ref().map(|file| file.name.clone()),
        file_mime_type: file_preview
            .as_ref()
            .and_then(|file| file.mime_type.clone()),
        file_size: file_preview.as_ref().and_then(|file| file.size),
        video,
        poll: None,
        timestamp_millis: event.origin_server_ts.get().into(),
        can_delete: false,
        can_edit: false,
        can_forward: false,
        is_pinned: false,
        can_pin: false,
        is_edited: false,
        latest_edit_event_id: None,
        reactions: Vec::new(),
        read_receipts: Vec::new(),
        reply_to_event_id: None,
        reply_details: None,
        thread_summary: None,
        send_state: None,
        transaction_id: None,
        preview,
        is_highlighted: false,
        content_kind: message_content_kind(msgtype),
    })
}

fn chat_text_kind(msgtype: &MessageType) -> ChatTextKind {
    match msgtype {
        MessageType::Notice(_) => ChatTextKind::Notice,
        MessageType::Emote(_) => ChatTextKind::Emote,
        _ => ChatTextKind::Text,
    }
}

pub(in crate::client) fn html_formatted_body(formatted: &FormattedBody) -> Option<String> {
    if formatted.format.as_str() == "org.matrix.custom.html" {
        Some(formatted.body.clone())
    } else {
        None
    }
}

fn image_preview_data(msgtype: &MessageType) -> Option<MessageImagePreviewData> {
    let media = visual_media(msgtype)?;
    Some(MessageImagePreviewData {
        source: media_source_json(media.source)?,
        thumbnail_source: media.thumbnail_source.and_then(media_source_json),
        width: media.width,
        height: media.height,
        file_name: Some(media.file_name.to_owned()),
        mime_type: media.mime_type.map(str::to_owned),
        size: media.size,
    })
}

/// Thumbnails would flatten animated stickers, so only the original is offered.
fn sticker_preview_data(sticker: &StickerEventContent) -> Option<MessageImagePreviewData> {
    let source = MediaSource::from(sticker.source.clone());
    Some(MessageImagePreviewData {
        source: serde_json::to_string(&source).ok()?,
        thumbnail_source: None,
        width: sticker
            .info
            .width
            .and_then(|width| u32::try_from(width).ok()),
        height: sticker
            .info
            .height
            .and_then(|height| u32::try_from(height).ok()),
        // A sticker's body describes it rather than naming a file.
        file_name: None,
        mime_type: sticker.info.mimetype.clone(),
        size: sticker.info.size.map(u64::from),
    })
}

fn audio_preview_data(
    audio: &matrix_sdk::ruma::events::room::message::AudioMessageEventContent,
) -> Option<MessageAudioPreviewData> {
    let info = audio.info.as_deref();
    let source = serde_json::to_string(&audio.source).ok()?;
    let info_duration_millis = info
        .and_then(|info| info.duration)
        .and_then(duration_millis_u32);
    let duration_millis = audio
        .audio
        .as_ref()
        .and_then(|details| duration_millis_u32(details.duration))
        .or(info_duration_millis);
    let size = info.and_then(|info| info.size).map(u64::from);
    let waveform = audio
        .audio
        .as_ref()
        .map(|details| {
            details
                .waveform
                .iter()
                .map(|amplitude| u32::try_from(amplitude.get()).unwrap_or(0))
                .collect()
        })
        .unwrap_or_default();

    Some(MessageAudioPreviewData {
        source,
        mime_type: info.and_then(|info| info.mimetype.clone()),
        duration_millis,
        size,
        file_name: audio.filename().to_owned(),
        waveform,
        is_voice_message: audio.voice.is_some(),
    })
}

fn file_preview_data(
    file: &matrix_sdk::ruma::events::room::message::FileMessageEventContent,
) -> Option<MessageFilePreviewData> {
    let info = file.info.as_deref();
    Some(MessageFilePreviewData {
        source: serde_json::to_string(&file.source).ok()?,
        name: file.filename().to_owned(),
        mime_type: info.and_then(|info| info.mimetype.clone()),
        size: info.and_then(|info| info.size).map(u64::from),
    })
}

/// Videos have no inline player yet, so they are offered as a downloadable
/// file alongside their caption.
fn video_file_preview_data(msgtype: &MessageType) -> Option<MessageFilePreviewData> {
    let media = visual_media(msgtype)?;
    Some(MessageFilePreviewData {
        source: media_source_json(media.source)?,
        name: media.file_name.to_owned(),
        mime_type: media.mime_type.map(str::to_owned),
        size: media.size,
    })
}

fn timeline_room_event(content: &TimelineItemContent) -> Option<RoomEventDraft> {
    match content {
        TimelineItemContent::MembershipChange(change) => membership_event(change),
        TimelineItemContent::ProfileChange(change) => profile_event(change),
        TimelineItemContent::OtherState(state) => other_state_event(state.content()),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::{
        chat_message_send_state, image_preview_data, media_blurhash, message_content_kind,
        reaction_senders, reply_to_event_id_from_event_json, video_data, visual_media,
    };
    use crate::client::testing::homeserver::{OWN_USER_ID, ROOM_ID, synced_client};
    use crate::client::timeline::track_live_timeline_for_test;
    use crate::dto::ChatMessageSendState;
    use crate::dto::{ChatTextKind, ChatVideoData, MessageContentKind, MessagePreviewData};
    use matrix_sdk::ruma::events::room::message::MessageType;
    use matrix_sdk::ruma::{OwnedEventId, RoomId};
    use matrix_sdk_ui::timeline::EventSendState;
    use serde_json::json;
    use std::sync::Arc;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn search_result(content: serde_json::Value) -> Option<crate::dto::ChatMessageData> {
        let raw = matrix_sdk::ruma::serde::Raw::from_json(
            serde_json::value::to_raw_value(&json!({
                "type": "m.room.message",
                "event_id": "$found",
                "sender": "@bob:localhost",
                "origin_server_ts": 1_700_000_000_000_u64,
                "room_id": "!room:localhost",
                "content": content,
            }))
            .ok()?,
        );
        super::search_result_to_chat_message(
            &raw,
            "Bob".to_owned(),
            None,
            matrix_sdk::ruma::user_id!("@alice:localhost"),
        )
    }

    #[test]
    fn search_result_projects_a_text_message() {
        let Some(message) = search_result(json!({ "msgtype": "m.text", "body": "你好 world" }))
        else {
            panic!("a text message is a result");
        };
        assert_eq!(message.id, "$found");
        assert_eq!(message.event_id.as_deref(), Some("$found"));
        assert_eq!(message.body, "你好 world");
        assert_eq!(message.sender_name, "Bob");
        assert_eq!(message.timestamp_millis, 1_700_000_000_000);
        assert_eq!(message.content_kind, Some(MessageContentKind::Text));
        assert!(!message.is_me);
    }

    #[test]
    fn search_result_drops_the_reply_fallback() {
        let Some(message) = search_result(json!({
            "msgtype": "m.text",
            "body": "> <@carol:localhost> quoted\n\nanswer",
            "m.relates_to": { "m.in_reply_to": { "event_id": "$quoted" } },
        })) else {
            panic!("a reply is a result");
        };
        assert_eq!(message.body, "answer");
    }

    #[test]
    fn search_result_drops_the_reply_fallback_of_a_reply_in_a_thread() {
        let Some(message) = search_result(json!({
            "msgtype": "m.text",
            "body": "> <@carol:localhost> quoted\n\nanswer",
            "m.relates_to": {
                "rel_type": "m.thread",
                "event_id": "$root",
                "is_falling_back": false,
                "m.in_reply_to": { "event_id": "$quoted" },
            },
        })) else {
            panic!("a reply in a thread is a result");
        };
        assert_eq!(message.body, "answer");
    }

    #[test]
    fn search_result_keeps_a_quote_of_a_message_only_falling_back_to_a_reply() {
        let Some(message) = search_result(json!({
            "msgtype": "m.text",
            "body": "> <@carol:localhost> my own quote\n\nanswer",
            "m.relates_to": {
                "rel_type": "m.thread",
                "event_id": "$root",
                "is_falling_back": true,
                "m.in_reply_to": { "event_id": "$previous" },
            },
        })) else {
            panic!("a message in a thread is a result");
        };
        assert_eq!(message.body, "> <@carol:localhost> my own quote\n\nanswer");
    }

    #[test]
    fn search_result_skips_edits() {
        let edit = search_result(json!({
            "msgtype": "m.text",
            "body": "* fixed",
            "m.new_content": { "msgtype": "m.text", "body": "fixed" },
            "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
        }));
        assert!(edit.is_none());
    }

    #[test]
    fn search_result_keeps_media_kind_and_file_name() {
        let Some(message) = search_result(json!({
            "msgtype": "m.file",
            "body": "report.pdf",
            "url": "mxc://localhost/report",
        })) else {
            panic!("a file is a result");
        };
        assert_eq!(message.content_kind, Some(MessageContentKind::File));
        assert_eq!(message.file_name.as_deref(), Some("report.pdf"));
    }

    #[test]
    fn reaction_senders_put_the_own_user_first_then_order_by_time() -> TestResult {
        use matrix_sdk::ruma::{MilliSecondsSinceUnixEpoch, OwnedUserId, UInt, UserId};
        use matrix_sdk_ui::timeline::{ReactionInfo, ReactionStatus};

        let reaction = |millis: u32| -> Result<ReactionInfo, matrix_sdk::ruma::IdParseError> {
            Ok(ReactionInfo {
                timestamp: MilliSecondsSinceUnixEpoch(UInt::from(millis)),
                status: ReactionStatus::RemoteToRemote(OwnedEventId::try_from(format!(
                    "$r{millis}"
                ))?),
            })
        };
        let own: OwnedUserId = UserId::parse(OWN_USER_ID)?;
        let late: OwnedUserId = UserId::parse("@late:localhost")?;
        let early: OwnedUserId = UserId::parse("@early:localhost")?;
        let by_sender = [
            (late, reaction(30)?),
            (own.clone(), reaction(20)?),
            (early, reaction(10)?),
        ];

        let senders = reaction_senders(by_sender.iter().map(|(user, info)| (user, info)), &own);

        let order = senders
            .iter()
            .map(|sender| (sender.user_id.as_str(), sender.timestamp, sender.is_me))
            .collect::<Vec<_>>();
        assert_eq!(
            order,
            [
                (OWN_USER_ID, 20, true),
                ("@early:localhost", 10, false),
                ("@late:localhost", 30, false)
            ]
        );
        Ok(())
    }

    #[test]
    fn plain_reply_is_kept() {
        let event = json!({"content": {"m.relates_to": {"m.in_reply_to": {"event_id": "$a"}}}});
        assert_eq!(
            reply_to_event_id_from_event_json(&event).as_deref(),
            Some("$a")
        );
    }

    #[test]
    fn thread_fallback_reply_is_ignored() {
        let event = json!({"content": {"m.relates_to": {
            "rel_type": "m.thread",
            "event_id": "$root",
            "is_falling_back": true,
            "m.in_reply_to": {"event_id": "$previous"},
        }}});
        assert_eq!(reply_to_event_id_from_event_json(&event), None);
    }

    #[test]
    fn explicit_reply_within_thread_is_kept() {
        let event = json!({"content": {"m.relates_to": {
            "rel_type": "m.thread",
            "event_id": "$root",
            "is_falling_back": false,
            "m.in_reply_to": {"event_id": "$quoted"},
        }}});
        assert_eq!(
            reply_to_event_id_from_event_json(&event).as_deref(),
            Some("$quoted")
        );
    }

    fn sending_failed(is_recoverable: bool) -> EventSendState {
        EventSendState::SendingFailed {
            error: Arc::new(matrix_sdk::Error::ConcurrentRequestFailed),
            is_recoverable,
        }
    }

    #[test]
    fn local_echoes_in_a_paused_queue_are_waiting() {
        let not_sent_yet = EventSendState::NotSentYet { progress: None };
        assert_eq!(
            chat_message_send_state(&not_sent_yet, false),
            Some(ChatMessageSendState::Sending)
        );
        assert_eq!(
            chat_message_send_state(&not_sent_yet, true),
            Some(ChatMessageSendState::Waiting)
        );
    }

    #[test]
    fn only_wedged_requests_read_as_failed() {
        assert_eq!(
            chat_message_send_state(&sending_failed(true), true),
            Some(ChatMessageSendState::Waiting)
        );
        assert_eq!(
            chat_message_send_state(&sending_failed(true), false),
            Some(ChatMessageSendState::Sending)
        );
        for paused in [false, true] {
            assert_eq!(
                chat_message_send_state(&sending_failed(false), paused),
                Some(ChatMessageSendState::Failed)
            );
        }
    }

    #[test]
    fn sent_events_have_no_send_state() -> TestResult {
        let sent = EventSendState::Sent {
            event_id: OwnedEventId::try_from("$sent:localhost")?,
        };
        assert_eq!(chat_message_send_state(&sent, true), None);
        Ok(())
    }

    #[test]
    fn search_kinds_follow_the_msgtype() {
        let kind = |msgtype: &str| {
            let data = serde_json::json!({ "url": "mxc://localhost/media", "geo_uri": "geo:0,0" });
            let Some(data) = data.as_object().cloned() else {
                panic!("the data should be an object");
            };
            let Ok(msgtype) = MessageType::new(msgtype, "body".to_owned(), data) else {
                panic!("the msgtype should parse");
            };
            message_content_kind(&msgtype)
        };
        assert_eq!(kind("m.text"), Some(MessageContentKind::Text));
        assert_eq!(kind("m.notice"), Some(MessageContentKind::Text));
        assert_eq!(kind("m.emote"), Some(MessageContentKind::Text));
        assert_eq!(kind("m.image"), Some(MessageContentKind::Image));
        assert_eq!(kind("m.video"), Some(MessageContentKind::Video));
        assert_eq!(kind("m.file"), Some(MessageContentKind::File));
        assert_eq!(kind("m.audio"), Some(MessageContentKind::File));
        assert_eq!(kind("m.location"), None);
        assert_eq!(kind("org.example.weather"), Some(MessageContentKind::Text));
    }

    #[test]
    fn only_audio_marked_as_voice_is_a_voice_message() {
        let audio = |extra: serde_json::Value| {
            let mut data = serde_json::json!({ "url": "mxc://localhost/audio" });
            if let (Some(data), Some(extra)) = (data.as_object_mut(), extra.as_object()) {
                data.extend(extra.clone());
            }
            let Some(data) = data.as_object().cloned() else {
                panic!("the data should be an object");
            };
            let Ok(msgtype) = MessageType::new("m.audio", "clip.ogg".to_owned(), data) else {
                panic!("the msgtype should parse");
            };
            message_content_kind(&msgtype)
        };
        assert_eq!(
            audio(
                json!({ "org.matrix.msc1767.audio": { "duration": 1200 }, "org.matrix.msc3245.voice": {} })
            ),
            Some(MessageContentKind::Voice)
        );
        assert_eq!(
            audio(json!({ "org.matrix.msc1767.audio": { "duration": 1200 } })),
            Some(MessageContentKind::File)
        );
        assert_eq!(audio(json!({})), Some(MessageContentKind::File));
    }

    fn video_msgtype(info: serde_json::Value) -> MessageType {
        let data = json!({ "url": "mxc://localhost/video", "info": info });
        let Some(data) = data.as_object().cloned() else {
            panic!("the data should be an object");
        };
        let Ok(msgtype) = MessageType::new("m.video", "clip.mp4".to_owned(), data) else {
            panic!("the msgtype should parse");
        };
        msgtype
    }

    #[test]
    fn videos_carry_their_thumbnail_blurhash_duration_and_size() {
        let msgtype = video_msgtype(json!({
            "duration": 83_000,
            "w": 1280,
            "h": 720,
            "thumbnail_url": "mxc://localhost/still",
            "xyz.amorgan.blurhash": "LEHV6nWB2yk8pyo0adR*.7kCMdnj",
        }));
        assert_eq!(
            visual_media(&msgtype).and_then(|media| {
                video_data(&media, media_blurhash([], media.info_blurhash), false)
            }),
            Some(ChatVideoData {
                thumbnail_source: Some(r#"{"url":"mxc://localhost/still"}"#.to_owned()),
                blurhash: Some("LEHV6nWB2yk8pyo0adR*.7kCMdnj".to_owned()),
                duration_millis: Some(83_000),
                width: Some(1280),
                height: Some(720),
                loops: false,
            })
        );
    }

    #[test]
    fn images_carry_what_saving_them_needs() {
        let data = json!({
            "url": "mxc://localhost/image",
            "filename": "sunset.jpg",
            "info": { "mimetype": "image/jpeg", "size": 2048 },
        });
        let Some(data) = data.as_object().cloned() else {
            panic!("the data should be an object");
        };
        let Ok(msgtype) = MessageType::new("m.image", "A caption".to_owned(), data) else {
            panic!("the msgtype should parse");
        };
        let Some(image) = image_preview_data(&msgtype) else {
            panic!("an image should have preview data");
        };
        assert_eq!(image.file_name.as_deref(), Some("sunset.jpg"));
        assert_eq!(image.mime_type.as_deref(), Some("image/jpeg"));
        assert_eq!(image.size, Some(2048));
    }

    #[test]
    fn only_videos_have_video_data() {
        let Ok(msgtype) = MessageType::new(
            "m.image",
            "photo.png".to_owned(),
            serde_json::Map::from_iter([("url".to_owned(), json!("mxc://localhost/image"))]),
        ) else {
            panic!("the msgtype should parse");
        };
        assert_eq!(
            visual_media(&msgtype).and_then(|media| video_data(&media, None, false)),
            None
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_video_preview_shows_the_blurhash_only_the_event_json_carries() {
        const BLURHASH: &str = "LEHV6nWB2yk8pyo0adR*.7kCMdnj";
        let video = json!({
            "type": "m.room.message",
            "sender": OWN_USER_ID,
            "event_id": "$video",
            "origin_server_ts": 10,
            "content": {
                "msgtype": "m.video",
                "body": "clip.mp4",
                "url": "mxc://localhost/video",
                "info": { "thumbnail_url": "mxc://localhost/still", "blurhash": BLURHASH },
            },
        });
        let client = synced_client(vec![video], || json!({ "chunk": [], "start": "p0" })).await;
        let Some(room) = RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            panic!("the synced room is missing");
        };
        let room_timeline = track_live_timeline_for_test(&room).await;
        room_timeline.flush_projection().await;
        let messages = room_timeline.messages.read().await;
        let Some(message) = messages
            .iter()
            .find(|message| message.event_id.as_deref() == Some("$video"))
        else {
            panic!("the video should be projected");
        };
        let MessagePreviewData::Video {
            thumbnail: Some(thumbnail),
            ..
        } = &message.preview
        else {
            panic!(
                "the preview should be a video with a thumbnail: {:?}",
                message.preview
            );
        };
        assert_eq!(thumbnail.blurhash.as_deref(), Some(BLURHASH));
        assert_eq!(
            message
                .video
                .as_ref()
                .and_then(|video| video.blurhash.as_deref()),
            Some(BLURHASH)
        );
    }
    #[tokio::test(flavor = "current_thread")]
    async fn messages_of_unknown_types_show_their_body_and_html() {
        let message = |event_id: &str, ts: u64, content: serde_json::Value| {
            json!({
                "type": "m.room.message",
                "sender": OWN_USER_ID,
                "event_id": event_id,
                "origin_server_ts": ts,
                "content": content,
            })
        };
        let events = vec![
            message(
                "$weather",
                10,
                json!({
                    "msgtype": "org.example.weather",
                    "body": "Sunny, 21 °C",
                    "format": "org.matrix.custom.html",
                    "formatted_body": "<b>Sunny</b>, 21 °C",
                }),
            ),
            message(
                "$weather-edit",
                20,
                json!({
                    "msgtype": "org.example.weather",
                    "body": "* Rainy",
                    "m.new_content": {
                        "msgtype": "org.example.weather",
                        "body": "Rainy",
                        "format": "org.matrix.custom.html",
                        "formatted_body": "<i>Rainy</i>",
                    },
                    "m.relates_to": { "rel_type": "m.replace", "event_id": "$weather" },
                }),
            ),
            message(
                "$forecast",
                30,
                json!({ "msgtype": "org.example.forecast", "body": "Dry" }),
            ),
            message(
                "$forecast-reply",
                40,
                json!({
                    "msgtype": "org.example.forecast",
                    "body": "> <@bob:localhost> Dry\n\nWet",
                    "m.relates_to": { "m.in_reply_to": { "event_id": "$forecast" } },
                }),
            ),
        ];
        let client = synced_client(events, || json!({ "chunk": [], "start": "p0" })).await;
        let Some(room) = RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            panic!("the synced room is missing");
        };
        let room_timeline = track_live_timeline_for_test(&room).await;
        room_timeline.flush_projection().await;
        let messages = room_timeline.messages.read().await;
        let shown = messages
            .iter()
            .filter(|message| message.event_id.is_some())
            .collect::<Vec<_>>();
        let event_ids = shown
            .iter()
            .filter_map(|message| message.event_id.as_deref())
            .collect::<Vec<_>>();
        assert_eq!(event_ids, ["$weather", "$forecast", "$forecast-reply"]);

        let weather = shown[0];
        assert_eq!(weather.body, "Rainy");
        assert_eq!(weather.formatted_body.as_deref(), Some("<i>Rainy</i>"));
        assert!(weather.is_edited);
        assert_eq!(weather.content_kind, Some(MessageContentKind::Text));
        assert_eq!(
            shown[1].preview,
            MessagePreviewData::Text {
                body: "Dry".to_owned(),
                spans: Vec::new(),
                is_emote: false,
            }
        );
        assert_eq!(shown[2].body, "Wet");
    }
    #[tokio::test(flavor = "current_thread")]
    async fn emotes_and_notices_keep_their_msgtype() {
        let message = |event_id: &str, ts: u64, content: serde_json::Value| {
            json!({
                "type": "m.room.message",
                "sender": OWN_USER_ID,
                "event_id": event_id,
                "origin_server_ts": ts,
                "content": content,
            })
        };
        let events = vec![
            message(
                "$emote",
                10,
                json!({ "msgtype": "m.emote", "body": "waves" }),
            ),
            message(
                "$notice",
                20,
                json!({ "msgtype": "m.notice", "body": "Build passed" }),
            ),
            message(
                "$text",
                30,
                json!({ "msgtype": "m.text", "body": "Thanks" }),
            ),
        ];
        let client = synced_client(events, || json!({ "chunk": [], "start": "p0" })).await;
        let Some(room) = RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            panic!("the synced room is missing");
        };
        let room_timeline = track_live_timeline_for_test(&room).await;
        room_timeline.flush_projection().await;
        let messages = room_timeline.messages.read().await;
        let kinds = messages
            .iter()
            .filter_map(|message| Some((message.event_id.as_deref()?, message.text_kind)))
            .collect::<Vec<_>>();
        assert_eq!(
            kinds,
            [
                ("$emote", ChatTextKind::Emote),
                ("$notice", ChatTextKind::Notice),
                ("$text", ChatTextKind::Text),
            ]
        );
        let Some(emote) = messages
            .iter()
            .find(|message| message.event_id.as_deref() == Some("$emote"))
        else {
            panic!("the emote should be projected");
        };
        assert_eq!(emote.body, "waves");
        assert_eq!(
            emote.preview,
            MessagePreviewData::Text {
                body: "waves".to_owned(),
                spans: Vec::new(),
                is_emote: true,
            }
        );
    }
}
