use meteor_dto::{RoomMediaHistoryItemData, RoomMediaKind};
use ruma::{UserId, serde::Raw, user_id};
use serde_json::{Value, json};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const SENDER: &str = "@alice:example.org";

/// As someone else than the sender reads it.
fn room_media_item(
    raw: &Raw<ruma::events::AnySyncTimelineEvent>,
) -> Option<RoomMediaHistoryItemData> {
    room_media_item_of(raw, user_id!("@bob:example.org"))
}

fn room_media_item_of(
    raw: &Raw<ruma::events::AnySyncTimelineEvent>,
    own_user: &UserId,
) -> Option<RoomMediaHistoryItemData> {
    meteor_timeline::project::room_media_history_item(raw, own_user)
}

fn raw_event(
    event_type: &str,
    content: Value,
) -> Result<Raw<ruma::events::AnySyncTimelineEvent>, serde_json::Error> {
    Raw::new(&json!({
        "type": event_type,
        "event_id": "$event",
        "sender": SENDER,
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
    let page = serde_json::to_value(meteor_dto::RoomMediaHistoryPageData {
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

#[test]
fn the_users_own_media_says_so() -> TestResult {
    let image = raw_event(
        "m.room.message",
        json!({"msgtype": "m.image", "body": "cat.png", "url": "mxc://example.org/cat"}),
    )?;

    let own = room_media_item_of(&image, UserId::parse(SENDER)?.as_ref()).ok_or("own item")?;
    let others = room_media_item(&image).ok_or("item")?;

    assert!(own.is_me);
    assert!(!others.is_me);
    Ok(())
}
