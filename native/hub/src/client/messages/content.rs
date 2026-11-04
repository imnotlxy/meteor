//! Turns message content into the parts of the Dart models every view shares:
//! the timeline, the room list, thread and notification previews, and the
//! room media grid. Reading a message in one place keeps them from drifting
//! apart, e.g. on which blurhash an image gets.

use super::spoilers::{formatted_plain_text, media_spoiler_from_event_json};
use crate::client::image_packs::preview_emoticons::{emoticon_spans, spans_plain_text};
use crate::client::media::blurhash::{media_blurhash, valid_blurhash};
use crate::dto::{MessagePreviewData, PreviewThumbnailData, RoomMediaKind};
use matrix_sdk::ruma::{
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
    serde::Raw,
};
use std::time::Duration;

/// An image or a video, as every view of the message reads it.
pub(in crate::client) struct VisualMedia<'a> {
    pub(in crate::client) kind: RoomMediaKind,
    pub(in crate::client) source: &'a MediaSource,
    pub(in crate::client) thumbnail_source: Option<&'a MediaSource>,
    /// Only the unstable field, the one ruma parses; see
    /// [`crate::client::media::blurhash::media_blurhash`] for the one to show.
    pub(in crate::client) info_blurhash: Option<&'a str>,
    pub(in crate::client) width: Option<u32>,
    pub(in crate::client) height: Option<u32>,
    pub(in crate::client) duration_millis: Option<u32>,
    pub(in crate::client) file_name: &'a str,
    pub(in crate::client) mime_type: Option<&'a str>,
    pub(in crate::client) size: Option<u64>,
}

pub(in crate::client) fn visual_media(msgtype: &MessageType) -> Option<VisualMedia<'_>> {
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

/// The form Dart hands back to the media commands.
pub(in crate::client) fn media_source_json(source: &MediaSource) -> Option<String> {
    serde_json::to_string(source).ok()
}

pub(in crate::client) fn duration_millis_u32(duration: Duration) -> Option<u32> {
    u32::try_from(duration.as_millis()).ok()
}

fn uint_u32(value: UInt) -> Option<u32> {
    u32::try_from(value).ok()
}

/// The question of a poll the timeline shows. The SDK timeline only builds
/// polls from unstable MSC3381 start events and hides every other poll event,
/// so the room list and notifications ignore them as well.
pub(in crate::client) fn poll_start_question(event: &AnySyncMessageLikeEvent) -> Option<String> {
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

/// What a media thumbnail needs beyond the message content: ruma models
/// neither MSC4193 spoilers nor the stable blurhash field.
#[derive(Default)]
pub(in crate::client) struct MediaPreviewHints {
    pub(in crate::client) is_spoiler: bool,
    /// From [`crate::client::media::blurhash::media_blurhash`]; the content's own unstable
    /// field is only used without it.
    pub(in crate::client) blurhash: Option<String>,
}

impl MediaPreviewHints {
    /// The spoiler flag belongs to the media, so it comes from the original
    /// even when an edit is shown.
    pub(in crate::client) fn for_event(
        original: &Raw<AnySyncTimelineEvent>,
        applied_edit: Option<&Raw<AnySyncTimelineEvent>>,
    ) -> Self {
        Self {
            is_spoiler: media_spoiler_from_event_json(original.json().get()).is_some(),
            blurhash: media_blurhash(applied_edit.into_iter().chain([original]), None),
        }
    }
}

/// The formatted body of a message type ruma does not model, which keeps
/// `format` and `formatted_body` among its other fields. The spec has such
/// messages shown like `m.text`.
pub(in crate::client) fn custom_formatted_body(msgtype: &MessageType) -> Option<FormattedBody> {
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
pub(in crate::client) fn room_preview_from_msgtype(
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
        let caption = media_caption(caption, formatted_caption, is_edited);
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
    let html = html_body(formatted);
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
pub(in crate::client) fn sticker_preview(sticker: &StickerEventContent) -> MessagePreviewData {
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
) -> Option<String> {
    let caption = preview_plain_text(caption?, html_body(formatted));
    let caption = collapse_whitespace(room_preview_body(caption.trim(), is_edited));
    (!caption.is_empty()).then_some(caption)
}

fn html_body(formatted: Option<&FormattedBody>) -> Option<&str> {
    formatted
        .filter(|formatted| formatted.format.as_str() == "org.matrix.custom.html")
        .map(|formatted| formatted.body.as_str())
}

/// The text of the HTML when there is any, so that formatting, which `body`
/// may still spell out in Markdown, never shows.
fn preview_plain_text(body: &str, html: Option<&str>) -> String {
    html.map(formatted_plain_text)
        .filter(|text| !text.is_empty())
        .unwrap_or_else(|| body.to_owned())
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
