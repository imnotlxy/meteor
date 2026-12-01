//! What the device's settings leave of a push, and the words it shows with:
//! the rules the app's push handler, the UnifiedPush helper and the
//! notification service extensions each had for themselves.

use super::{
    ALICE, BOB, EVENT, ROOM, assert_status, message, push_response, room_with, signed_in_and_gone,
};
use crate::notify::{NotificationSettings, conclude};
use meteor_dto::{
    CallIntentData, IncomingCallData, IncomingCallKindData, MessagePreviewData,
    PushNotificationData, PushNotificationStatus,
};
use meteor_net::testing::Route;
use serde_json::{Value, json};

fn write_settings(gone: &super::Stopped, settings: Value) {
    let written = std::fs::write(gone.dir.join("settings.json"), settings.to_string());
    assert!(written.is_ok(), "{written:?}");
}

fn mention(id: &str) -> Value {
    let mut event = message(id, BOB, "Alice: look");
    event["content"]["m.mentions"] = json!({ "user_ids": [ALICE] });
    event
}

fn pushed(gone: &super::Stopped, event: Value) {
    let room = room_with(vec![event]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));
}

fn event(preview: MessagePreviewData) -> PushNotificationData {
    PushNotificationData {
        room_name: Some("The room".to_owned()),
        sender_name: Some("Bob".to_owned()),
        preview: Some(preview),
        ..PushNotificationData::empty(PushNotificationStatus::Event, ROOM, EVENT)
    }
}

fn text(body: &str) -> MessagePreviewData {
    MessagePreviewData::Text {
        body: body.to_owned(),
        spans: Vec::new(),
        is_emote: false,
    }
}

fn english() -> NotificationSettings {
    NotificationSettings {
        language: Some("en".to_owned()),
        ..NotificationSettings::default()
    }
}

fn mentions_only() -> NotificationSettings {
    NotificationSettings {
        notify_mentions_only: true,
        ..english()
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_push_comes_with_the_words_it_shows() {
    let gone = signed_in_and_gone("notify-words").await;
    write_settings(&gone, json!({ "language": "en" }));
    pushed(&gone, message(EVENT, BOB, "hello"));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::Event);
    assert_eq!(data.title.as_deref(), Some("The room"));
    assert_eq!(data.body.as_deref(), Some("Bob: hello"));
    assert_eq!(data.text.as_deref(), Some("hello"));
    assert!(!data.is_unreadable);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_words_are_in_the_language_of_the_settings() {
    let gone = signed_in_and_gone("notify-words-chinese").await;
    write_settings(&gone, json!({ "language": "zh_Hans" }));
    pushed(&gone, message(EVENT, BOB, "hello"));

    let data = gone.fetch().await;

    assert_eq!(data.body.as_deref(), Some("Bob：hello"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn mentions_only_holds_back_a_message_that_mentions_nobody() {
    let gone = signed_in_and_gone("notify-mentions-only-plain").await;
    write_settings(&gone, json!({ "notifyMentionsOnly": true }));
    pushed(&gone, message(EVENT, BOB, "hello"));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::FilteredOut);
    assert_eq!((data.title, data.body, data.text), (None, None, None));
    // The setting is of this device's notifications, not of what is unread.
    assert_eq!(gone.account.card().unread.unread_count, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn mentions_only_lets_a_mention_through() {
    let gone = signed_in_and_gone("notify-mentions-only-mention").await;
    write_settings(
        &gone,
        json!({ "notifyMentionsOnly": true, "language": "en" }),
    );
    pushed(&gone, mention(EVENT));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::Event);
    assert!(data.is_mention);
    assert_eq!(data.body.as_deref(), Some("@ Bob: Alice: look"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn with_notifications_off_a_push_shows_nothing_and_asks_the_server_nothing() {
    let gone = signed_in_and_gone("notify-off").await;
    write_settings(&gone, json!({ "notificationsEnabled": false }));
    pushed(&gone, mention(EVENT));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::FilteredOut);
    assert_eq!(gone.server.state().push_room_responses.len(), 1);
    assert_eq!(gone.account.card().unread.unread_count, 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_push_that_could_not_be_looked_at_says_there_is_a_message() {
    let gone = signed_in_and_gone("notify-words-failed").await;
    write_settings(
        &gone,
        json!({ "notifyMentionsOnly": true, "language": "en" }),
    );
    let answer = Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" }));
    gone.server.state().failures.push(("/sync", answer));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::Failed);
    assert_eq!(data.title.as_deref(), Some("Meteor"));
    assert_eq!(data.body.as_deref(), Some("You have a new message"));
    assert!(data.is_unreadable);
}

#[test]
fn a_call_held_back_for_mentions_only_still_says_that_it_rings() {
    let ringing = IncomingCallData {
        room_id: ROOM.to_owned(),
        event_id: EVENT.to_owned(),
        caller: BOB.to_owned(),
        kind: IncomingCallKindData::Ring,
        intent: Some(CallIntentData::Video),
        expires_at_millis: 90_000,
    };
    let mut data = event(MessagePreviewData::IncomingCall);
    data.ringing = Some(ringing.clone());

    let held = conclude(data, &mentions_only());

    assert_status(&held, PushNotificationStatus::FilteredOut);
    assert_eq!(held.ringing, Some(ringing));
    assert_eq!(held.room_name.as_deref(), Some("The room"));
    assert_eq!(held.body, None);
}

#[test]
fn an_event_held_back_before_its_key_still_awaits_it() {
    let mut data = event(MessagePreviewData::Encrypted);
    data.awaiting_key = true;

    let held = conclude(data, &mentions_only());

    assert_status(&held, PushNotificationStatus::FilteredOut);
    assert!(held.awaiting_key);
}

#[test]
fn with_notifications_off_nothing_is_left_of_an_event() {
    let mut data = event(text("hello"));
    data.is_mention = true;
    data.awaiting_key = true;
    let off = NotificationSettings {
        notifications_enabled: false,
        ..english()
    };

    let nothing = conclude(data, &off);

    assert_status(&nothing, PushNotificationStatus::FilteredOut);
    assert!(!nothing.awaiting_key);
    assert_eq!(nothing.room_name, None);
}

#[test]
fn what_shows_as_encrypted_is_unreadable() {
    let read = |data| conclude(data, &english()).is_unreadable;
    let mut awaiting = event(MessagePreviewData::Encrypted);
    awaiting.awaiting_key = true;

    assert!(!read(event(text("hello"))));
    assert!(read(event(MessagePreviewData::Encrypted)));
    assert!(read(event(MessagePreviewData::UnableToDecrypt)));
    assert!(read(awaiting));
    assert!(read(PushNotificationData::failed(ROOM, EVENT, "test")));
}

#[test]
fn what_shows_nothing_has_no_words() {
    for status in [
        PushNotificationStatus::NotFound,
        PushNotificationStatus::FilteredOut,
        PushNotificationStatus::Redacted,
    ] {
        let data = conclude(PushNotificationData::empty(status, ROOM, EVENT), &english());
        assert_eq!((data.title, data.body, data.text), (None, None, None));
    }
}
