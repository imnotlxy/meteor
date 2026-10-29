//! Projection of Matrix timeline events into Dart-facing message models.

use super::{
    blurhash::{blurhash_from_raw_event, valid_blurhash},
    messages::{is_forwardable, message_type_supports_edit},
    reaction_shortcodes::reaction_group_shortcode,
    room_latest_message::room_preview_from_msgtype,
    spoilers::{
        MediaSpoiler, forget_pending_media_spoiler, media_spoiler_from_event_json,
        pending_media_spoiler, spoiler_safe_body,
    },
};
use crate::dto::{
    ChatMessageData, ChatMessageReactionData, ChatMessageSendState, ChatPollAnswerData,
    ChatPollData, ChatThreadSummaryData, ThreadEventPreviewData,
};
use matrix_sdk::{
    Room,
    ruma::{
        UserId,
        events::{
            MessageLikeEventType, StateEventType,
            poll::start::PollKind,
            room::{
                MediaSource,
                message::{FormattedBody, MessageType},
            },
            sticker::StickerEventContent,
        },
    },
};
use matrix_sdk_ui::timeline::{
    EmbeddedEvent, EventSendState, Message, Profile, RoomPinnedEventsChange, ThreadSummary,
    TimelineDetails, TimelineEventItemId, TimelineItem, TimelineItemContent,
};
use std::{
    collections::{BTreeSet, HashMap, HashSet},
    sync::Arc,
    time::Duration,
};

#[derive(Clone, Copy, PartialEq)]
pub(super) struct RoomMessagePermissions {
    can_redact_own: bool,
    can_redact_others: bool,
    can_send_room_message: bool,
    pub(super) can_pin: bool,
}

struct MessageImagePreviewData {
    source: String,
    thumbnail_source: Option<String>,
    blurhash: Option<String>,
    width: Option<u32>,
    height: Option<u32>,
}

struct MessageAudioPreviewData {
    source: String,
    mime_type: Option<String>,
    duration_millis: Option<u32>,
    size: Option<u64>,
    waveform: Vec<u32>,
    is_voice_message: bool,
}

struct MessageFilePreviewData {
    source: String,
    name: String,
    mime_type: Option<String>,
    size: Option<u64>,
}

#[derive(Clone)]
struct PollAnswerPreviewData {
    id: String,
    text: String,
}

#[derive(Clone)]
struct PollPreviewData {
    question: String,
    answers: Vec<PollAnswerPreviewData>,
    max_selections: u32,
}

#[derive(Default)]
pub(super) struct PollResultData {
    counts_by_answer_id: HashMap<String, u32>,
    selections_by_sender: HashMap<String, Vec<String>>,
}

pub(super) async fn room_message_permissions(room: &Room) -> RoomMessagePermissions {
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

pub(super) fn timeline_item_is_visible_message(item: &TimelineItem) -> bool {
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
        || poll_preview_from_event(event).is_some()
    {
        return true;
    }

    let sender_id = event.sender().to_string();
    timeline_item_to_system_message(content, &sender_id).is_some()
}

fn timeline_message_is_visible(message: &Message) -> bool {
    !matches!(message.msgtype(), MessageType::VerificationRequest(_))
}

pub(super) fn timeline_item_is_poll_related(item: &TimelineItem) -> bool {
    let Some(event) = item.as_event() else {
        return false;
    };
    event.content().is_poll()
        || poll_preview_from_event(event).is_some()
        || poll_response_from_event(event).is_some()
        || poll_end_from_event(event)
}

pub(super) fn timeline_item_to_chat_message(
    item: &TimelineItem,
    permissions: RoomMessagePermissions,
    own_user_id: &UserId,
    poll_results: &HashMap<String, PollResultData>,
    pinned_event_ids: &HashSet<String>,
    send_queue_paused: bool,
) -> Option<ChatMessageData> {
    let event = item.as_event()?;
    let content = event.content();
    let sender_id = event.sender().to_string();
    let (sender_name, sender_avatar_url) =
        sender_name_and_avatar(&sender_id, event.sender_profile());
    let poll_state = content.as_poll();
    let poll_preview = poll_preview_from_event(event);
    let (body, formatted_body, image_preview, audio_preview, file_preview, is_edited) =
        if let Some(message) = content.as_message() {
            if !timeline_message_is_visible(message) {
                return None;
            }
            message_body_and_media_previews(message)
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
        } else if let Some(poll_state) = poll_state {
            (
                poll_state.results().question,
                None,
                None,
                None,
                None,
                poll_state.is_edit(),
            )
        } else if let Some(poll_preview) = poll_preview.as_ref() {
            (poll_preview.question.clone(), None, None, None, None, false)
        } else if content.is_unable_to_decrypt() {
            (
                "Unable to decrypt message".to_string(),
                None,
                None,
                None,
                None,
                false,
            )
        } else if let Some(system_message) = timeline_item_to_system_message(content, &sender_name)
        {
            (system_message, None, None, None, None, false)
        } else {
            return None;
        };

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
    let is_supported_edit_type = content
        .as_message()
        .is_some_and(|message| message_type_supports_edit(message.msgtype()));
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
    let read_receipt_user_ids = event
        .read_receipts()
        .keys()
        .filter(|user_id| user_id.as_str() != own_user_id.as_str())
        .map(ToString::to_string)
        .collect();
    let reply_to_event_id = reply_to_event_id(event);
    let poll = poll_state
        .map(|poll_state| chat_poll_data_from_state(poll_state, own_user_id))
        .or_else(|| {
            poll_preview.and_then(|poll_preview| {
                event_id.as_deref().map(|event_id| {
                    chat_poll_data(event_id, poll_preview, poll_results, own_user_id)
                })
            })
        });
    // Ruma only parses the unstable field, so the stable one needs the raw
    // event; it is consulted only for images that lack the unstable field.
    let image_blurhash = image_preview.as_ref().and_then(|image| {
        image.blurhash.clone().or_else(|| {
            event
                .latest_edit_json()
                .and_then(blurhash_from_raw_event)
                .or_else(|| event.original_json().and_then(blurhash_from_raw_event))
        })
    });

    Some(ChatMessageData {
        id,
        event_id,
        is_system,
        sender_id,
        sender_name,
        sender_avatar_url,
        body,
        formatted_body,
        image_source: image_preview.as_ref().map(|image| image.source.clone()),
        image_thumbnail_source: image_preview
            .as_ref()
            .and_then(|image| image.thumbnail_source.clone()),
        image_blurhash,
        image_width: image_preview.as_ref().and_then(|image| image.width),
        image_height: image_preview.and_then(|image| image.height),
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
        poll,
        timestamp_millis: event.timestamp().get().into(),
        is_me: event.is_own(),
        can_delete,
        can_edit,
        can_forward,
        is_pinned,
        can_pin,
        is_edited,
        reactions,
        read_receipt_user_ids,
        reply_to_event_id,
        thread_summary: content.thread_summary().map(chat_thread_summary_data),
        send_state: event
            .send_state()
            .and_then(|state| chat_message_send_state(state, send_queue_paused)),
        transaction_id: event.transaction_id().map(ToString::to_string),
    })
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

pub(super) fn sender_name_and_avatar(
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
        TimelineDetails::Ready(event) => Some(embedded_event_preview(&event)),
        _ => None,
    };
    ChatThreadSummaryData {
        num_replies: summary.num_replies,
        latest_reply,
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

pub(super) fn thread_event_preview(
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
        body: content.map_or_else(|| "Message".to_owned(), content_preview_text),
        timestamp_millis,
    }
}

/// Single-line text for an event shown outside the timeline, worded like the
/// room list preview.
fn content_preview_text(content: &TimelineItemContent) -> String {
    if let Some(message) = content.as_message() {
        room_preview_from_msgtype(message.msgtype(), message.is_edited())
    } else if let Some(poll) = content.as_poll() {
        format!("Poll: {}", poll.results().question)
    } else if content.is_unable_to_decrypt() {
        "Unable to decrypt message".to_owned()
    } else if content.is_redacted() {
        "Message deleted".to_owned()
    } else if content.as_sticker().is_some() {
        "Sticker".to_owned()
    } else {
        "Message".to_owned()
    }
}

fn chat_poll_data_from_state(
    poll_state: &matrix_sdk_ui::timeline::PollState,
    own_user_id: &UserId,
) -> ChatPollData {
    let result = poll_state.results();
    let own_user_id = own_user_id.as_str();
    let answers = result
        .answers
        .into_iter()
        .map(|answer| {
            let voters = result.votes.get(&answer.id).cloned().unwrap_or_default();
            ChatPollAnswerData {
                id: answer.id,
                text: answer.text,
                vote_count: voters.len() as u32,
                is_selected: voters.iter().any(|user_id| user_id == own_user_id),
            }
        })
        .collect::<Vec<_>>();
    let total_votes = result
        .votes
        .values()
        .flat_map(|voters| voters.iter())
        .collect::<BTreeSet<_>>()
        .len() as u32;

    let is_closed = result.end_time.is_some();
    let results_visible = is_closed || matches!(result.kind, PollKind::Disclosed);

    ChatPollData {
        question: result.question,
        answers,
        total_votes,
        max_selections: u32::try_from(result.max_selections).unwrap_or(1),
        results_visible,
        is_closed,
    }
}

pub(super) fn poll_results_from_timeline_items(
    items: &[Arc<TimelineItem>],
) -> HashMap<String, PollResultData> {
    let mut selections_by_poll_and_sender: HashMap<String, HashMap<String, Vec<String>>> =
        HashMap::new();

    for item in items {
        let Some(event) = item.as_event() else {
            continue;
        };
        let Some((poll_event_id, selections)) = poll_response_from_event(event) else {
            continue;
        };
        if selections.is_empty() {
            continue;
        }
        selections_by_poll_and_sender
            .entry(poll_event_id)
            .or_default()
            .insert(event.sender().to_string(), selections);
    }

    selections_by_poll_and_sender
        .into_iter()
        .map(|(poll_event_id, selections_by_sender)| {
            let mut counts_by_answer_id = HashMap::new();
            for selections in selections_by_sender.values() {
                for answer_id in selections {
                    *counts_by_answer_id.entry(answer_id.clone()).or_insert(0) += 1;
                }
            }
            (
                poll_event_id,
                PollResultData {
                    counts_by_answer_id,
                    selections_by_sender,
                },
            )
        })
        .collect()
}

fn chat_poll_data(
    event_id: &str,
    poll: PollPreviewData,
    poll_results: &HashMap<String, PollResultData>,
    own_user_id: &UserId,
) -> ChatPollData {
    let empty_results = PollResultData::default();
    let results = poll_results.get(event_id).unwrap_or(&empty_results);
    let own_selections = results
        .selections_by_sender
        .get(own_user_id.as_str())
        .cloned()
        .unwrap_or_default();
    let answers = poll
        .answers
        .into_iter()
        .map(|answer| ChatPollAnswerData {
            vote_count: *results.counts_by_answer_id.get(&answer.id).unwrap_or(&0),
            is_selected: own_selections
                .iter()
                .any(|selection| selection == &answer.id),
            id: answer.id,
            text: answer.text,
        })
        .collect::<Vec<_>>();
    let total_votes = results.selections_by_sender.len() as u32;

    ChatPollData {
        question: poll.question,
        answers,
        total_votes,
        max_selections: poll.max_selections,
        results_visible: true,
        is_closed: false,
    }
}

fn poll_preview_from_event(
    event: &matrix_sdk_ui::timeline::EventTimelineItem,
) -> Option<PollPreviewData> {
    let raw_json = event.original_json()?.json().get();
    let json: serde_json::Value = serde_json::from_str(raw_json).ok()?;
    poll_preview_from_event_json(&json)
}

/// Question of a poll start event, or `None` if the event is not a poll start
/// that the timeline would render.
pub(super) fn poll_question_from_event_json(json: &serde_json::Value) -> Option<String> {
    poll_preview_from_event_json(json).map(|preview| preview.question)
}

fn poll_preview_from_event_json(json: &serde_json::Value) -> Option<PollPreviewData> {
    let event_type = json.get("type")?.as_str()?;
    if event_type != "m.poll.start" && event_type != "org.matrix.msc3381.poll.start" {
        return None;
    }

    let content = json.get("content")?;
    let poll = content
        .get("m.poll")
        .or_else(|| content.get("poll"))
        .or_else(|| content.get("org.matrix.msc3381.poll.start"))?;
    let question = poll
        .get("question")
        .and_then(text_block_plain_text)
        .or_else(|| content.get("m.text").and_then(text_block_plain_text))
        .or_else(|| {
            content
                .get("body")
                .and_then(|value| value.as_str())
                .map(str::to_owned)
        })
        .unwrap_or_else(|| "Poll".to_string());
    let answers = poll
        .get("answers")?
        .as_array()?
        .iter()
        .filter_map(|answer| {
            let id = answer.get("id")?.as_str()?.to_string();
            let text = answer.get("text").and_then(text_block_plain_text)?;
            Some(PollAnswerPreviewData { id, text })
        })
        .collect::<Vec<_>>();
    if answers.is_empty() {
        return None;
    }
    let max_selections = poll
        .get("max_selections")
        .and_then(|value| value.as_u64())
        .and_then(|value| u32::try_from(value).ok())
        .unwrap_or(1)
        .max(1);

    Some(PollPreviewData {
        question,
        answers,
        max_selections,
    })
}

fn poll_end_from_event(event: &matrix_sdk_ui::timeline::EventTimelineItem) -> bool {
    let Some(raw_json) = event.original_json().map(|json| json.json().get()) else {
        return false;
    };
    let Ok(json) = serde_json::from_str::<serde_json::Value>(raw_json) else {
        return false;
    };
    matches!(
        json.get("type").and_then(|value| value.as_str()),
        Some("m.poll.end" | "org.matrix.msc3381.poll.end")
    )
}

fn poll_response_from_event(
    event: &matrix_sdk_ui::timeline::EventTimelineItem,
) -> Option<(String, Vec<String>)> {
    let raw_json = event.original_json()?.json().get();
    let json: serde_json::Value = serde_json::from_str(raw_json).ok()?;
    let event_type = json.get("type")?.as_str()?;
    if event_type != "m.poll.response" && event_type != "org.matrix.msc3381.poll.response" {
        return None;
    }

    let content = json.get("content")?;
    let poll_event_id = content
        .get("m.relates_to")?
        .get("event_id")?
        .as_str()?
        .to_string();
    let selections_value = content
        .get("m.selections")
        .or_else(|| content.get("selections"))
        .or_else(|| {
            content
                .get("org.matrix.msc3381.poll.response")
                .and_then(|response| response.get("answers"))
        })
        .or_else(|| {
            content
                .get("org.matrix.msc3381.poll.response")
                .and_then(|response| response.get("selections"))
        })?;
    let selections = selections_value
        .as_array()?
        .iter()
        .filter_map(|value| value.as_str().map(str::to_owned))
        .collect::<Vec<_>>();

    Some((poll_event_id, selections))
}

fn text_block_plain_text(value: &serde_json::Value) -> Option<String> {
    if let Some(text) = value.as_str() {
        return Some(text.to_string());
    }

    let representations = value.as_array()?;
    representations.iter().find_map(|representation| {
        let mimetype = representation
            .get("mimetype")
            .and_then(|value| value.as_str())
            .unwrap_or("text/plain");
        if mimetype != "text/plain" {
            return None;
        }
        representation
            .get("body")
            .and_then(|value| value.as_str())
            .map(str::to_owned)
    })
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
    message: &Message,
) -> (
    String,
    Option<String>,
    Option<MessageImagePreviewData>,
    Option<MessageAudioPreviewData>,
    Option<MessageFilePreviewData>,
    bool,
) {
    match message.msgtype() {
        MessageType::Image(image) => {
            let body = image.caption().unwrap_or("").to_owned();
            let formatted_body = image.formatted_caption().and_then(html_formatted_body);
            (
                body,
                formatted_body,
                image_preview_data(image),
                None,
                None,
                message.is_edited(),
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
                message.is_edited(),
            )
        }
        MessageType::File(file) => (
            file.caption().unwrap_or("").to_owned(),
            file.formatted_caption().and_then(html_formatted_body),
            None,
            None,
            file_preview_data(file),
            message.is_edited(),
        ),
        MessageType::Video(video) => (
            video.caption().unwrap_or("").to_owned(),
            video.formatted_caption().and_then(html_formatted_body),
            None,
            None,
            video_file_preview_data(video),
            message.is_edited(),
        ),
        MessageType::Text(text) => (
            text.body.clone(),
            text.formatted.as_ref().and_then(html_formatted_body),
            None,
            None,
            None,
            message.is_edited(),
        ),
        MessageType::Notice(notice) => (
            notice.body.clone(),
            notice.formatted.as_ref().and_then(html_formatted_body),
            None,
            None,
            None,
            message.is_edited(),
        ),
        MessageType::Emote(emote) => (
            emote.body.clone(),
            emote.formatted.as_ref().and_then(html_formatted_body),
            None,
            None,
            None,
            message.is_edited(),
        ),
        _ => (
            message.body().to_owned(),
            None,
            None,
            None,
            None,
            message.is_edited(),
        ),
    }
}

fn html_formatted_body(formatted: &FormattedBody) -> Option<String> {
    if formatted.format.as_str() == "org.matrix.custom.html" {
        Some(formatted.body.clone())
    } else {
        None
    }
}

fn image_preview_data(
    image: &matrix_sdk::ruma::events::room::message::ImageMessageEventContent,
) -> Option<MessageImagePreviewData> {
    let info = image.info.as_deref();
    let source = serde_json::to_string(&image.source).ok()?;
    let thumbnail_source = info
        .and_then(|info| info.thumbnail_source.as_ref())
        .and_then(|source| serde_json::to_string(source).ok());
    let blurhash = valid_blurhash(info.and_then(|info| info.blurhash.as_deref()));
    let width = info
        .and_then(|info| info.width)
        .and_then(|width| u32::try_from(width).ok());
    let height = info
        .and_then(|info| info.height)
        .and_then(|height| u32::try_from(height).ok());

    Some(MessageImagePreviewData {
        source,
        thumbnail_source,
        blurhash,
        width,
        height,
    })
}

/// Thumbnails would flatten animated stickers, so only the original is offered.
fn sticker_preview_data(sticker: &StickerEventContent) -> Option<MessageImagePreviewData> {
    let source = MediaSource::from(sticker.source.clone());
    Some(MessageImagePreviewData {
        source: serde_json::to_string(&source).ok()?,
        thumbnail_source: None,
        blurhash: valid_blurhash(sticker.info.blurhash.as_deref()),
        width: sticker
            .info
            .width
            .and_then(|width| u32::try_from(width).ok()),
        height: sticker
            .info
            .height
            .and_then(|height| u32::try_from(height).ok()),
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
fn video_file_preview_data(
    video: &matrix_sdk::ruma::events::room::message::VideoMessageEventContent,
) -> Option<MessageFilePreviewData> {
    let info = video.info.as_deref();
    Some(MessageFilePreviewData {
        source: serde_json::to_string(&video.source).ok()?,
        name: video.filename().to_owned(),
        mime_type: info.and_then(|info| info.mimetype.clone()),
        size: info.and_then(|info| info.size).map(u64::from),
    })
}

fn duration_millis_u32(duration: Duration) -> Option<u32> {
    u32::try_from(duration.as_millis()).ok()
}

fn timeline_item_to_system_message(
    content: &matrix_sdk_ui::timeline::TimelineItemContent,
    sender_name: &str,
) -> Option<String> {
    use matrix_sdk_ui::timeline::{
        AnyOtherStateEventContentChange, MembershipChange, TimelineItemContent,
    };

    match content {
        TimelineItemContent::MembershipChange(change) => {
            let member_name = change
                .display_name()
                .unwrap_or_else(|| change.user_id().to_string());
            let text = match change.change() {
                Some(MembershipChange::Joined) => format!("{member_name} joined the room"),
                Some(MembershipChange::Invited) => format!("{member_name} was invited"),
                Some(MembershipChange::Left) => format!("{member_name} left the room"),
                Some(MembershipChange::InvitationAccepted) => {
                    format!("{member_name} accepted the invitation")
                }
                Some(MembershipChange::InvitationRejected) => {
                    format!("{member_name} declined the invitation")
                }
                Some(MembershipChange::InvitationRevoked) => {
                    format!("{member_name}'s invitation was revoked")
                }
                Some(MembershipChange::Kicked) => format!("{member_name} was kicked"),
                Some(MembershipChange::Banned) => format!("{member_name} was banned"),
                Some(MembershipChange::Unbanned) => format!("{member_name} was unbanned"),
                Some(MembershipChange::KickedAndBanned) => {
                    format!("{member_name} was kicked and banned")
                }
                Some(MembershipChange::Knocked) => {
                    format!("{member_name} requested to join the room")
                }
                Some(MembershipChange::KnockAccepted) => {
                    format!("{member_name}'s join request was accepted")
                }
                Some(MembershipChange::KnockRetracted) => {
                    format!("{member_name} withdrew the join request")
                }
                Some(MembershipChange::KnockDenied) => {
                    format!("{member_name}'s join request was denied")
                }
                _ => return None,
            };
            Some(text)
        }
        TimelineItemContent::OtherState(state) => match state.content() {
            AnyOtherStateEventContentChange::RoomPinnedEvents(change) => Some(
                pinned_events_change_text(sender_name, &RoomPinnedEventsChange::from(change)),
            ),
            _ => None,
        },
        TimelineItemContent::ProfileChange(change) => {
            change.displayname_change().and_then(|delta| {
                delta.new.as_ref().map(|new_name| {
                    let previous_name = delta.old.as_deref().unwrap_or(sender_name);
                    format!("{previous_name} changed their display name to {new_name}")
                })
            })
        }
        _ => None,
    }
}

/// Shared with the room list preview so both describe the change the same way.
pub(super) fn pinned_events_change_text(
    sender_name: &str,
    change: &RoomPinnedEventsChange,
) -> String {
    match change {
        RoomPinnedEventsChange::Added => format!("{sender_name} pinned a message"),
        RoomPinnedEventsChange::Removed => format!("{sender_name} unpinned a message"),
        RoomPinnedEventsChange::Changed => format!("{sender_name} changed the pinned messages"),
    }
}

#[cfg(test)]
mod tests {
    use super::{
        chat_message_send_state, pinned_events_change_text, reply_to_event_id_from_event_json,
    };
    use crate::dto::ChatMessageSendState;
    use matrix_sdk::ruma::{
        OwnedEventId,
        events::{
            StateEventContentChange,
            room::pinned_events::{
                PossiblyRedactedRoomPinnedEventsEventContent, RoomPinnedEventsEventContent,
            },
        },
    };
    use matrix_sdk_ui::timeline::{EventSendState, RoomPinnedEventsChange};
    use serde_json::json;
    use std::sync::Arc;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn event_ids(ids: Vec<&str>) -> Result<Vec<OwnedEventId>, Box<dyn std::error::Error>> {
        Ok(ids
            .into_iter()
            .map(OwnedEventId::try_from)
            .collect::<Result<_, _>>()?)
    }

    fn describe(
        previous: Option<Vec<&str>>,
        current: Vec<&str>,
    ) -> Result<String, Box<dyn std::error::Error>> {
        let prev_content = match previous {
            Some(ids) => Some(serde_json::from_value::<
                PossiblyRedactedRoomPinnedEventsEventContent,
            >(serde_json::json!({ "pinned": ids }))?),
            None => None,
        };
        let change = StateEventContentChange::Original {
            content: RoomPinnedEventsEventContent::new(event_ids(current)?),
            prev_content,
        };
        Ok(pinned_events_change_text(
            "Alice",
            &RoomPinnedEventsChange::from(&change),
        ))
    }

    #[test]
    fn first_pin_reads_as_pinning() -> TestResult {
        assert_eq!(describe(None, vec!["$a"])?, "Alice pinned a message");
        Ok(())
    }

    #[test]
    fn appended_pin_reads_as_pinning() -> TestResult {
        assert_eq!(
            describe(Some(vec!["$a"]), vec!["$a", "$b"])?,
            "Alice pinned a message"
        );
        Ok(())
    }

    #[test]
    fn removed_pin_reads_as_unpinning() -> TestResult {
        assert_eq!(
            describe(Some(vec!["$a", "$b"]), vec!["$b"])?,
            "Alice unpinned a message"
        );
        Ok(())
    }

    #[test]
    fn replaced_pin_reads_as_a_generic_change() -> TestResult {
        assert_eq!(
            describe(Some(vec!["$a"]), vec!["$b"])?,
            "Alice changed the pinned messages"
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
}
