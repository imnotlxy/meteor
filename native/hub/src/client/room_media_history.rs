//! The room media grid: pages through the room's history with `/messages`,
//! independently of the live timeline, and keeps only image and video
//! messages.

use super::{blurhash::blurhash_from_raw_event, session::current_client};
use super::{blurhash::valid_blurhash, spoilers::media_spoiler_from_event_json};
use crate::dto::{RoomMediaHistoryItemData, RoomMediaHistoryPageData, RoomMediaKind};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    room::MessagesOptions,
    ruma::{
        RoomId, UInt,
        api::client::filter::RoomEventFilter,
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
            room::{
                MediaSource,
                message::{MessageType, Relation},
            },
        },
        serde::Raw,
    },
};
use std::time::Duration;

const REQUEST_BATCH_SIZE: u32 = 100;
/// Bounds one call when the room is mostly text, so the grid can show what it
/// has and ask again instead of waiting on a long scan.
const MAX_REQUESTS_PER_PAGE: usize = 8;

/// Loads media older than `from` (newest first), or the newest media when
/// `from` is `None`. A missing `next_token` means the start of the room's
/// visible history was reached.
pub async fn load_room_media_history(
    room_id: &str,
    from: Option<&str>,
    limit: u32,
) -> HubResult<RoomMediaHistoryPageData> {
    let room_id = RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = current_client()
        .await?
        .get_room(&room_id)
        .ok_or_else(|| HubError::not_found("Room not found"))?;
    let limit = limit.clamp(1, 100) as usize;

    let mut items = Vec::new();
    let mut token = from.map(str::to_owned);
    for _ in 0..MAX_REQUESTS_PER_PAGE {
        let mut options = MessagesOptions::backward().from(token.as_deref());
        options.limit = UInt::from(REQUEST_BATCH_SIZE);
        options.filter = media_event_filter();
        let messages = room
            .messages(options)
            .await
            .map_err(|error| HubError::sdk("Failed to load room media", &error))?;
        items.extend(
            messages
                .chunk
                .iter()
                .filter_map(|event| room_media_item(event.raw())),
        );
        // Some servers answer the last page with an unchanged token instead
        // of omitting it, which would otherwise page forever.
        let is_stuck = messages.chunk.is_empty() && messages.end.as_deref() == token.as_deref();
        token = if is_stuck { None } else { messages.end };
        if token.is_none() || items.len() >= limit {
            break;
        }
    }

    Ok(RoomMediaHistoryPageData {
        items,
        next_token: token,
    })
}

/// Encrypted events are requested too, since their type only becomes
/// `m.room.message` once the SDK decrypts them.
fn media_event_filter() -> RoomEventFilter {
    let mut filter = RoomEventFilter::default();
    filter.types = Some(vec![
        "m.room.message".to_owned(),
        "m.room.encrypted".to_owned(),
    ]);
    filter
}

/// Redacted and undecryptable events, edits and other message types yield
/// `None`. Stickers are left out like in the image gallery: they are reactions
/// more than shared media.
fn room_media_item(raw: &Raw<AnySyncTimelineEvent>) -> Option<RoomMediaHistoryItemData> {
    let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(event),
    ))) = raw.deserialize()
    else {
        return None;
    };
    if matches!(event.content.relates_to, Some(Relation::Replacement(_))) {
        return None;
    }

    let media = match &event.content.msgtype {
        MessageType::Image(image) => {
            let info = image.info.as_deref();
            MediaFields {
                kind: RoomMediaKind::Image,
                source: &image.source,
                thumbnail_source: info.and_then(|info| info.thumbnail_source.as_ref()),
                info_blurhash: info.and_then(|info| info.blurhash.as_deref()),
                width: info.and_then(|info| info.width),
                height: info.and_then(|info| info.height),
                duration: None,
                file_name: image.filename(),
                mime_type: info.and_then(|info| info.mimetype.as_deref()),
                size: info.and_then(|info| info.size),
            }
        }
        MessageType::Video(video) => {
            let info = video.info.as_deref();
            MediaFields {
                kind: RoomMediaKind::Video,
                source: &video.source,
                thumbnail_source: info.and_then(|info| info.thumbnail_source.as_ref()),
                info_blurhash: info.and_then(|info| info.blurhash.as_deref()),
                width: info.and_then(|info| info.width),
                height: info.and_then(|info| info.height),
                duration: info.and_then(|info| info.duration),
                file_name: video.filename(),
                mime_type: info.and_then(|info| info.mimetype.as_deref()),
                size: info.and_then(|info| info.size),
            }
        }
        _ => return None,
    };

    let spoiler = media_spoiler_from_event_json(raw.json().get());
    Some(RoomMediaHistoryItemData {
        event_id: event.event_id.to_string(),
        kind: media.kind,
        source: serde_json::to_string(media.source).ok()?,
        thumbnail_source: media
            .thumbnail_source
            .and_then(|source| serde_json::to_string(source).ok()),
        blurhash: blurhash_from_raw_event(raw).or_else(|| valid_blurhash(media.info_blurhash)),
        width: media.width.and_then(|width| u32::try_from(width).ok()),
        height: media.height.and_then(|height| u32::try_from(height).ok()),
        duration_millis: media
            .duration
            .and_then(|duration| u32::try_from(duration.as_millis()).ok()),
        file_name: media.file_name.to_owned(),
        mime_type: media.mime_type.map(str::to_owned),
        size: media.size.map(u64::from),
        is_spoiler: spoiler.is_some(),
        spoiler_reason: spoiler.and_then(|spoiler| spoiler.reason),
        timestamp_millis: event.origin_server_ts.get().into(),
    })
}

/// What images and videos have in common, borrowed from the event content.
struct MediaFields<'a> {
    kind: RoomMediaKind,
    source: &'a MediaSource,
    thumbnail_source: Option<&'a MediaSource>,
    info_blurhash: Option<&'a str>,
    width: Option<UInt>,
    height: Option<UInt>,
    duration: Option<Duration>,
    file_name: &'a str,
    mime_type: Option<&'a str>,
    size: Option<UInt>,
}

#[cfg(test)]
mod tests {
    use super::room_media_item;
    use crate::dto::RoomMediaKind;
    use matrix_sdk::ruma::serde::Raw;
    use serde_json::{Value, json};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn raw_event(
        event_type: &str,
        content: Value,
    ) -> Result<Raw<matrix_sdk::ruma::events::AnySyncTimelineEvent>, serde_json::Error> {
        Raw::new(&json!({
            "type": event_type,
            "event_id": "$event",
            "sender": "@alice:example.org",
            "origin_server_ts": 1_700_000_000_000_u64,
            "content": content,
        }))
        .map(Raw::cast_unchecked)
    }

    #[test]
    fn image_message_becomes_an_image_item() -> TestResult {
        let item = room_media_item(&raw_event(
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "cat.png",
                "url": "mxc://example.org/cat",
                "info": {
                    "w": 640,
                    "h": 480,
                    "mimetype": "image/png",
                    "size": 1234,
                    "thumbnail_url": "mxc://example.org/cat-thumb",
                },
            }),
        )?)
        .ok_or("image item")?;

        assert_eq!(item.event_id, "$event");
        assert!(matches!(item.kind, RoomMediaKind::Image));
        assert!(item.source.contains("mxc://example.org/cat"));
        assert!(
            item.thumbnail_source
                .as_deref()
                .is_some_and(|source| source.contains("cat-thumb"))
        );
        assert_eq!(item.width, Some(640));
        assert_eq!(item.height, Some(480));
        assert_eq!(item.size, Some(1234));
        assert_eq!(item.timestamp_millis, 1_700_000_000_000);
        assert!(!item.is_spoiler);
        Ok(())
    }

    #[test]
    fn video_message_keeps_its_thumbnail_and_duration() -> TestResult {
        let item = room_media_item(&raw_event(
            "m.room.message",
            json!({
                "msgtype": "m.video",
                "body": "clip.mp4",
                "url": "mxc://example.org/clip",
                "info": {
                    "duration": 83_500,
                    "mimetype": "video/mp4",
                    "thumbnail_url": "mxc://example.org/clip-thumb",
                },
            }),
        )?)
        .ok_or("video item")?;

        assert!(matches!(item.kind, RoomMediaKind::Video));
        assert_eq!(item.duration_millis, Some(83_500));
        assert_eq!(item.file_name, "clip.mp4");
        assert_eq!(item.mime_type.as_deref(), Some("video/mp4"));
        assert!(
            item.thumbnail_source
                .as_deref()
                .is_some_and(|source| source.contains("clip-thumb"))
        );
        Ok(())
    }

    #[test]
    fn spoiler_flag_and_reason_are_read_from_the_event() -> TestResult {
        let item = room_media_item(&raw_event(
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "secret.png",
                "url": "mxc://example.org/secret",
                "page.codeberg.everypizza.msc4193.spoiler": true,
                "page.codeberg.everypizza.msc4193.spoiler.reason": "plot",
            }),
        )?)
        .ok_or("image item")?;

        assert!(item.is_spoiler);
        assert_eq!(item.spoiler_reason.as_deref(), Some("plot"));
        Ok(())
    }

    #[test]
    fn non_media_redacted_edited_and_encrypted_events_are_skipped() -> TestResult {
        let text = raw_event("m.room.message", json!({"msgtype": "m.text", "body": "hi"}))?;
        let edit = raw_event(
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "* new.png",
                "url": "mxc://example.org/new",
                "m.new_content": {
                    "msgtype": "m.image",
                    "body": "new.png",
                    "url": "mxc://example.org/new",
                },
                "m.relates_to": {"rel_type": "m.replace", "event_id": "$original"},
            }),
        )?;
        let undecrypted = raw_event(
            "m.room.encrypted",
            json!({
                "algorithm": "m.megolm.v1.aes-sha2",
                "ciphertext": "AwgAEn",
                "sender_key": "key",
                "device_id": "DEVICE",
                "session_id": "session",
            }),
        )?;
        let sticker = raw_event(
            "m.sticker",
            json!({"body": "wave", "url": "mxc://example.org/wave", "info": {}}),
        )?;

        for event in [text, edit, undecrypted, sticker] {
            assert!(room_media_item(&event).is_none());
        }
        let redacted = Raw::new(&json!({
            "type": "m.room.message",
            "event_id": "$event",
            "sender": "@alice:example.org",
            "origin_server_ts": 1,
            "content": {},
            "unsigned": {"redacted_because": {
                "type": "m.room.redaction",
                "event_id": "$redaction",
                "sender": "@alice:example.org",
                "origin_server_ts": 2,
                "redacts": "$event",
                "content": {"redacts": "$event"},
            }},
        }))
        .map(Raw::cast_unchecked)?;
        assert!(room_media_item(&redacted).is_none());
        Ok(())
    }

    #[test]
    fn page_serializes_with_the_keys_dart_reads() -> TestResult {
        let item = room_media_item(&raw_event(
            "m.room.message",
            json!({
                "msgtype": "m.video",
                "body": "clip.mp4",
                "url": "mxc://example.org/clip",
                "info": {"duration": 1000},
            }),
        )?)
        .ok_or("video item")?;
        let page = serde_json::to_value(crate::dto::RoomMediaHistoryPageData {
            items: vec![item],
            next_token: Some("t1".to_owned()),
        })?;

        assert_eq!(page["nextToken"], "t1");
        let item = &page["items"][0];
        assert_eq!(item["eventId"], "$event");
        assert_eq!(item["kind"], "video");
        assert_eq!(item["durationMillis"], 1000);
        assert_eq!(item["fileName"], "clip.mp4");
        assert_eq!(item["timestampMillis"], 1_700_000_000_000_i64);
        assert!(item["thumbnailSource"].is_null());
        assert_eq!(item["isSpoiler"], false);
        Ok(())
    }
}
