//! Turns message content into the parts of the Dart models every view shares:
//! the timeline, the room list, thread and notification previews, and the
//! room media grid. Reading a message in one place keeps them from drifting
//! apart, e.g. on which blurhash an image gets.

use crate::reply_quote::without_plain_reply_quote;
use crate::{
    blurhash::{media_blurhash, valid_blurhash},
    emoticons::{emoticon_spans, spans_plain_text},
    html::shown_body_and_html,
    spoilers::{formatted_plain_text, media_spoiler_from_event_json, spoiler_fallback},
};
use meteor_dto::{MessagePreviewData, PreviewThumbnailData, RoomMediaKind};
use ruma::{
    UInt,
    events::{
        AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
        poll::unstable_start::UnstablePollStartEventContent,
        room::{
            MediaSource,
            message::{FormattedBody, MessageType},
        },
        sticker::StickerEventContent,
    },
    html::RemoveReplyFallback,
    serde::Raw,
};
use serde_json::Value;
use std::time::Duration;

/// An image or a video, as every view of the message reads it.
pub struct VisualMedia<'a> {
    pub kind: RoomMediaKind,
    pub source: &'a MediaSource,
    pub thumbnail_source: Option<&'a MediaSource>,
    /// Only the unstable field, the one ruma parses; see
    /// [`crate::blurhash::media_blurhash`] for the one to show.
    pub info_blurhash: Option<&'a str>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub duration_millis: Option<u32>,
    pub file_name: &'a str,
    pub mime_type: Option<&'a str>,
    pub size: Option<u64>,
}

pub fn visual_media(msgtype: &MessageType) -> Option<VisualMedia<'_>> {
    match msgtype {
        MessageType::Image(image) => {
            let info = image.info.as_deref();
            Some(VisualMedia {
                kind: RoomMediaKind::Image,
                source: &image.source,
                thumbnail_source: info.and_then(|info| info.thumbnail_source.as_ref()),
                info_blurhash: info.and_then(|info| info.blurhash.as_deref()),
                width: info.and_then(|info| info.width).and_then(uint_u32),
                height: info.and_then(|info| info.height).and_then(uint_u32),
                duration_millis: None,
                file_name: image.filename(),
                mime_type: info.and_then(|info| info.mimetype.as_deref()),
                size: info.and_then(|info| info.size).map(u64::from),
            })
        }
        MessageType::Video(video) => {
            let info = video.info.as_deref();
            Some(VisualMedia {
                kind: RoomMediaKind::Video,
                source: &video.source,
                thumbnail_source: info.and_then(|info| info.thumbnail_source.as_ref()),
                info_blurhash: info.and_then(|info| info.blurhash.as_deref()),
                width: info.and_then(|info| info.width).and_then(uint_u32),
                height: info.and_then(|info| info.height).and_then(uint_u32),
                duration_millis: info
                    .and_then(|info| info.duration)
                    .and_then(duration_millis_u32),
                file_name: video.filename(),
                mime_type: info.and_then(|info| info.mimetype.as_deref()),
                size: info.and_then(|info| info.size).map(u64::from),
            })
        }
        _ => None,
    }
}

/// Whether the body (text-like messages) or caption (media messages) of a
/// message of this type can be replaced by an edit.
///
/// Voice messages are excluded: they are sent without a caption and no client
/// shows one, so an edit would only ever add invisible text.
pub fn message_type_supports_edit(msgtype: &MessageType) -> bool {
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

pub fn message_type_is_forwardable(msgtype: &MessageType) -> bool {
    !matches!(msgtype, MessageType::VerificationRequest(_))
}

/// Thread replies carry an `m.in_reply_to` to the previous thread event only
/// as a fallback for clients without thread support (`is_falling_back`); that
/// is not a reply the user chose to make.
pub fn reply_to_event_id(content: &Value) -> Option<String> {
    let relates_to = content.get("m.relates_to")?;
    let is_thread_fallback = relates_to.get("rel_type").and_then(Value::as_str) == Some("m.thread")
        && relates_to
            .get("is_falling_back")
            .and_then(Value::as_bool)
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

/// The form Dart hands back to the media commands.
pub fn media_source_json(source: &MediaSource) -> Option<String> {
    serde_json::to_string(source).ok()
}

pub fn duration_millis_u32(duration: Duration) -> Option<u32> {
    u32::try_from(duration.as_millis()).ok()
}

fn uint_u32(value: UInt) -> Option<u32> {
    u32::try_from(value).ok()
}

/// The question of a poll the timeline shows. Only unstable MSC3381 start
/// events make a poll, so the room list and notifications ignore other poll
/// events as well.
pub fn poll_start_question(event: &AnySyncMessageLikeEvent) -> Option<String> {
    match event {
        AnySyncMessageLikeEvent::UnstablePollStart(SyncMessageLikeEvent::Original(start)) => {
            match &start.content {
                UnstablePollStartEventContent::New(poll) => {
                    Some(poll.poll_start.question.text.clone())
                }
                _ => None,
            }
        }
        _ => None,
    }
}

/// What a preview needs beyond the message content: ruma models neither
/// MSC4193 spoilers nor the stable blurhash field, and a message does not say
/// that it is a reply.
#[derive(Default)]
pub struct MediaPreviewHints {
    pub is_spoiler: bool,
    /// From [`crate::blurhash::media_blurhash`]; the content's own unstable
    /// field is only used without it.
    pub blurhash: Option<String>,
    /// The content is a reply's as it was sent, with the quote of the
    /// message it replies to, which is no part of what it says.
    pub has_reply_fallback: bool,
}

impl MediaPreviewHints {
    /// The spoiler flag belongs to the media, so it comes from the original
    /// even when an edit is shown.
    pub fn for_event(
        original: &Raw<AnySyncTimelineEvent>,
        applied_edit: Option<&Raw<AnySyncTimelineEvent>>,
    ) -> Self {
        Self {
            is_spoiler: media_spoiler_from_event_json(original.json().get()).is_some(),
            blurhash: media_blurhash(applied_edit.into_iter().chain([original]), None),
            has_reply_fallback: applied_edit.is_none()
                && original
                    .get_field::<Value>("content")
                    .ok()
                    .flatten()
                    .is_some_and(|content| reply_to_event_id(&content).is_some()),
        }
    }
}

/// The formatted body of a message type ruma does not model, which keeps
/// `format` and `formatted_body` among its other fields. The spec has such
/// messages shown like `m.text`.
pub fn custom_formatted_body(msgtype: &MessageType) -> Option<FormattedBody> {
    if !matches!(msgtype, MessageType::_Custom(_)) {
        return None;
    }
    let data = msgtype.data();
    let format = data.get("format")?.as_str()?;
    let body = data.get("formatted_body")?.as_str()?;
    Some(FormattedBody {
        format: format.into(),
        body: body.to_owned(),
    })
}

/// The preview of a message's content, shared by the room list (from both
/// the open timeline and the event cache), thread previews and notifications.
/// Takes content as sent: its HTML goes through what a bubble's does, so that
/// a preview never says more than the bubble.
pub fn room_preview_from_msgtype(
    msgtype: &MessageType,
    is_edited: bool,
    hints: &MediaPreviewHints,
) -> MessagePreviewData {
    if let Some(media) = visual_media(msgtype) {
        let blurhash = hints
            .blurhash
            .clone()
            .or_else(|| valid_blurhash(media.info_blurhash));
        let (caption, formatted_caption) = match msgtype {
            MessageType::Image(image) => (image.caption(), image.formatted_caption()),
            MessageType::Video(video) => (video.caption(), video.formatted_caption()),
            _ => (None, None),
        };
        let caption = media_caption(caption, formatted_caption, is_edited, hints);
        return match media.kind {
            RoomMediaKind::Image => MessagePreviewData::Image {
                caption,
                thumbnail: preview_thumbnail(
                    media.source,
                    media.thumbnail_source,
                    blurhash,
                    hints.is_spoiler,
                ),
            },
            // Servers cannot thumbnail a video, so only its own still is
            // shown.
            RoomMediaKind::Video => MessagePreviewData::Video {
                caption,
                thumbnail: media.thumbnail_source.and_then(|thumbnail| {
                    preview_thumbnail(thumbnail, None, blurhash, hints.is_spoiler)
                }),
            },
        };
    }
    let custom_formatted;
    let (body, formatted) = match msgtype {
        MessageType::Audio(audio) => (audio.caption().unwrap_or(""), audio.formatted_caption()),
        MessageType::File(file) => (file.caption().unwrap_or(""), file.formatted_caption()),
        MessageType::Text(text) => (text.body.as_str(), text.formatted.as_ref()),
        MessageType::Notice(notice) => (notice.body.as_str(), notice.formatted.as_ref()),
        MessageType::Emote(emote) => (emote.body.as_str(), emote.formatted.as_ref()),
        other => {
            custom_formatted = custom_formatted_body(other);
            (other.body(), custom_formatted.as_ref())
        }
    };
    let is_emote = matches!(msgtype, MessageType::Emote(_));
    let (body, html) = shown_text(body, formatted, hints);
    let html = html.as_deref();
    if let Some(spans) = html.and_then(emoticon_spans) {
        let body = spans_plain_text(&spans);
        if !body.is_empty() {
            return MessagePreviewData::Text {
                body,
                spans,
                is_emote,
            };
        }
    }
    let body = preview_plain_text(body, html);
    let body = body.trim();
    if !body.is_empty() {
        return MessagePreviewData::Text {
            body: collapse_whitespace(room_preview_body(body, is_edited)),
            spans: Vec::new(),
            is_emote,
        };
    }
    match msgtype {
        MessageType::Audio(audio) => audio_preview(audio.voice.is_some()),
        MessageType::File(file) => MessagePreviewData::File {
            name: file.filename().to_owned(),
        },
        _ => MessagePreviewData::Message,
    }
}

/// Thumbnails would flatten animated stickers, but a still frame is all a
/// preview needs, so the server is asked for one like for any image.
pub fn sticker_preview(sticker: &StickerEventContent) -> MessagePreviewData {
    let body = collapse_whitespace(&sticker.body);
    MessagePreviewData::Sticker {
        body: (!body.is_empty()).then_some(body),
        thumbnail: preview_thumbnail(
            &MediaSource::from(sticker.source.clone()),
            None,
            valid_blurhash(sticker.info.blurhash.as_deref()),
            false,
        ),
    }
}

fn preview_thumbnail(
    source: &MediaSource,
    thumbnail_source: Option<&MediaSource>,
    blurhash: Option<String>,
    is_spoiler: bool,
) -> Option<PreviewThumbnailData> {
    Some(PreviewThumbnailData {
        source: media_source_json(source)?,
        thumbnail_source: thumbnail_source.and_then(media_source_json),
        blurhash,
        is_spoiler,
    })
}

fn media_caption(
    caption: Option<&str>,
    formatted: Option<&FormattedBody>,
    is_edited: bool,
    hints: &MediaPreviewHints,
) -> Option<String> {
    let (caption, html) = shown_text(caption?, formatted, hints);
    let caption = preview_plain_text(caption, html.as_deref());
    let caption = collapse_whitespace(room_preview_body(caption.trim(), is_edited));
    (!caption.is_empty()).then_some(caption)
}

/// The text of a message and its HTML as a bubble shows them.
fn shown_text(
    body: &str,
    formatted: Option<&FormattedBody>,
    hints: &MediaPreviewHints,
) -> (String, Option<String>) {
    let (body, reply_fallback) = if hints.has_reply_fallback {
        (without_plain_reply_quote(body), RemoveReplyFallback::Yes)
    } else {
        (body, RemoveReplyFallback::No)
    };
    match formatted.filter(|formatted| formatted.format.as_str() == "org.matrix.custom.html") {
        Some(formatted) => shown_body_and_html(body, &formatted.body, reply_fallback),
        None => (body.to_owned(), None),
    }
}

/// The text of the HTML when there is any, so that formatting, which `body`
/// may still spell out in Markdown, never shows. The HTML is the shown one,
/// which is within the budget, so its text can always be read; were it not,
/// nothing would tell what it hides in spoilers and `body` may repeat.
fn preview_plain_text(body: String, html: Option<&str>) -> String {
    let Some(html) = html else {
        return body;
    };
    match formatted_plain_text(html) {
        Some(text) if text.is_empty() => body,
        Some(text) => text,
        None => spoiler_fallback(None),
    }
}

fn room_preview_body(body: &str, is_edited: bool) -> &str {
    if is_edited {
        return body.strip_prefix("* ").unwrap_or(body);
    }

    body
}

fn collapse_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn audio_preview(is_voice_message: bool) -> MessagePreviewData {
    if is_voice_message {
        MessagePreviewData::VoiceMessage
    } else {
        MessagePreviewData::Audio
    }
}
