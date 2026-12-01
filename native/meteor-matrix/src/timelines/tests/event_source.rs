//! "View source": an event as the store holds it, and for an encrypted one
//! its clear copy or why there is none.

use super::settling_previews::until_row;
use super::{Chat, ROOM, Writer, must, room, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::error::OpResult;
use crate::timelines::TimelineTarget;
use crate::timelines::event_source::KeepingPause;
use futures_util::StreamExt;
use meteor_dto::{DecryptionFailureData, EventSourceData};
use ruma::OwnedEventId;
use serde_json::{Value, json};
use tokio::sync::oneshot;

fn plain(body: &str) -> Value {
    json!({ "msgtype": "m.text", "body": body })
}

async fn source_of(chat: &Chat, event_id: &str) -> EventSourceData {
    let event_id = must(OwnedEventId::try_from(event_id));
    must(chat.session.timelines.event_source(room(), &event_id).await)
}

fn parsed(json: &str) -> Value {
    must(serde_json::from_str(json))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_clear_event_shows_as_stored_and_indented() {
    let chat = Chat::start("source-clear", false).await;
    let target = chat.open().await;
    let sent = text("$plain", "hello", 5);
    chat.say(vec![sent.clone()]).await;
    chat.until_bodies(&target, &["hello"]).await;

    let source = source_of(&chat, "$plain").await;

    assert_eq!(source.event_id, "$plain");
    assert_eq!(source.room_id, ROOM);
    assert_eq!(source.sender, BOB);
    assert_eq!(source.timestamp_millis, 5);
    assert_eq!(parsed(&source.json)["content"], sent["content"]);
    assert!(
        source.json.contains("\n  \"content\": {\n"),
        "{}",
        source.json
    );
    assert_eq!(source.decrypted_json, None);
    assert_eq!(source.decryption_failure, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_event_shows_the_ciphertext_and_the_clear_event() {
    let chat = Chat::start("source-decrypted", true).await;
    let bob = Writer::new(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$secret", plain("whispered words"), 7).await;
    let target = chat.open().await;
    chat.say(vec![event]).await;
    chat.until_bodies(&target, &["whispered words"]).await;

    let source = source_of(&chat, "$secret").await;

    let encrypted = parsed(&source.json);
    assert_eq!(encrypted["type"], "m.room.encrypted");
    assert!(encrypted["content"]["ciphertext"].is_string());
    assert!(!source.json.contains("whispered"), "{}", source.json);
    let Some(decrypted) = source.decrypted_json.as_deref() else {
        panic!("no clear event: {source:?}");
    };
    let decrypted = parsed(decrypted);
    assert_eq!(decrypted["type"], "m.room.message");
    assert_eq!(decrypted["content"]["body"], "whispered words");
    assert_eq!(source.decryption_failure, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_without_its_key_shows_only_the_ciphertext_and_why() {
    let chat = Chat::start("source-missing-key", true).await;
    let bob = Writer::new(&chat).await;
    chat.app.server.state().to_device_limit = Some(0);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, session) = bob.encrypted("$locked", plain("locked"), 9).await;
    let target = chat.open().await;
    chat.say(vec![event]).await;
    chat.until_shown(&target, |shown| {
        shown.len() == 1 && shown[0]["content"]["kind"] == "unableToDecrypt"
    })
    .await;

    let source = source_of(&chat, "$locked").await;

    assert_eq!(parsed(&source.json)["type"], "m.room.encrypted");
    assert_eq!(source.decrypted_json, None);
    assert_eq!(
        source.decryption_failure,
        Some(DecryptionFailureData::MissingKey {
            session_id: Some(session)
        })
    );
}

fn is_undecryptable(shown: &[Value]) -> bool {
    shown.len() == 1 && shown[0]["content"]["kind"] == "unableToDecrypt"
}

/// An event shown as undecryptable whose key is held back by the server.
async fn undecryptable(chat: &Chat, id: &str, body: &str) -> (TimelineTarget, String) {
    let bob = Writer::new(chat).await;
    chat.app.server.state().to_device_limit = Some(0);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, session) = bob.encrypted(id, plain(body), 9).await;
    let target = chat.open().await;
    chat.say(vec![event]).await;
    chat.until_shown(&target, is_undecryptable).await;
    (target, session)
}

/// Lets the held key through and returns once the machine has it.
async fn key_arrives(chat: &Chat, session: &str) {
    let machine = chat.session.timelines.inner.crypto.machine();
    let mut received = machine.store().room_keys_received_stream();
    chat.app.server.state().to_device_limit = None;
    while let Some(keys) = received.next().await {
        if must(keys).iter().any(|key| key.session_id == session) {
            return;
        }
    }
    panic!("the key never arrived");
}

async fn source_result(chat: &Chat, event_id: &str) -> OpResult<EventSourceData> {
    let event_id = must(OwnedEventId::try_from(event_id));
    chat.session.timelines.event_source(room(), &event_id).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn opening_first_shows_the_message_and_its_row_as_read() {
    let chat = Chat::start("source-first", true).await;
    let (target, session) = undecryptable(&chat, "$late", "late words").await;
    // Retries of the key's arrival find the event already opened once this
    // lets go, so the timeline and row must not wait for them.
    let held = chat.session.timelines.hold_decrypting().await;
    key_arrives(&chat, &session).await;

    let source = source_of(&chat, "$late").await;

    assert!(source.decrypted_json.is_some(), "{source:?}");
    chat.until_bodies(&target, &["late words"]).await;
    until_row(&chat, ROOM, |row| {
        row["lastMessage"].to_string().contains("late words")
    })
    .await;
    drop(held);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_clear_copy_the_store_refused_is_an_error() {
    let chat = Chat::start("source-refused", true).await;
    let (target, session) = undecryptable(&chat, "$refused", "refused words").await;
    let held = chat.session.timelines.hold_decrypting().await;
    key_arrives(&chat, &session).await;
    let store = chat.account.dir().native().join("meteor.sqlite3");
    let connection = must(rusqlite::Connection::open(store));
    must(connection.execute_batch(
        "CREATE TRIGGER refuse_clear BEFORE UPDATE ON events WHEN NEW.decrypted IS NOT NULL
         BEGIN SELECT RAISE(ABORT, 'refused'); END",
    ));

    let source = source_result(&chat, "$refused").await;

    assert!(source.is_err(), "{source:?}");
    assert!(is_undecryptable(&chat.shown(&target)));
    drop(held);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_while_decrypting_wins_over_the_clear_copy() {
    let chat = Chat::start("source-redacted", true).await;
    let (target, session) = undecryptable(&chat, "$gone", "gone words").await;
    let held = chat.session.timelines.hold_decrypting().await;
    key_arrives(&chat, &session).await;
    let (reached, paused) = oneshot::channel();
    let (resume, resumed) = oneshot::channel();
    chat.session.timelines.pause_next_keeping(KeepingPause {
        reached,
        resume: resumed,
    });
    let timelines = chat.session.timelines.clone();
    let opening = tokio::spawn(async move {
        let event_id = must(OwnedEventId::try_from("$gone"));
        timelines.event_source(room(), &event_id).await
    });
    must(paused.await);
    // Taking the redaction needs the task the gate holds.
    drop(held);

    chat.say(vec![redaction_of("$gone", 20)]).await;
    chat.until_shown(&target, |shown| {
        shown[0]["content"]["redaction"].is_object()
    })
    .await;
    let mut decrypted = chat.session.timelines.inner.security.events_decrypted();
    must(resume.send(()));
    let source = must(must(opening.await));

    assert_eq!(source.decrypted_json, None);
    assert_eq!(
        source.decryption_failure,
        Some(DecryptionFailureData::Redacted)
    );
    assert!(!source.json.contains("ciphertext"), "{}", source.json);
    assert!(chat.shown(&target)[0]["content"]["redaction"].is_object());
    // Nobody is told of a clear copy the redaction kept out of the store.
    assert!(decrypted.try_recv().is_err());
}

fn redaction_of(target: &str, ts: u64) -> Value {
    let mut redaction = text(&format!("$redaction-{ts}"), "", ts);
    redaction["type"] = json!("m.room.redaction");
    redaction["redacts"] = json!(target);
    redaction["content"] = json!({ "redacts": target });
    redaction
}
