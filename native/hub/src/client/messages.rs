//! Message, attachment, poll, edit, redaction, forwarding, and reaction actions.

use super::{session::current_client, timeline::ensure_room_timeline};
use matrix_sdk::{
    attachment::{AttachmentInfo, BaseAudioInfo, BaseFileInfo, BaseImageInfo},
    room::edit::EditedContent,
    ruma::{
        UInt,
        events::{
            AnyMessageLikeEventContent,
            poll::{
                start::PollKind,
                unstable_end::UnstablePollEndEventContent,
                unstable_response::UnstablePollResponseEventContent,
                unstable_start::{
                    NewUnstablePollStartEventContent, UnstablePollAnswer, UnstablePollAnswers,
                    UnstablePollStartContentBlock,
                },
            },
            room::message::{
                MessageType, RoomMessageEventContent, RoomMessageEventContentWithoutRelation,
            },
        },
    },
};
use matrix_sdk_ui::timeline::{
    AttachmentConfig, AttachmentSource, EventTimelineItem, TimelineEventItemId,
};
use std::{path::PathBuf, time::Duration};

pub async fn send_room_message(
    room_id: &str,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
    reply_to_event_id: Option<String>,
) -> bool {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return false;
    };
    let content = build_message_content(&body, formatted_body, &mentions);
    if let Some(reply_to_event_id) = reply_to_event_id {
        let Ok(reply_to_event_id) = matrix_sdk::ruma::EventId::parse(reply_to_event_id) else {
            return false;
        };
        let content: RoomMessageEventContentWithoutRelation = content.into();
        return room_timeline
            .timeline
            .send_reply(content, reply_to_event_id)
            .await
            .is_ok();
    }
    room_timeline.timeline.send(content.into()).await.is_ok()
}

fn build_message_content(
    body: &str,
    formatted_body: Option<String>,
    mentions: &[String],
) -> RoomMessageEventContent {
    let mut content = match formatted_body {
        Some(html) => RoomMessageEventContent::text_html(body, html),
        None => RoomMessageEventContent::text_plain(body),
    };
    if !mentions.is_empty() {
        let user_ids = mentions
            .iter()
            .filter_map(|id| matrix_sdk::ruma::UserId::parse(id.as_str()).ok())
            .collect::<Vec<_>>();
        if !user_ids.is_empty() {
            content =
                content.add_mentions(matrix_sdk::ruma::events::Mentions::with_user_ids(user_ids));
        }
    }
    content
}

pub async fn send_room_image(
    room_id: &str,
    file_name: String,
    mime_type: String,
    bytes: Vec<u8>,
    width: u32,
    height: u32,
    reply_to_event_id: Option<String>,
) -> bool {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return false;
    };

    let parsed_mime_type = mime_type.parse().unwrap_or(mime::IMAGE_JPEG);
    let image_info = BaseImageInfo {
        width: positive_uint(width),
        height: positive_uint(height),
        size: UInt::new(bytes.len() as u64),
        blurhash: None,
        is_animated: None,
    };
    let Some(in_reply_to) = parse_optional_reply_to_event_id(reply_to_event_id) else {
        return false;
    };
    let config = AttachmentConfig {
        info: Some(AttachmentInfo::Image(image_info)),
        in_reply_to,
        ..Default::default()
    };
    let source = AttachmentSource::Data {
        bytes,
        filename: file_name,
    };

    room_timeline
        .timeline
        .send_attachment(source, parsed_mime_type, config)
        .await
        .is_ok()
}

pub async fn send_room_file(
    room_id: &str,
    file_name: String,
    mime_type: String,
    source_path: String,
    expected_file_size: u64,
    reply_to_event_id: Option<String>,
) -> Result<(), String> {
    let source_path = PathBuf::from(source_path);
    let metadata = std::fs::metadata(&source_path)
        .map_err(|error| format!("Could not access {file_name}: {error}"))?;
    if !metadata.is_file() {
        return Err("The selected attachment is not a file".to_string());
    }
    let file_size = metadata.len();
    if file_size == 0 {
        return Err("Cannot send an empty file".to_string());
    }
    if file_size != expected_file_size {
        return Err("The selected file changed before it could be sent".to_string());
    }

    let client = current_client().await?;
    if let Ok(max_upload_size) = client.load_or_fetch_max_upload_size().await
        && file_size > u64::from(max_upload_size)
    {
        return Err(format!(
            "File exceeds the homeserver upload limit ({})",
            format_file_size(u64::from(max_upload_size))
        ));
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is unavailable".to_string());
    };
    let parsed_mime_type = mime_type.parse().unwrap_or(mime::APPLICATION_OCTET_STREAM);
    let Some(in_reply_to) = parse_optional_reply_to_event_id(reply_to_event_id) else {
        return Err("Invalid reply event id".to_string());
    };
    let config = AttachmentConfig {
        info: Some(AttachmentInfo::File(BaseFileInfo {
            size: UInt::new(file_size),
        })),
        in_reply_to,
        ..Default::default()
    };

    room_timeline
        .timeline
        .send_attachment(
            AttachmentSource::File(source_path),
            parsed_mime_type,
            config,
        )
        .await
        .map(|_| ())
        .map_err(|error| format!("Failed to send file: {error}"))
}

fn format_file_size(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut value = bytes as f64;
    let mut unit = 0;
    while value >= 1024.0 && unit < UNITS.len() - 1 {
        value /= 1024.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{} {}", bytes, UNITS[unit])
    } else {
        format!("{value:.1} {}", UNITS[unit])
    }
}

pub async fn send_room_audio(
    room_id: &str,
    file_name: String,
    mime_type: String,
    bytes: Vec<u8>,
    duration_millis: u32,
    reply_to_event_id: Option<String>,
) -> bool {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return false;
    };

    let parsed_mime_type = mime_type.parse().unwrap_or(mime::APPLICATION_OCTET_STREAM);
    let audio_info = BaseAudioInfo {
        duration: Some(Duration::from_millis(duration_millis as u64)),
        size: UInt::new(bytes.len() as u64),
        waveform: None,
    };
    let Some(in_reply_to) = parse_optional_reply_to_event_id(reply_to_event_id) else {
        return false;
    };
    let config = AttachmentConfig {
        info: Some(AttachmentInfo::Voice(audio_info)),
        in_reply_to,
        ..Default::default()
    };
    let source = AttachmentSource::Data {
        bytes,
        filename: file_name,
    };

    room_timeline
        .timeline
        .send_attachment(source, parsed_mime_type, config)
        .await
        .is_ok()
}

fn parse_optional_reply_to_event_id(
    reply_to_event_id: Option<String>,
) -> Option<Option<matrix_sdk::ruma::OwnedEventId>> {
    match reply_to_event_id {
        Some(reply_to_event_id) => match matrix_sdk::ruma::EventId::parse(reply_to_event_id) {
            Ok(event_id) => Some(Some(event_id)),
            Err(_) => None,
        },
        None => Some(None),
    }
}

pub async fn edit_room_message(
    room_id: &str,
    event_id: &str,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
) -> Result<(), String> {
    let body = body.trim();
    if body.is_empty() {
        return Err("Edited message cannot be empty".to_string());
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| format!("Invalid event id: {error}"))?;
    let item = room_timeline
        .timeline
        .item_by_event_id(&event_id)
        .await
        .ok_or_else(|| "Message is not available in the timeline".to_string())?;
    let item_id = item.identifier();
    let edited_content = edit_content_for_timeline_item(&item, body, formatted_body, &mentions);

    room_timeline
        .timeline
        .edit(&item_id, edited_content)
        .await
        .map_err(|error| format!("Failed to edit message: {error}"))
}

fn edit_content_for_timeline_item(
    item: &EventTimelineItem,
    body: &str,
    formatted_body: Option<String>,
    mentions: &[String],
) -> EditedContent {
    let is_image_message = item
        .content()
        .as_message()
        .is_some_and(|message| matches!(message.msgtype(), MessageType::Image(_)));

    if is_image_message {
        return EditedContent::MediaCaption {
            caption: Some(body.to_string()),
            formatted_caption: None,
            mentions: None,
        };
    }

    let mut content = match formatted_body {
        Some(html) => RoomMessageEventContentWithoutRelation::text_html(body, html),
        None => RoomMessageEventContentWithoutRelation::text_plain(body),
    };
    if !mentions.is_empty() {
        let user_ids = mentions
            .iter()
            .filter_map(|id| matrix_sdk::ruma::UserId::parse(id.as_str()).ok())
            .collect::<Vec<_>>();
        if !user_ids.is_empty() {
            content =
                content.add_mentions(matrix_sdk::ruma::events::Mentions::with_user_ids(user_ids));
        }
    }
    EditedContent::RoomMessage(content)
}

fn positive_uint(value: u32) -> Option<UInt> {
    if value == 0 {
        return None;
    }

    Some(UInt::from(value))
}

pub async fn delete_room_message(room_id: &str, event_id: &str) -> Result<(), String> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| format!("Invalid event id: {error}"))?;
    let item_id = room_timeline
        .timeline
        .item_by_event_id(&event_id)
        .await
        .map(|item| item.identifier())
        .unwrap_or_else(|| TimelineEventItemId::EventId(event_id));

    room_timeline
        .timeline
        .redact(&item_id, None)
        .await
        .map_err(|error| format!("Failed to delete message: {error}"))
}

/// Resends a local echo that failed to send. Recoverable failures (network)
/// pause the room's send queue, unrecoverable ones wedge the single request;
/// both are cleared here so a retry is meaningful in either case.
pub async fn retry_room_message(room_id: &str, transaction_id: &str) -> Result<(), String> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };
    let timeline = &room_timeline.timeline;
    let item = local_echo_by_transaction_id(timeline, transaction_id)
        .await
        .ok_or_else(|| "Message is no longer pending".to_string())?;

    if let Some(handle) = item.local_echo_send_handle() {
        handle
            .unwedge()
            .await
            .map_err(|error| format!("Failed to retry message: {error}"))?;
    }
    timeline.room().send_queue().set_enabled(true);
    Ok(())
}

/// Drops a local echo that has not reached the server.
pub async fn discard_unsent_room_message(
    room_id: &str,
    transaction_id: &str,
) -> Result<(), String> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };
    let item_id = TimelineEventItemId::TransactionId(transaction_id.into());
    room_timeline
        .timeline
        .redact(&item_id, None)
        .await
        .map_err(|error| format!("Failed to discard message: {error}"))
}

async fn local_echo_by_transaction_id(
    timeline: &matrix_sdk_ui::timeline::Timeline,
    transaction_id: &str,
) -> Option<EventTimelineItem> {
    timeline.items().await.iter().find_map(|item| {
        let event = item.as_event()?;
        (event.transaction_id()?.as_str() == transaction_id).then(|| event.clone())
    })
}

pub async fn report_room_message(
    room_id: &str,
    event_id: &str,
    reason: Option<String>,
) -> Result<(), String> {
    let client = current_client().await?;
    let room_id = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    let room = client
        .get_room(&room_id)
        .ok_or_else(|| "Room is not available".to_string())?;
    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| format!("Invalid event id: {error}"))?;
    let reason = reason.and_then(|reason| {
        let reason = reason.trim().to_string();
        (!reason.is_empty()).then_some(reason)
    });

    room.report_content(event_id, reason)
        .await
        .map(|_| ())
        .map_err(|error| format!("Failed to report message: {error}"))
}

pub async fn send_room_poll(
    room_id: &str,
    question: String,
    answers: Vec<String>,
    hide_results_until_closed: bool,
) -> Result<(), String> {
    let question = question.trim();
    if question.is_empty() {
        return Err("Poll question cannot be empty".to_string());
    }

    let answers = answers
        .into_iter()
        .map(|answer| answer.trim().to_string())
        .filter(|answer| !answer.is_empty())
        .take(20)
        .enumerate()
        .map(|(index, answer)| UnstablePollAnswer::new(format!("meteor-answer-{index}"), answer))
        .collect::<Vec<_>>();
    if answers.len() < 2 {
        return Err("A poll needs at least two answers".to_string());
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };
    let fallback = poll_fallback_text(question, &answers);
    let answers = UnstablePollAnswers::try_from(answers)
        .map_err(|_| "A poll can contain between 1 and 20 answers".to_string())?;
    let mut poll = UnstablePollStartContentBlock::new(question, answers);
    poll.kind = if hide_results_until_closed {
        PollKind::Undisclosed
    } else {
        PollKind::Disclosed
    };
    let content = NewUnstablePollStartEventContent::plain_text(fallback, poll);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::UnstablePollStart(
            content.into(),
        ))
        .await
        .map_err(|error| format!("Failed to send poll: {error}"))?;
    Ok(())
}

fn poll_fallback_text(question: &str, answers: &[UnstablePollAnswer]) -> String {
    let mut text = format!("Poll: {question}");
    for (index, answer) in answers.iter().enumerate() {
        text.push_str(&format!("\n{}. {}", index + 1, answer.text));
    }
    text
}

pub async fn end_room_poll(room_id: &str, poll_event_id: &str) -> Result<(), String> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };
    let poll_event_id = matrix_sdk::ruma::EventId::parse(poll_event_id)
        .map_err(|error| format!("Invalid poll event id: {error}"))?;
    let content = UnstablePollEndEventContent::new("Poll ended", poll_event_id);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::UnstablePollEnd(content))
        .await
        .map_err(|error| format!("Failed to end poll: {error}"))?;
    Ok(())
}

pub async fn send_room_poll_vote(
    room_id: &str,
    poll_event_id: &str,
    answer_id: String,
) -> Result<(), String> {
    let answer_id = answer_id.trim();
    if answer_id.is_empty() {
        return Err("Poll answer cannot be empty".to_string());
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };
    let poll_event_id = matrix_sdk::ruma::EventId::parse(poll_event_id)
        .map_err(|error| format!("Invalid poll event id: {error}"))?;
    let content = UnstablePollResponseEventContent::new(vec![answer_id.to_string()], poll_event_id);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::UnstablePollResponse(content))
        .await
        .map_err(|error| format!("Failed to send poll vote: {error}"))?;
    Ok(())
}

pub async fn forward_room_message(
    source_room_id: &str,
    source_event_id: &str,
    target_room_id: &str,
) -> Result<(), String> {
    let source_event_id = matrix_sdk::ruma::EventId::parse(source_event_id)
        .map_err(|error| format!("Invalid source event id: {error}"))?;
    let Some(source_timeline) = ensure_room_timeline(source_room_id).await else {
        return Err("Source room timeline is not available".to_string());
    };
    let source_item = source_timeline
        .timeline
        .item_by_event_id(&source_event_id)
        .await
        .ok_or_else(|| "The message is no longer available".to_string())?;

    let Some(target_timeline) = ensure_room_timeline(target_room_id).await else {
        return Err("Destination room timeline is not available".to_string());
    };

    if let Some(message) = source_item.content().as_message() {
        let content = RoomMessageEventContent::new(message.msgtype().clone());
        target_timeline
            .timeline
            .send(content.into())
            .await
            .map_err(|error| format!("Failed to forward message: {error}"))?;
        return Ok(());
    }

    if let Some(poll) = source_item.content().as_poll() {
        let content: NewUnstablePollStartEventContent = poll.clone().into();
        target_timeline
            .timeline
            .send(AnyMessageLikeEventContent::UnstablePollStart(
                content.into(),
            ))
            .await
            .map_err(|error| format!("Failed to forward poll: {error}"))?;
        return Ok(());
    }

    Err("This message type cannot be forwarded".to_string())
}

pub async fn toggle_room_message_reaction(
    room_id: &str,
    event_id: &str,
    reaction_key: &str,
) -> Result<bool, String> {
    let reaction_key = reaction_key.trim();
    if reaction_key.is_empty() {
        return Err("Reaction cannot be empty".to_string());
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| format!("Invalid event id: {error}"))?;
    let item_id = room_timeline
        .timeline
        .item_by_event_id(&event_id)
        .await
        .map(|item| item.identifier())
        .unwrap_or_else(|| TimelineEventItemId::EventId(event_id));

    room_timeline
        .timeline
        .toggle_reaction(&item_id, reaction_key)
        .await
        .map_err(|error| format!("Failed to update reaction: {error}"))
}
