//! The room's unread counts as pages of history and late keys change what
//! its stored events are: whatever way the row takes them in, the counts are
//! what counting the stored events gives.

use super::super::decrypt::write_decrypted;
use super::{Chat, Writer, must, room, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::rooms::{UnreadState, event_log::with_decrypted};
use meteor_net::testing::Route;
use ruma::{event_id, serde::Raw};
use serde_json::{Value, json};

fn plain(body: &str) -> Value {
    json!({ "msgtype": "m.text", "body": body })
}

fn mention(body: &str) -> Value {
    json!({ "msgtype": "m.text", "body": body, "m.mentions": { "user_ids": [ALICE] } })
}

async fn unread(chat: &Chat) -> UnreadState {
    let state = must(chat.session.rooms.unread_state(room().to_owned()).await);
    must(state.ok_or("the room is not stored"))
}

fn counts(state: &UnreadState) -> (u64, u64, u64) {
    (
        state.notification_count,
        state.highlight_count,
        state.unread_messages,
    )
}

/// Two unread messages, then a hole and a third, with Bob's key in hand:
/// the page that closes the hole is `inside`, as the server lists it.
async fn with_a_hole_in_the_unread(name: &str, inside: impl Fn(&Value) -> Vec<Value>) -> Chat {
    let chat = Chat::start(name, true).await;
    let bob = Writer::new(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let (first, _) = bob.encrypted("$a", plain("a"), 1).await;
    let (missed, _) = bob.encrypted("$missed", mention("missed"), 3).await;
    let page = inside(&missed);
    chat.answer(move |line, _| {
        (line.contains("/messages") && line.contains("from=before-z&"))
            .then(|| Route::ok(json!({ "chunk": page, "start": "start" })))
    });
    chat.say(vec![first, text("$b", "b", 2)]).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["a", "b"]).await;
    assert_eq!(counts(&unread(&chat).await), (2, 0, 2));

    chat.deliver(json!({
        "timeline": [text("$z", "z", 4)],
        "prev_batch": "before-z",
        "limited": true,
    }))
    .await;
    chat.until_bodies(&target, &["a", "b", "missed", "z"]).await;
    chat
}

/// The page puts an event among the unread ones that no count has yet, and
/// decrypting it right after must not take it for one that was counted.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_a_page_puts_among_the_unread_counts_once_decrypted() {
    let chat = with_a_hole_in_the_unread("page-in-unread", |missed| vec![missed.clone()]).await;

    assert_eq!(counts(&unread(&chat).await), (4, 1, 4));
}

/// Servers may list an event twice in a page, and both copies decrypt in
/// one go.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_listed_twice_in_a_page_counts_once() {
    let twice = |missed: &Value| vec![missed.clone(), missed.clone()];
    let chat = with_a_hole_in_the_unread("page-lists-twice", twice).await;

    assert_eq!(counts(&unread(&chat).await), (4, 1, 4));
}

/// The first copy stored is the clear one by the time the second is looked
/// at, which says nothing of what the event counted for before the write.
/// The earlier mention is there so that the counts hold enough to take the
/// second copy for one that counted as a mention all along.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_decrypted_twice_in_one_write_counts_for_what_it_reads_as() {
    let chat = Chat::start("decrypted-twice", true).await;
    let mut wire = text("$e", "", 2);
    wire["type"] = json!("m.room.encrypted");
    wire["content"] = json!({
        "algorithm": "m.megolm.v1.aes-sha2",
        "ciphertext": "AwgA",
        "sender_key": "key",
        "device_id": "DEVICE",
        "session_id": "a session nobody has",
    });
    let earlier = super::event("$a", BOB, 1, mention("a"));
    chat.say(vec![earlier, wire]).await;
    assert_eq!(counts(&unread(&chat).await), (2, 1, 2));
    let stored = chat
        .session
        .store
        .read(|tx| tx.event(room(), event_id!("$e")));
    let stored = must(must(stored.await).ok_or("the event is not stored"));
    let clear = json!({
        "type": "m.room.message",
        "content": mention("hey"),
        "event_id": "$e",
        "sender": BOB,
        "origin_server_ts": 2,
        "room_id": room(),
    });
    let clear = with_decrypted(&stored, must(Raw::new(&clear)).cast_unchecked(), Vec::new());
    let rows = chat.session.rooms.row_refresh();

    let written = chat
        .session
        .store
        .write_replayable(move |tx| write_decrypted(tx, &[clear.clone(), clear], &rows));

    assert_eq!(must(written.await), [event_id!("$e").to_owned()]);
    assert_eq!(counts(&unread(&chat).await), (2, 2, 2));
}
