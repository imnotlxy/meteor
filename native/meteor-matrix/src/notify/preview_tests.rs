use super::*;
use meteor_dto::MessagePreviewData;
use serde_json::json;

fn preview_of(event_type: &str) -> Option<MessagePreviewData> {
    let event = json!({
        "type": event_type,
        "event_id": "$ring",
        "sender": "@bob:localhost",
        "origin_server_ts": 1,
        "content": { "notification_type": "ring", "sender_ts": 1, "lifetime": 90_000 },
    });
    let raw: Raw<AnySyncTimelineEvent> = Raw::new(&event)
        .unwrap_or_else(|error| panic!("{error}"))
        .cast_unchecked();
    let event: AnySyncTimelineEvent =
        serde_json::from_value(event).unwrap_or_else(|error| panic!("{error}"));
    match describe(&raw, &event, false, Audience::Notification)? {
        EventPreview::Message(preview) => Some(preview),
        EventPreview::RoomEvent(_) => panic!("a call notification is no room event"),
    }
}

#[test]
fn a_call_notification_shows_as_an_incoming_call() {
    for event_type in ["org.matrix.msc4075.rtc.notification", "m.rtc.notification"] {
        let preview = preview_of(event_type);

        assert!(
            matches!(preview, Some(MessagePreviewData::IncomingCall)),
            "{event_type}: {preview:?}"
        );
    }
}
