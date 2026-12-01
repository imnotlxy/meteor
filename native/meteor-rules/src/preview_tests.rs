use super::{AppliedEdit, Audience, EventPreview, PreviewOptions, event_preview};
use meteor_dto::MessagePreviewData;
use ruma::{
    events::{AnySyncTimelineEvent, room::message::MessageType},
    serde::Raw,
};
use serde_json::{Value, json};

const AUDIENCES: [Audience; 2] = [Audience::RoomList, Audience::Notification];

fn event(event_type: &str, content: Value) -> Value {
    json!({
        "type": event_type,
        "event_id": "$event",
        "sender": "@bob:localhost",
        "origin_server_ts": 1,
        "content": content,
    })
}

fn raw(event: &Value) -> Raw<AnySyncTimelineEvent> {
    match Raw::new(event) {
        Ok(raw) => raw.cast_unchecked(),
        Err(error) => panic!("static JSON serializes: {error}"),
    }
}

fn preview_with(
    event: &Value,
    edit: Option<AppliedEdit<'_>>,
    audience: Audience,
    hide_unknown_msgtypes: bool,
) -> Option<EventPreview> {
    let raw = raw(event);
    let parsed = match raw.deserialize() {
        Ok(parsed) => parsed,
        Err(error) => panic!("{event}: {error}"),
    };
    let options = PreviewOptions {
        audience,
        hide_unknown_msgtypes,
    };
    event_preview(&raw, &parsed, || edit, &options)
}

/// The preview as JSON, `null` for none.
fn preview(event: &Value, audience: Audience) -> Value {
    match preview_with(event, None, audience, false) {
        Some(EventPreview::Message(preview)) => json!(preview),
        Some(EventPreview::RoomEvent(draft)) => json!(MessagePreviewData::RoomEvent {
            event: draft.into_data("@bob:localhost", "Bob".to_owned(), "@me:localhost"),
        }),
        None => Value::Null,
    }
}

fn text(body: &str) -> Value {
    event(
        "m.room.message",
        json!({ "msgtype": "m.text", "body": body }),
    )
}

fn ring(content: Value) -> Value {
    let mut ring = json!({
        "notification_type": "ring",
        "sender_ts": 1,
        "lifetime": 90_000,
        "m.mentions": { "room": true },
    });
    for (key, value) in content.as_object().into_iter().flatten() {
        ring[key] = value.clone();
    }
    event("org.matrix.msc4075.rtc.notification", ring)
}

#[test]
fn a_message_previews_the_same_for_everyone() {
    for audience in AUDIENCES {
        assert_eq!(
            preview(&text("hello"), audience),
            json!({ "type": "text", "body": "hello" }),
            "{audience:?}"
        );
    }
}

#[test]
fn an_applied_edit_takes_the_place_of_what_the_message_said() {
    let edit = raw(&event(
        "m.room.message",
        json!({
            "msgtype": "m.text",
            "body": "* after",
            "m.new_content": { "msgtype": "m.text", "body": "after" },
            "m.relates_to": { "rel_type": "m.replace", "event_id": "$event" },
        }),
    ));
    let applied = AppliedEdit {
        raw: &edit,
        new_msgtype: MessageType::text_plain("* after"),
    };
    let shown = preview_with(&text("before"), Some(applied), Audience::RoomList, false);
    let Some(EventPreview::Message(MessagePreviewData::Text { body, .. })) = shown else {
        panic!("an edited message shows as text");
    };
    assert_eq!(body, "after");
}

/// Reading an edit takes parsing it, which the walk for a room's preview
/// is spared for every event it passes that shows nothing or takes no edit.
#[test]
fn the_edit_is_only_asked_for_a_message_that_shows() {
    let asked_for = |event: &Value, hide_unknown_msgtypes: bool| {
        let raw = raw(event);
        let parsed = match raw.deserialize() {
            Ok(parsed) => parsed,
            Err(error) => panic!("{event}: {error}"),
        };
        let options = PreviewOptions {
            audience: Audience::RoomList,
            hide_unknown_msgtypes,
        };
        let mut asked = false;
        let edit_in_effect = || {
            asked = true;
            None
        };
        event_preview(&raw, &parsed, edit_in_effect, &options);
        asked
    };
    let custom = event(
        "m.room.message",
        json!({ "msgtype": "org.example.custom", "body": "custom" }),
    );
    let request = event(
        "m.room.message",
        json!({
            "msgtype": "m.key.verification.request",
            "body": "Bob wants to verify, which your client can't do.",
            "from_device": "BOBDEVICE",
            "methods": ["m.sas.v1"],
            "to": "@me:localhost",
        }),
    );
    let sticker = event(
        "m.sticker",
        json!({ "body": "a wave", "url": "mxc://localhost/wave", "info": {} }),
    );
    let mut name = event("m.room.name", json!({ "name": "Renamed" }));
    name["state_key"] = json!("");
    let reaction = event(
        "m.reaction",
        json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": "$e", "key": "+" } }),
    );

    assert!(asked_for(&text("hello"), true));
    assert!(asked_for(&custom, false));
    assert!(!asked_for(&custom, true));
    assert!(!asked_for(&request, false));
    assert!(!asked_for(&sticker, false));
    assert!(!asked_for(&name, false));
    assert!(!asked_for(&reaction, false));
}

#[test]
fn a_message_of_an_unknown_type_shows_unless_those_are_hidden() {
    let custom = event(
        "m.room.message",
        json!({ "msgtype": "org.example.custom", "body": "custom" }),
    );
    for audience in AUDIENCES {
        assert_eq!(
            preview(&custom, audience),
            json!({ "type": "text", "body": "custom" }),
            "{audience:?}"
        );
        assert!(
            preview_with(&custom, None, audience, true).is_none(),
            "{audience:?}"
        );
        assert!(
            preview_with(&text("known"), None, audience, true).is_some(),
            "{audience:?}"
        );
    }
}

#[test]
fn a_state_event_waits_for_the_name_of_its_sender() {
    let mut name = event("m.room.name", json!({ "name": "Launch" }));
    name["state_key"] = json!("");
    for audience in AUDIENCES {
        assert_eq!(
            preview(&name, audience)["type"],
            json!("roomEvent"),
            "{audience:?}"
        );
    }
}

#[test]
fn a_sticker_and_a_poll_preview_the_same_for_everyone() {
    let sticker = event(
        "m.sticker",
        json!({ "body": "wave", "info": {}, "url": "mxc://localhost/wave" }),
    );
    let poll = event(
        "org.matrix.msc3381.poll.start",
        json!({
            "org.matrix.msc1767.text": "Lunch?",
            "org.matrix.msc3381.poll.start": {
                "question": { "org.matrix.msc1767.text": "Lunch?" },
                "kind": "org.matrix.msc3381.poll.disclosed",
                "max_selections": 1,
                "answers": [
                    { "id": "a", "org.matrix.msc1767.text": "Yes" },
                    { "id": "b", "org.matrix.msc1767.text": "No" },
                ],
            },
        }),
    );
    for audience in AUDIENCES {
        assert_eq!(
            preview(&sticker, audience)["type"],
            json!("sticker"),
            "{audience:?}"
        );
        assert_eq!(
            preview(&poll, audience),
            json!({ "type": "poll", "question": "Lunch?" }),
            "{audience:?}"
        );
    }
}

#[test]
fn what_only_aggregates_or_says_nothing_has_no_preview() {
    let reaction = event(
        "m.reaction",
        json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": "$a", "key": "👍" } }),
    );
    let mut redacted = event("m.room.message", json!({}));
    redacted["unsigned"] = json!({ "redacted_because": event("m.room.redaction", json!({})) });
    let custom = event("org.example.custom", json!({ "body": "custom" }));
    for audience in AUDIENCES {
        for silent in [&reaction, &redacted, &custom] {
            assert_eq!(
                preview(silent, audience),
                Value::Null,
                "{audience:?}: {silent}"
            );
        }
    }
}

/// The request is told of by what the app makes of it. Its body is for
/// clients that can't verify, and says so.
#[test]
fn a_verification_request_has_no_preview() {
    let request = event(
        "m.room.message",
        json!({
            "msgtype": "m.key.verification.request",
            "body": "Bob wants to verify, which your client can't do.",
            "from_device": "BOBDEVICE",
            "methods": ["m.sas.v1"],
            "to": "@me:localhost",
        }),
    );
    for audience in AUDIENCES {
        assert_eq!(preview(&request, audience), Value::Null, "{audience:?}");
    }
}

#[test]
fn a_reply_previews_without_the_quote_it_starts_with() {
    let reply = event(
        "m.room.message",
        json!({
            "msgtype": "m.text",
            "body": "> <@me:localhost> earlier\n\nlater",
            "m.relates_to": { "m.in_reply_to": { "event_id": "$earlier" } },
        }),
    );
    for audience in AUDIENCES {
        assert_eq!(
            preview(&reply, audience),
            json!({ "type": "text", "body": "later" }),
            "{audience:?}"
        );
    }
}

/// A reply need not start with the quote older clients put there.
#[test]
fn a_reply_keeps_a_first_line_that_quotes_no_user() {
    let reply = event(
        "m.room.message",
        json!({
            "msgtype": "m.text",
            "body": "> <button> is the tag I mean\nkeep this line",
            "m.relates_to": { "m.in_reply_to": { "event_id": "$q" } },
        }),
    );
    for audience in AUDIENCES {
        assert_eq!(
            preview(&reply, audience),
            json!({ "type": "text", "body": "> <button> is the tag I mean keep this line" }),
            "{audience:?}"
        );
    }
}

#[test]
fn a_spoiler_stays_one_in_the_preview_of_its_image() {
    let image = event(
        "m.room.message",
        json!({
            "msgtype": "m.image",
            "body": "cat.png",
            "url": "mxc://localhost/cat",
            "page.codeberg.everypizza.msc4193.spoiler": true,
        }),
    );
    for audience in AUDIENCES {
        assert_eq!(
            preview(&image, audience)["thumbnail"]["isSpoiler"],
            json!(true),
            "{audience:?}"
        );
    }
}

#[test]
fn a_redacted_sticker_has_no_preview() {
    let mut redacted = event("m.sticker", json!({}));
    redacted["unsigned"] = json!({ "redacted_because": event("m.room.redaction", json!({})) });
    for audience in AUDIENCES {
        assert_eq!(preview(&redacted, audience), Value::Null, "{audience:?}");
    }
}

#[test]
fn a_call_notification_is_the_call_in_the_room_list_and_rings_in_a_notification() {
    let voice = ring(json!({}));
    let video = ring(json!({ "m.call.intent": "video" }));
    assert_eq!(
        preview(&voice, Audience::RoomList),
        json!({ "type": "call", "isVideo": false })
    );
    assert_eq!(
        preview(&video, Audience::RoomList),
        json!({ "type": "call", "isVideo": true })
    );
    for call in [&voice, &video] {
        assert_eq!(
            preview(call, Audience::Notification),
            json!({ "type": "incomingCall" })
        );
    }
}

#[test]
fn a_notification_of_another_slot_is_no_call_in_the_room_list() {
    let elsewhere = ring(json!({ "slot_id": "org.example.other#slot" }));
    assert_eq!(preview(&elsewhere, Audience::RoomList), Value::Null);
    assert_eq!(
        preview(&elsewhere, Audience::Notification),
        json!({ "type": "incomingCall" })
    );
}

#[test]
fn an_invite_of_an_older_kind_of_call_only_rings_in_a_notification() {
    let invite = event(
        "m.call.invite",
        json!({
            "call_id": "call",
            "lifetime": 60_000,
            "offer": { "type": "offer", "sdp": "v=0" },
            "version": "1",
            "party_id": "party",
        }),
    );
    assert_eq!(preview(&invite, Audience::RoomList), Value::Null);
    assert_eq!(
        preview(&invite, Audience::Notification),
        json!({ "type": "incomingCall" })
    );
}

#[test]
fn a_payload_that_is_encrypted_again_is_only_told_of_in_a_notification() {
    let nested = event(
        "m.room.encrypted",
        json!({
            "algorithm": "m.megolm.v1.aes-sha2",
            "ciphertext": "AwgA",
            "sender_key": "key",
            "device_id": "DEVICE",
            "session_id": "session",
        }),
    );
    assert_eq!(preview(&nested, Audience::RoomList), Value::Null);
    assert_eq!(
        preview(&nested, Audience::Notification),
        json!({ "type": "encrypted" })
    );
}
