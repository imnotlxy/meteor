//! Derives the room list preview (latest message) for a room.
//!
//! The preview and its timestamp double as the room list sort key, so they
//! must match what the chat room timeline shows as its last message. Otherwise
//! opening a room swaps the preview and reorders the list. When a timeline is
//! open its last visible message is used directly; otherwise the room event
//! cache is scanned with the same visibility rules as the timeline projection,
//! and the SDK `latest_event` is only a fallback for rooms without cached events.

use super::blurhash::{blurhash_from_raw_event, valid_blurhash};
use super::preview_emoticons::{emoticon_spans, spans_plain_text};
use super::room_events::{RoomEventDraft, sync_state_event};
use super::spoilers::{media_spoiler_from_event_json, spoiler_safe_body};
use super::timeline::cached_last_message;
use super::timeline_projection::poll_question_from_event_json;
use crate::dto::{MessagePreviewData, PreviewThumbnailData, RoomMessageBriefData};
use matrix_sdk::{
    Room,
    deserialized_responses::TimelineEvent,
    latest_events::LatestEventValue,
    ruma::{
        OwnedEventId, UserId,
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
            room::{
                MediaSource,
                message::{FormattedBody, MessageType, OriginalSyncRoomMessageEvent, Relation},
                redaction::SyncRoomRedactionEvent,
            },
            sticker::StickerEventContent,
        },
        push::Action,
        serde::Raw,
    },
};
use std::collections::{HashMap, HashSet};

/// What a media thumbnail needs beyond the message content: ruma models
/// neither MSC4193 spoilers nor the stable blurhash field.
#[derive(Default)]
pub(super) struct MediaPreviewHints {
    pub(super) is_spoiler: bool,
    pub(super) blurhash: Option<String>,
}

impl MediaPreviewHints {
    /// The spoiler flag belongs to the media, so callers pass the original
    /// event even when previewing an edit.
    pub(super) fn from_raw_event(raw: &Raw<AnySyncTimelineEvent>) -> Self {
        Self {
            is_spoiler: media_spoiler_from_event_json(raw.json().get()).is_some(),
            blurhash: blurhash_from_raw_event(raw),
        }
    }
}

struct LatestVisibleEvent {
    event_id: Option<String>,
    preview: LatestPreview,
    sender_id: String,
    timestamp_millis: i64,
    is_highlighted: bool,
    is_replacement: bool,
}

enum LatestPreview {
    Message(MessagePreviewData),
    /// Names the sender, whose display name is only resolved for the event
    /// that ends up shown.
    RoomEvent(RoomEventDraft),
}

/// Reverse-scan state mirroring how the timeline folds edits and redactions
/// into their targets: scanning newest-first, an edit or redaction is met
/// before the event it applies to.
#[derive(Default)]
struct ScanState {
    latest_edit_for_event: HashMap<OwnedEventId, MessageType>,
    redacted_event_ids: HashSet<OwnedEventId>,
}

pub(super) async fn build_last_message(room: &Room, room_id: &str) -> Option<RoomMessageBriefData> {
    if let Some(message) = build_last_message_from_timeline_cache(room_id).await {
        return Some(message);
    }

    let latest = room.latest_event();
    if let LatestEventValue::LocalIsSending(_)
    | LatestEventValue::LocalHasBeenSent { .. }
    | LatestEventValue::LocalCannotBeSent(_) = latest
    {
        return Some(local_echo_brief(room).await);
    }

    if let Some(message) = build_last_message_from_event_cache(room).await {
        return Some(message);
    }

    match latest {
        LatestEventValue::Remote(event) => {
            let visible = visible_event_from_sdk_latest(&event)?;
            Some(brief_from_visible_event(visible, room).await)
        }
        LatestEventValue::RemoteInvite {
            inviter, timestamp, ..
        } => Some(invite_brief(inviter.as_deref(), timestamp.get().into())),
        LatestEventValue::None
        | LatestEventValue::LocalIsSending(_)
        | LatestEventValue::LocalHasBeenSent { .. }
        | LatestEventValue::LocalCannotBeSent(_) => None,
    }
}

/// Dart words an invite from `preview` and `is_system`, so an invite whose
/// inviter is unknown has no sender at all rather than a made-up one.
fn invite_brief(inviter: Option<&UserId>, timestamp_millis: i64) -> RoomMessageBriefData {
    let sender_id = inviter.map(UserId::to_string).unwrap_or_default();
    RoomMessageBriefData {
        event_id: None,
        preview: MessagePreviewData::Invitation,
        timestamp_millis,
        sender_id: sender_id.clone(),
        sender_name: sender_id,
        is_own_message: false,
        is_system: true,
        is_mention: false,
        is_replacement: false,
    }
}

async fn local_echo_brief(room: &Room) -> RoomMessageBriefData {
    let timestamp_millis = room
        .latest_event_timestamp()
        .map(|t| t.get().into())
        .unwrap_or(0);
    let own_user_id = room.own_user_id().to_string();
    let sender_name = get_sender_display_name(room, &own_user_id)
        .await
        .unwrap_or_else(|| own_user_id.clone());
    RoomMessageBriefData {
        event_id: None,
        preview: MessagePreviewData::Sending,
        timestamp_millis,
        sender_id: own_user_id,
        sender_name,
        is_own_message: true,
        is_system: false,
        is_mention: false,
        is_replacement: false,
    }
}

async fn build_last_message_from_timeline_cache(room_id: &str) -> Option<RoomMessageBriefData> {
    let latest_message = cached_last_message(room_id).await?;
    Some(RoomMessageBriefData {
        event_id: latest_message.event_id.clone(),
        preview: latest_message.preview.clone(),
        timestamp_millis: latest_message.timestamp_millis,
        sender_id: latest_message.sender_id.clone(),
        sender_name: latest_message.sender_name.clone(),
        is_own_message: latest_message.is_me,
        is_system: latest_message.is_system,
        is_mention: latest_message.is_highlighted,
        is_replacement: false,
    })
}

async fn build_last_message_from_event_cache(room: &Room) -> Option<RoomMessageBriefData> {
    let (event_cache, _drop_handles) = room.event_cache().await.ok()?;
    let mut scan_state = ScanState::default();
    let latest = event_cache
        .rfind_map_event_in_memory_by(|event| latest_visible_event(event, &mut scan_state))
        .await
        .ok()??;

    Some(brief_from_visible_event(latest, room).await)
}

/// The SDK may hand back the edit event itself as the latest event; the
/// timeline would instead show the edited original, so fold the edit in here.
/// Only the edit's own timestamp is at hand, so the result is flagged as a
/// replacement rather than passed off as the original.
fn visible_event_from_sdk_latest(event: &TimelineEvent) -> Option<LatestVisibleEvent> {
    let mut scan_state = ScanState::default();
    if let Some(visible) = latest_visible_event(event, &mut scan_state) {
        return Some(visible);
    }
    let (edited_event_id, edited_msgtype) = scan_state.latest_edit_for_event.into_iter().next()?;
    Some(LatestVisibleEvent {
        event_id: Some(edited_event_id.to_string()),
        preview: LatestPreview::Message(room_preview_from_msgtype(
            &edited_msgtype,
            true,
            &MediaPreviewHints::from_raw_event(event.raw()),
        )),
        sender_id: event.sender()?.to_string(),
        timestamp_millis: event_timestamp_millis(event),
        is_highlighted: is_highlighted(event),
        is_replacement: true,
    })
}

async fn brief_from_visible_event(event: LatestVisibleEvent, room: &Room) -> RoomMessageBriefData {
    let sender_name = get_sender_display_name(room, &event.sender_id)
        .await
        .unwrap_or_else(|| event.sender_id.clone());
    let own_user_id = room.own_user_id().as_str();
    let (preview, is_system) = match event.preview {
        LatestPreview::Message(preview) => (preview, false),
        LatestPreview::RoomEvent(draft) => (
            MessagePreviewData::RoomEvent {
                event: draft.into_data(&event.sender_id, sender_name.clone(), own_user_id),
            },
            true,
        ),
    };
    RoomMessageBriefData {
        event_id: event.event_id,
        preview,
        timestamp_millis: event.timestamp_millis,
        is_own_message: event.sender_id == own_user_id,
        sender_id: event.sender_id,
        sender_name,
        is_system,
        is_mention: event.is_highlighted,
        is_replacement: event.is_replacement,
    }
}

/// Mirrors `timeline_item_is_visible_message` / `timeline_item_to_chat_message`
/// for raw cached events so the room list agrees with the open timeline.
fn latest_visible_event(
    event: &TimelineEvent,
    scan_state: &mut ScanState,
) -> Option<LatestVisibleEvent> {
    let sender_id = event.sender()?.to_string();
    let timestamp_millis = event_timestamp_millis(event);

    let preview = if event.kind.is_utd() {
        LatestPreview::Message(MessagePreviewData::UnableToDecrypt)
    } else {
        match event.raw().deserialize().ok()? {
            AnySyncTimelineEvent::MessageLike(message_like) => LatestPreview::Message(
                visible_message_like_content(event, message_like, scan_state)?,
            ),
            AnySyncTimelineEvent::State(state) => {
                LatestPreview::RoomEvent(sync_state_event(state)?)
            }
        }
    };

    Some(LatestVisibleEvent {
        event_id: event.event_id().map(|event_id| event_id.to_string()),
        preview,
        sender_id,
        timestamp_millis,
        is_highlighted: is_highlighted(event),
        is_replacement: false,
    })
}

/// The same per-event check the SDK timeline uses for
/// `EventTimelineItem::is_highlighted`, evaluated by the SDK against the
/// user's push rules when the event was synced.
fn is_highlighted(event: &TimelineEvent) -> bool {
    event
        .push_actions()
        .is_some_and(|actions| actions.iter().any(Action::is_highlight))
}

fn visible_message_like_content(
    event: &TimelineEvent,
    message_like: AnySyncMessageLikeEvent,
    scan_state: &mut ScanState,
) -> Option<MessagePreviewData> {
    match message_like {
        AnySyncMessageLikeEvent::RoomMessage(SyncMessageLikeEvent::Original(message)) => {
            visible_room_message_content(message, event.raw(), scan_state)
        }
        AnySyncMessageLikeEvent::Sticker(SyncMessageLikeEvent::Original(sticker)) => {
            (!scan_state.redacted_event_ids.contains(&sticker.event_id))
                .then(|| sticker_preview(&sticker.content))
        }
        AnySyncMessageLikeEvent::RoomRedaction(SyncRoomRedactionEvent::Original(redaction)) => {
            if let Some(redacts) = redaction.redacts.or(redaction.content.redacts) {
                scan_state.redacted_event_ids.insert(redacts);
            }
            None
        }
        _ => {
            let json = serde_json::from_str(event.raw().json().get()).ok()?;
            poll_question_from_event_json(&json)
                .map(|question| MessagePreviewData::Poll { question })
        }
    }
}

fn visible_room_message_content(
    message: OriginalSyncRoomMessageEvent,
    raw: &Raw<AnySyncTimelineEvent>,
    scan_state: &mut ScanState,
) -> Option<MessagePreviewData> {
    if scan_state.redacted_event_ids.contains(&message.event_id) {
        return None;
    }
    match message.content.relates_to {
        Some(Relation::Replacement(replacement)) => {
            scan_state
                .latest_edit_for_event
                .entry(replacement.event_id)
                .or_insert(replacement.new_content.msgtype);
            return None;
        }
        // Hidden from the main timeline, which only shows the thread root.
        Some(Relation::Thread(_)) => return None,
        _ => {}
    }
    if matches!(message.content.msgtype, MessageType::VerificationRequest(_)) {
        return None;
    }

    let edited_msgtype = scan_state.latest_edit_for_event.remove(&message.event_id);
    let is_edited = edited_msgtype.is_some();
    let msgtype = edited_msgtype.unwrap_or(message.content.msgtype);
    Some(room_preview_from_msgtype(
        &msgtype,
        is_edited,
        &MediaPreviewHints::from_raw_event(raw),
    ))
}

/// The preview of a message's content, shared by the room list (from both
/// the open timeline and the event cache), thread previews and notifications.
pub(super) fn room_preview_from_msgtype(
    msgtype: &MessageType,
    is_edited: bool,
    hints: &MediaPreviewHints,
) -> MessagePreviewData {
    match msgtype {
        MessageType::Image(image) => {
            let info = image.info.as_deref();
            return MessagePreviewData::Image {
                caption: media_caption(image.caption(), image.formatted_caption(), is_edited),
                thumbnail: preview_thumbnail(
                    &image.source,
                    info.and_then(|info| info.thumbnail_source.as_ref()),
                    info.and_then(|info| info.blurhash.as_deref()),
                    hints,
                ),
            };
        }
        MessageType::Video(video) => {
            let info = video.info.as_deref();
            return MessagePreviewData::Video {
                caption: media_caption(video.caption(), video.formatted_caption(), is_edited),
                thumbnail: info
                    .and_then(|info| info.thumbnail_source.as_ref())
                    .and_then(|thumbnail| {
                        preview_thumbnail(
                            thumbnail,
                            None,
                            info.and_then(|info| info.blurhash.as_deref()),
                            hints,
                        )
                    }),
            };
        }
        _ => {}
    }
    let (body, formatted) = match msgtype {
        MessageType::Audio(audio) => (audio.caption().unwrap_or(""), audio.formatted_caption()),
        MessageType::File(file) => (file.caption().unwrap_or(""), file.formatted_caption()),
        MessageType::Text(text) => (text.body.as_str(), text.formatted.as_ref()),
        MessageType::Notice(notice) => (notice.body.as_str(), notice.formatted.as_ref()),
        MessageType::Emote(emote) => (emote.body.as_str(), emote.formatted.as_ref()),
        other => (other.body(), None),
    };
    let html = html_body(formatted);
    if let Some(spans) = html.and_then(emoticon_spans) {
        let body = spans_plain_text(&spans);
        if !body.is_empty() {
            return MessagePreviewData::Text { body, spans };
        }
    }
    let body = spoiler_safe_body(body, html);
    let body = body.trim();
    if !body.is_empty() {
        return text_preview(body, is_edited);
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
pub(super) fn sticker_preview(sticker: &StickerEventContent) -> MessagePreviewData {
    let body = collapse_whitespace(&sticker.body);
    MessagePreviewData::Sticker {
        body: (!body.is_empty()).then_some(body),
        thumbnail: preview_thumbnail(
            &MediaSource::from(sticker.source.clone()),
            None,
            sticker.info.blurhash.as_deref(),
            &MediaPreviewHints::default(),
        ),
    }
}

fn preview_thumbnail(
    source: &MediaSource,
    thumbnail_source: Option<&MediaSource>,
    blurhash: Option<&str>,
    hints: &MediaPreviewHints,
) -> Option<PreviewThumbnailData> {
    Some(PreviewThumbnailData {
        source: serde_json::to_string(source).ok()?,
        thumbnail_source: thumbnail_source.and_then(|source| serde_json::to_string(source).ok()),
        blurhash: valid_blurhash(blurhash).or_else(|| hints.blurhash.clone()),
        is_spoiler: hints.is_spoiler,
    })
}

fn media_caption(
    caption: Option<&str>,
    formatted: Option<&FormattedBody>,
    is_edited: bool,
) -> Option<String> {
    let caption = spoiler_safe_body(caption?, html_body(formatted));
    let caption = collapse_whitespace(room_preview_body(caption.trim(), is_edited));
    (!caption.is_empty()).then_some(caption)
}

fn html_body(formatted: Option<&FormattedBody>) -> Option<&str> {
    formatted
        .filter(|formatted| formatted.format.as_str() == "org.matrix.custom.html")
        .map(|formatted| formatted.body.as_str())
}

fn text_preview(body: &str, is_edited: bool) -> MessagePreviewData {
    MessagePreviewData::Text {
        body: collapse_whitespace(room_preview_body(body, is_edited)),
        spans: Vec::new(),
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

fn event_timestamp_millis(event: &TimelineEvent) -> i64 {
    event.timestamp().map(|t| t.get().into()).unwrap_or(0)
}

async fn get_sender_display_name(room: &Room, user_id: &str) -> Option<String> {
    let parsed_id = UserId::parse(user_id).ok()?;
    room.get_member(&parsed_id)
        .await
        .ok()
        .flatten()
        .and_then(|m| m.display_name().map(|d| d.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::{
        LatestPreview, ScanState, invite_brief, latest_visible_event, local_echo_brief,
        visible_event_from_sdk_latest,
    };
    use crate::client::test_homeserver::{OWN_USER_ID, Requests, routed_client_with_state};
    use crate::dto::{MessagePreviewData, PreviewTextSpanData, PreviewThumbnailData};
    use matrix_sdk::{
        deserialized_responses::TimelineEvent,
        ruma::{
            push::{Action, Tweak},
            room_id,
            serde::Raw,
        },
    };
    use serde_json::{Value, json};

    const BLURHASH: &str = "LEHV6nWB2yk8pyo0adR*.7kCMdnj";

    fn event(event_type: &str, content: Value) -> TimelineEvent {
        let raw = Raw::new(&json!({
            "type": event_type,
            "event_id": "$event",
            "sender": "@bob:localhost",
            "origin_server_ts": 1,
            "content": content,
        }))
        .map(Raw::cast_unchecked)
        .unwrap_or_else(|_| unreachable!("static JSON serializes"));
        TimelineEvent::from_plaintext(raw)
    }

    fn preview(event: &TimelineEvent) -> Option<MessagePreviewData> {
        match latest_visible_event(event, &mut ScanState::default())?.preview {
            LatestPreview::Message(preview) => Some(preview),
            LatestPreview::RoomEvent(_) => None,
        }
    }

    fn text(body: &str) -> TimelineEvent {
        event(
            "m.room.message",
            json!({ "msgtype": "m.text", "body": body }),
        )
    }

    fn is_highlighted(event: &TimelineEvent) -> bool {
        latest_visible_event(event, &mut ScanState::default())
            .is_some_and(|visible| visible.is_highlighted)
    }

    #[test]
    fn only_events_whose_push_actions_highlight_are_mentions() {
        let mut mention = text("@tpl1 look");
        mention.set_push_actions(vec![
            Action::Notify,
            Action::SetTweak(Tweak::Highlight(true.into())),
        ]);
        let mut plain = text("just chatting");
        plain.set_push_actions(vec![Action::Notify]);
        let mut explicitly_not_highlighted = text("muted highlight");
        explicitly_not_highlighted.set_push_actions(vec![
            Action::Notify,
            Action::SetTweak(Tweak::Highlight(false.into())),
        ]);

        assert!(is_highlighted(&mention));
        assert!(!is_highlighted(&plain));
        assert!(!is_highlighted(&explicitly_not_highlighted));
        assert!(!is_highlighted(&text("no push actions computed")));
    }

    #[test]
    fn image_previews_carry_caption_and_thumbnail() {
        let image = event(
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "Sunset over the bay",
                "filename": "sunset.jpg",
                "url": "mxc://localhost/sunset",
                "info": {
                    "thumbnail_url": "mxc://localhost/sunset-thumb",
                    "blurhash": BLURHASH,
                },
            }),
        );
        assert_eq!(
            preview(&image),
            Some(MessagePreviewData::Image {
                caption: Some("Sunset over the bay".to_owned()),
                thumbnail: Some(PreviewThumbnailData {
                    source: r#"{"url":"mxc://localhost/sunset"}"#.to_owned(),
                    thumbnail_source: Some(r#"{"url":"mxc://localhost/sunset-thumb"}"#.to_owned()),
                    blurhash: Some(BLURHASH.to_owned()),
                    is_spoiler: false,
                }),
            })
        );
    }

    #[test]
    fn image_without_caption_has_none_and_spoilers_are_flagged() {
        let image = event(
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "cat.png",
                "url": "mxc://localhost/cat",
                "m.spoiler": {},
                "info": { "blurhash": BLURHASH },
            }),
        );
        assert_eq!(
            preview(&image),
            Some(MessagePreviewData::Image {
                caption: None,
                thumbnail: Some(PreviewThumbnailData {
                    source: r#"{"url":"mxc://localhost/cat"}"#.to_owned(),
                    thumbnail_source: None,
                    blurhash: Some(BLURHASH.to_owned()),
                    is_spoiler: true,
                }),
            })
        );
    }

    #[test]
    fn encrypted_thumbnails_are_kept() {
        let encrypted_file = |url: &str| {
            json!({
                "url": url,
                "key": {
                    "kty": "oct",
                    "key_ops": ["encrypt", "decrypt"],
                    "alg": "A256CTR",
                    "k": "qcHVMSgYg-71CauWBezXI5qkaRb0LuIy-Wx5kIaHMIA",
                    "ext": true,
                },
                "iv": "X85+XgHN+HEAAAAAAAAAAA",
                "hashes": { "sha256": "5qG4fFnbbVdlAB1Q72JDKwCagV6Dbkx9uds4rSak37c" },
                "v": "v2",
            })
        };
        let image = event(
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "secret.png",
                "file": encrypted_file("mxc://localhost/secret"),
                "info": { "thumbnail_file": encrypted_file("mxc://localhost/secret-thumb") },
            }),
        );
        let Some(MessagePreviewData::Image {
            thumbnail: Some(thumbnail),
            ..
        }) = preview(&image)
        else {
            panic!("expected an image preview with a thumbnail");
        };
        assert!(thumbnail.source.contains("mxc://localhost/secret"));
        assert!(
            thumbnail
                .thumbnail_source
                .is_some_and(|source| source.contains("mxc://localhost/secret-thumb"))
        );
    }

    #[test]
    fn videos_only_use_their_own_thumbnail() {
        let with_thumbnail = event(
            "m.room.message",
            json!({
                "msgtype": "m.video",
                "body": "clip.mp4",
                "url": "mxc://localhost/clip",
                "info": { "thumbnail_url": "mxc://localhost/clip-thumb" },
            }),
        );
        assert_eq!(
            preview(&with_thumbnail),
            Some(MessagePreviewData::Video {
                caption: None,
                thumbnail: Some(PreviewThumbnailData {
                    source: r#"{"url":"mxc://localhost/clip-thumb"}"#.to_owned(),
                    thumbnail_source: None,
                    blurhash: None,
                    is_spoiler: false,
                }),
            })
        );
        let without_thumbnail = event(
            "m.room.message",
            json!({
                "msgtype": "m.video",
                "body": "Look at this",
                "filename": "clip.mp4",
                "url": "mxc://localhost/clip",
            }),
        );
        assert_eq!(
            preview(&without_thumbnail),
            Some(MessagePreviewData::Video {
                caption: Some("Look at this".to_owned()),
                thumbnail: None,
            })
        );
    }

    #[test]
    fn stickers_carry_their_description_and_image() {
        let sticker = event(
            "m.sticker",
            json!({
                "body": "😺",
                "url": "mxc://localhost/cat-sticker",
                "info": {},
            }),
        );
        assert_eq!(
            preview(&sticker),
            Some(MessagePreviewData::Sticker {
                body: Some("😺".to_owned()),
                thumbnail: Some(PreviewThumbnailData {
                    source: r#"{"url":"mxc://localhost/cat-sticker"}"#.to_owned(),
                    thumbnail_source: None,
                    blurhash: None,
                    is_spoiler: false,
                }),
            })
        );
    }

    #[test]
    fn text_with_custom_emoticons_has_spans() {
        let text = event(
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "Party :party:",
                "format": "org.matrix.custom.html",
                "formatted_body": "Party <img data-mx-emoticon src=\"mxc://localhost/party\" alt=\":party:\" title=\":party:\" height=\"32\" />",
            }),
        );
        assert_eq!(
            preview(&text),
            Some(MessagePreviewData::Text {
                body: "Party :party:".to_owned(),
                spans: vec![
                    PreviewTextSpanData::Text {
                        text: "Party ".to_owned()
                    },
                    PreviewTextSpanData::Emoticon {
                        url: "mxc://localhost/party".to_owned(),
                        shortcode: ":party:".to_owned(),
                    },
                ],
            })
        );
    }

    #[test]
    fn plain_text_has_no_spans() {
        let text = event(
            "m.room.message",
            json!({ "msgtype": "m.text", "body": "hello\n  world" }),
        );
        assert_eq!(
            preview(&text),
            Some(MessagePreviewData::Text {
                body: "hello world".to_owned(),
                spans: Vec::new(),
            })
        );
    }

    #[test]
    fn the_latest_event_keeps_its_event_id() {
        let visible = latest_visible_event(&text("hello"), &mut ScanState::default());
        assert_eq!(
            visible.and_then(|visible| visible.event_id).as_deref(),
            Some("$event")
        );
    }

    #[test]
    fn an_edit_without_its_original_is_flagged_as_a_replacement() {
        let edit = event(
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "* fixed",
                "m.new_content": { "msgtype": "m.text", "body": "fixed" },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
            }),
        );
        let Some(visible) = visible_event_from_sdk_latest(&edit) else {
            panic!("the edit is not shown as its original");
        };
        assert_eq!(visible.event_id.as_deref(), Some("$original"));
        assert!(visible.is_replacement);
        assert!(
            !latest_visible_event(&text("hello"), &mut ScanState::default())
                .is_some_and(|visible| visible.is_replacement)
        );
    }

    #[test]
    fn an_invite_from_an_unknown_inviter_names_no_sender() {
        let brief = invite_brief(None, 5);
        assert_eq!(brief.sender_id, "");
        assert_eq!(brief.sender_name, "");
        assert!(brief.is_system);
    }

    #[tokio::test]
    async fn a_local_echo_is_sent_under_the_own_display_name() {
        const ROOM: &str = "!echo:localhost";
        let state = vec![json!({
            "type": "m.room.member",
            "state_key": OWN_USER_ID,
            "sender": OWN_USER_ID,
            "event_id": "$own-name",
            "origin_server_ts": 3,
            "content": { "membership": "join", "displayname": "Mina" },
        })];
        let client = routed_client_with_state(ROOM, state, Requests::default(), |_| None).await;
        let Some(room) = client.get_room(room_id!("!echo:localhost")) else {
            panic!("the synced room is missing");
        };

        let brief = local_echo_brief(&room).await;

        assert_eq!(brief.sender_name, "Mina");
        assert!(brief.is_own_message);
    }
}
