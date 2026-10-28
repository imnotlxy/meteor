//! Message, attachment, poll, edit, redaction, forwarding, and reaction actions.

use super::{
    blurhash::compute_image_blurhash,
    session::current_client,
    timeline::{TimelineTarget, ensure_timeline},
};
use crate::dto::{ForwardMessagesResultData, ForwardTargetResultData};
use matrix_sdk::{
    Room, RoomState,
    attachment::{AttachmentInfo, BaseAudioInfo, BaseFileInfo, BaseImageInfo},
    room::edit::EditedContent,
    ruma::{
        MilliSecondsSinceUnixEpoch, UInt,
        events::{
            AnyMessageLikeEventContent, Mentions,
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
                FormattedBody, MessageType, RoomMessageEventContent,
                RoomMessageEventContentWithoutRelation,
            },
            sticker::StickerEventContent,
        },
    },
};
use matrix_sdk_ui::timeline::{
    AttachmentConfig, AttachmentSource, EventTimelineItem, TimelineEventItemId, TimelineItemContent,
};
use std::{path::PathBuf, time::Duration};

pub async fn send_room_message(
    target: TimelineTarget<'_>,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
    reply_to_event_id: Option<String>,
) -> bool {
    let Some(room_timeline) = ensure_timeline(target).await else {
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
    target: TimelineTarget<'_>,
    file_name: String,
    mime_type: String,
    bytes: Vec<u8>,
    width: u32,
    height: u32,
    reply_to_event_id: Option<String>,
) -> bool {
    let Some(room_timeline) = ensure_timeline(target).await else {
        return false;
    };

    let parsed_mime_type = mime_type.parse().unwrap_or(mime::IMAGE_JPEG);
    let image_info = BaseImageInfo {
        width: positive_uint(width),
        height: positive_uint(height),
        size: UInt::new(bytes.len() as u64),
        blurhash: compute_image_blurhash(bytes.clone()).await,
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
    target: TimelineTarget<'_>,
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

    let Some(room_timeline) = ensure_timeline(target).await else {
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
    target: TimelineTarget<'_>,
    file_name: String,
    mime_type: String,
    bytes: Vec<u8>,
    duration_millis: u32,
    reply_to_event_id: Option<String>,
) -> bool {
    let Some(room_timeline) = ensure_timeline(target).await else {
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
    target: TimelineTarget<'_>,
    event_id: &str,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
) -> Result<(), String> {
    let Some(room_timeline) = ensure_timeline(target).await else {
        return Err("Room timeline is not available".to_string());
    };

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| format!("Invalid event id: {error}"))?;
    let item = room_timeline
        .timeline
        .item_by_event_id(&event_id)
        .await
        .ok_or_else(|| "Message is not available in the timeline".to_string())?;
    let msgtype = item
        .content()
        .as_message()
        .map(|message| message.msgtype())
        .ok_or_else(|| "Only messages can be edited".to_string())?;
    let edited_content =
        edited_content_for_message_type(msgtype, body.trim(), formatted_body, &mentions)?;

    room_timeline
        .timeline
        .edit(&item.identifier(), edited_content)
        .await
        .map_err(|error| format!("Failed to edit message: {error}"))
}

/// Whether the body (text-like messages) or caption (media messages) of a
/// message of this type can be replaced by an edit.
///
/// Voice messages are excluded: they are sent without a caption and no client
/// shows one, so an edit would only ever add invisible text.
pub(super) fn message_type_supports_edit(msgtype: &MessageType) -> bool {
    match msgtype {
        MessageType::Text(_)
        | MessageType::Emote(_)
        | MessageType::Notice(_)
        | MessageType::Image(_)
        | MessageType::File(_)
        | MessageType::Video(_) => true,
        MessageType::Audio(audio) => audio.voice.is_none(),
        _ => false,
    }
}

/// Builds the replacement content, keeping the original msgtype: text-like
/// messages get a new body, while media messages only get a new caption so the
/// attachment itself is preserved. An empty caption removes it.
fn edited_content_for_message_type(
    msgtype: &MessageType,
    body: &str,
    formatted_body: Option<String>,
    mentions: &[String],
) -> Result<EditedContent, String> {
    if !message_type_supports_edit(msgtype) {
        return Err("This message type cannot be edited".to_string());
    }

    let mentions = mentions_from_user_ids(mentions);
    let content = match (msgtype, formatted_body) {
        (MessageType::Text(_), Some(html)) => {
            RoomMessageEventContentWithoutRelation::text_html(body, html)
        }
        (MessageType::Text(_), None) => RoomMessageEventContentWithoutRelation::text_plain(body),
        (MessageType::Emote(_), Some(html)) => {
            RoomMessageEventContentWithoutRelation::emote_html(body, html)
        }
        (MessageType::Emote(_), None) => RoomMessageEventContentWithoutRelation::emote_plain(body),
        (MessageType::Notice(_), Some(html)) => {
            RoomMessageEventContentWithoutRelation::notice_html(body, html)
        }
        (MessageType::Notice(_), None) => {
            RoomMessageEventContentWithoutRelation::notice_plain(body)
        }
        (_, formatted_body) => {
            let caption = (!body.is_empty()).then(|| body.to_owned());
            let formatted_caption = caption
                .as_ref()
                .and(formatted_body)
                .map(FormattedBody::html);
            return Ok(EditedContent::MediaCaption {
                caption,
                formatted_caption,
                mentions,
            });
        }
    };

    if body.is_empty() {
        return Err("Edited message cannot be empty".to_string());
    }
    Ok(EditedContent::RoomMessage(match mentions {
        Some(mentions) => content.add_mentions(mentions),
        None => content,
    }))
}

fn mentions_from_user_ids(user_ids: &[String]) -> Option<Mentions> {
    let user_ids = user_ids
        .iter()
        .filter_map(|id| matrix_sdk::ruma::UserId::parse(id.as_str()).ok())
        .collect::<Vec<_>>();
    (!user_ids.is_empty()).then(|| Mentions::with_user_ids(user_ids))
}

fn positive_uint(value: u32) -> Option<UInt> {
    if value == 0 {
        return None;
    }

    Some(UInt::from(value))
}

pub async fn delete_room_message(target: TimelineTarget<'_>, event_id: &str) -> Result<(), String> {
    let Some(room_timeline) = ensure_timeline(target).await else {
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
pub async fn retry_room_message(
    target: TimelineTarget<'_>,
    transaction_id: &str,
) -> Result<(), String> {
    let Some(room_timeline) = ensure_timeline(target).await else {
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
    target: TimelineTarget<'_>,
    transaction_id: &str,
) -> Result<(), String> {
    let Some(room_timeline) = ensure_timeline(target).await else {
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
    target: TimelineTarget<'_>,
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

    let Some(room_timeline) = ensure_timeline(target).await else {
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

pub async fn end_room_poll(target: TimelineTarget<'_>, poll_event_id: &str) -> Result<(), String> {
    let Some(room_timeline) = ensure_timeline(target).await else {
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
    target: TimelineTarget<'_>,
    poll_event_id: &str,
    answer_id: String,
) -> Result<(), String> {
    let answer_id = answer_id.trim();
    if answer_id.is_empty() {
        return Err("Poll answer cannot be empty".to_string());
    }

    let Some(room_timeline) = ensure_timeline(target).await else {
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

/// Forwards the selected events of one room or thread timeline to each target
/// room, in chronological order. Targets are independent: a failure in one
/// room is reported in its result and does not stop the others.
pub async fn forward_room_messages(
    source: TimelineTarget<'_>,
    source_event_ids: &[String],
    target_room_ids: &[String],
) -> Result<ForwardMessagesResultData, String> {
    let Some(source_timeline) = ensure_timeline(source).await else {
        return Err("Source room timeline is not available".to_string());
    };

    let mut forwardable = Vec::with_capacity(source_event_ids.len());
    let mut skipped_event_ids = Vec::new();
    for source_event_id in source_event_ids {
        let item = match matrix_sdk::ruma::EventId::parse(source_event_id) {
            Ok(event_id) => source_timeline.timeline.item_by_event_id(&event_id).await,
            Err(_) => None,
        };
        match item.as_ref().and_then(|item| {
            forwardable_content(item.content()).map(|content| (item.timestamp(), content))
        }) {
            Some(entry) => forwardable.push(entry),
            None => skipped_event_ids.push(source_event_id.clone()),
        }
    }
    if forwardable.is_empty() {
        return Err("None of the selected messages can be forwarded".to_string());
    }
    let contents = in_chronological_order(forwardable);

    let client = current_client().await?;
    let mut targets = Vec::with_capacity(target_room_ids.len());
    for target_room_id in target_room_ids {
        let (forwarded_count, error) = match joined_room(&client, target_room_id) {
            Ok(room) => enqueue_forwarded_contents(&room, &contents).await,
            Err(error) => (0, Some(error)),
        };
        targets.push(ForwardTargetResultData {
            room_id: target_room_id.clone(),
            forwarded_count,
            error,
        });
    }

    Ok(ForwardMessagesResultData {
        targets,
        skipped_event_ids,
    })
}

fn joined_room(client: &matrix_sdk::Client, room_id: &str) -> Result<Room, String> {
    let room_id = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    client
        .get_room(&room_id)
        .filter(|room| room.state() == RoomState::Joined)
        .ok_or_else(|| "You are not a member of this room".to_string())
}

/// Uses the room's send queue rather than a timeline so that forwarding to
/// many rooms does not build and subscribe a timeline for each of them; an
/// open timeline of the target room still shows the local echoes.
async fn enqueue_forwarded_contents(
    room: &Room,
    contents: &[AnyMessageLikeEventContent],
) -> (u32, Option<String>) {
    let send_queue = room.send_queue();
    let mut forwarded_count = 0;
    for content in contents {
        if let Err(error) = send_queue.send(content.clone()).await {
            return (
                forwarded_count,
                Some(format!("Failed to forward message: {error}")),
            );
        }
        forwarded_count += 1;
    }
    (forwarded_count, None)
}

fn in_chronological_order<T>(mut entries: Vec<(MilliSecondsSinceUnixEpoch, T)>) -> Vec<T> {
    entries.sort_by_key(|(timestamp, _)| *timestamp);
    entries.into_iter().map(|(_, content)| content).collect()
}

/// Whether [`forwardable_content`] would produce content, without cloning it.
pub(super) fn is_forwardable(content: &TimelineItemContent) -> bool {
    !content.is_redacted()
        && (content
            .as_message()
            .is_some_and(|message| message_type_is_forwardable(message.msgtype()))
            || content.as_sticker().is_some()
            || content.as_poll().is_some())
}

/// The content of a timeline item as a fresh event: the latest edit, without
/// reply/thread relations or mentions, so the copy stands on its own and
/// does not ping anyone again. Media keep their (possibly encrypted) source,
/// so nothing is re-uploaded.
fn forwardable_content(content: &TimelineItemContent) -> Option<AnyMessageLikeEventContent> {
    if content.is_redacted() {
        return None;
    }
    if let Some(message) = content.as_message() {
        return forwarded_message_content(message.msgtype()).map(Into::into);
    }
    if let Some(sticker) = content.as_sticker() {
        let original = sticker.content();
        return Some(AnyMessageLikeEventContent::Sticker(
            StickerEventContent::with_source(
                original.body.clone(),
                original.info.clone(),
                original.source.clone(),
            ),
        ));
    }
    content.as_poll().map(|poll| {
        let content: NewUnstablePollStartEventContent = poll.clone().into();
        AnyMessageLikeEventContent::UnstablePollStart(content.into())
    })
}

fn forwarded_message_content(msgtype: &MessageType) -> Option<RoomMessageEventContent> {
    message_type_is_forwardable(msgtype).then(|| RoomMessageEventContent::new(msgtype.clone()))
}

fn message_type_is_forwardable(msgtype: &MessageType) -> bool {
    !matches!(msgtype, MessageType::VerificationRequest(_))
}

pub async fn toggle_room_message_reaction(
    target: TimelineTarget<'_>,
    event_id: &str,
    reaction_key: &str,
) -> Result<bool, String> {
    let reaction_key = reaction_key.trim();
    if reaction_key.is_empty() {
        return Err("Reaction cannot be empty".to_string());
    }

    let Some(room_timeline) = ensure_timeline(target).await else {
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

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::{
        events::room::{
            MediaSource,
            message::{
                AudioMessageEventContent, FileMessageEventContent, NoticeMessageEventContent,
                UnstableVoiceContentBlock,
            },
        },
        owned_mxc_uri,
    };

    fn file_message() -> MessageType {
        MessageType::File(FileMessageEventContent::plain(
            "report.pdf".to_owned(),
            owned_mxc_uri!("mxc://localhost/file"),
        ))
    }

    #[test]
    fn notice_edit_keeps_notice_msgtype() {
        let msgtype = MessageType::Notice(NoticeMessageEventContent::plain("old"));
        let Ok(EditedContent::RoomMessage(content)) =
            edited_content_for_message_type(&msgtype, "new", None, &[])
        else {
            panic!("expected a room message edit");
        };
        assert!(matches!(content.msgtype, MessageType::Notice(notice) if notice.body == "new"));
    }

    #[test]
    fn file_edit_replaces_only_the_caption() {
        let Ok(EditedContent::MediaCaption { caption, .. }) =
            edited_content_for_message_type(&file_message(), "Q3 numbers", None, &[])
        else {
            panic!("expected a caption edit");
        };
        assert_eq!(caption.as_deref(), Some("Q3 numbers"));
    }

    #[test]
    fn empty_media_caption_removes_it() {
        let Ok(EditedContent::MediaCaption {
            caption,
            formatted_caption,
            ..
        }) = edited_content_for_message_type(&file_message(), "", Some("<b>x</b>".into()), &[])
        else {
            panic!("expected a caption edit");
        };
        assert!(caption.is_none());
        assert!(formatted_caption.is_none());
    }

    #[test]
    fn empty_text_edit_is_rejected() {
        let msgtype = MessageType::text_plain("old");
        assert!(edited_content_for_message_type(&msgtype, "", None, &[]).is_err());
    }

    #[test]
    fn forwarded_text_drops_mentions_and_relations() {
        let mut original = RoomMessageEventContent::text_html("hi @bob", "<b>hi</b> @bob");
        original.mentions = Some(Mentions::with_user_ids([matrix_sdk::ruma::owned_user_id!(
            "@bob:localhost"
        )]));
        let Some(forwarded) = forwarded_message_content(&original.msgtype) else {
            panic!("expected text to be forwardable");
        };
        assert!(forwarded.mentions.is_none());
        assert!(forwarded.relates_to.is_none());
        assert!(matches!(
            forwarded.msgtype,
            MessageType::Text(text)
                if text.formatted.as_ref().is_some_and(|f| f.body == "<b>hi</b> @bob")
        ));
    }

    #[test]
    fn forwarded_media_keeps_its_source() {
        let Some(forwarded) = forwarded_message_content(&file_message()) else {
            panic!("expected a file to be forwardable");
        };
        assert!(matches!(
            forwarded.msgtype,
            MessageType::File(file)
                if matches!(&file.source, MediaSource::Plain(uri) if uri == "mxc://localhost/file")
        ));
    }

    #[test]
    fn verification_requests_are_not_forwardable() {
        let request = MessageType::VerificationRequest(
            matrix_sdk::ruma::events::room::message::KeyVerificationRequestEventContent::new(
                "verify".to_owned(),
                vec![],
                matrix_sdk::ruma::owned_device_id!("DEVICE"),
                matrix_sdk::ruma::owned_user_id!("@bob:localhost"),
            ),
        );
        assert!(forwarded_message_content(&request).is_none());
    }

    #[test]
    fn forwarded_messages_are_sorted_by_timestamp() {
        let at = |millis: u32| MilliSecondsSinceUnixEpoch(UInt::from(millis));
        let ordered = in_chronological_order(vec![(at(30), "c"), (at(10), "a"), (at(20), "b")]);
        assert_eq!(ordered, ["a", "b", "c"]);
    }

    #[test]
    fn voice_messages_are_not_editable() {
        let mut voice = AudioMessageEventContent::plain(
            "voice.ogg".to_owned(),
            owned_mxc_uri!("mxc://localhost/voice"),
        );
        voice.voice = Some(UnstableVoiceContentBlock::new());
        assert!(!message_type_supports_edit(&MessageType::Audio(voice)));
    }
}
