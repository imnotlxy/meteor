//! Rows whose preview takes older history: every way of getting there starts
//! the walk without waiting for a sync, and the row holds its place meanwhile.

use super::{Chat, ROOM, Writer, event, room, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::runtime::testing::{Heard, member, new_room};
use meteor_net::testing::Route;
use serde_json::{Value, json};

const OTHER: &str = "!other:localhost";

/// Every state of the room's row so far, from lists and single changes alike.
pub(super) fn rows_of(heard: &[Heard], id: &str) -> Vec<Value> {
    let mut rows = Vec::new();
    for heard in heard {
        match heard.name {
            "room_list" => rows.extend(heard.data.as_array().into_iter().flatten().cloned()),
            "room_summary" => rows.push(heard.data.clone()),
            _ => {}
        }
    }
    rows.retain(|row| row["id"] == id);
    rows
}

pub(super) async fn until_row(chat: &Chat, id: &str, wanted: impl Fn(&Value) -> bool) {
    chat.app
        .heard
        .until(|heard| rows_of(heard, id).last().is_some_and(&wanted))
        .await;
}

fn last_row(chat: &Chat) -> Value {
    let rows = rows_of(&chat.app.heard.all(), ROOM);
    rows.last().cloned().unwrap_or_default()
}

fn says(row: &Value, words: &str) -> bool {
    row["lastMessage"].to_string().contains(words)
}

pub(super) fn shows_edit_of_original(row: &Value) -> bool {
    row["lastMessage"]["eventId"] == "$original"
        && row["lastMessage"]["isReplacement"] == false
        && says(row, "edited")
}

async fn until_row_says(chat: &Chat, id: &str, words: &str) {
    until_row(chat, id, |row| says(row, words)).await;
}

fn reaction(id: &str, ts: u64) -> Value {
    let mut reaction = event(
        id,
        BOB,
        ts,
        json!({ "m.relates_to": {
            "rel_type": "m.annotation",
            "event_id": "$somewhere",
            "key": "+1",
        } }),
    );
    reaction["type"] = json!("m.reaction");
    reaction
}

fn redaction_of(target: &str, ts: u64) -> Value {
    let mut redaction = event("$redaction", BOB, ts, json!({ "redacts": target }));
    redaction["type"] = json!("m.room.redaction");
    redaction["redacts"] = json!(target);
    redaction
}

pub(super) fn edit_of(target: &str, body: &str) -> Value {
    json!({
        "msgtype": "m.text",
        "body": format!("* {body}"),
        "m.new_content": { "msgtype": "m.text", "body": body },
        "m.relates_to": { "rel_type": "m.replace", "event_id": target },
    })
}

fn older_page(events: Vec<Value>) -> impl FnMut(&str, &Value) -> Option<Route> + Send + 'static {
    move |line, _| {
        line.contains("from=t1")
            .then(|| Route::ok(json!({ "chunk": events.clone(), "start": "t1" })))
    }
}

fn after_a_gap(events: Vec<Value>) -> Value {
    json!({ "timeline": events, "prev_batch": "t1", "limited": true })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn redacting_the_only_stored_message_brings_back_the_one_before_it() {
    let chat = Chat::start("redacted-newest", false).await;
    chat.answer(older_page(vec![text("$older", "older", 1)]));
    chat.deliver(after_a_gap(vec![text("$new", "newest", 2)]))
        .await;
    until_row_says(&chat, ROOM, "newest").await;

    chat.say(vec![redaction_of("$new", 3)]).await;

    until_row_says(&chat, ROOM, "older").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_of_something_not_stored_fetches_it() {
    let chat = Chat::start("orphan-edit", false).await;
    chat.app.sync_rooms(json!({})).await;
    chat.answer(|line, _| {
        line.contains("/event/")
            .then(|| Route::ok(text("$original", "first", 1)))
    });

    chat.say(vec![event("$edit", BOB, 3, edit_of("$original", "edited"))])
        .await;

    until_row(&chat, ROOM, shows_edit_of_original).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_with_nothing_visible_after_it_looks_behind_it() {
    let chat = Chat::start("invisible-after-gap", false).await;
    chat.app.sync_rooms(json!({})).await;
    chat.answer(older_page(vec![text("$missed", "missed", 2)]));

    chat.deliver(after_a_gap(vec![reaction("$reaction", 3)]))
        .await;

    until_row_says(&chat, ROOM, "missed").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn hiding_what_the_row_shows_looks_for_what_came_before() {
    let chat = Chat::start("hidden-newest", false).await;
    chat.answer(older_page(vec![text("$older", "older", 1)]));
    let unknown = json!({ "msgtype": "com.example.unknown", "body": "strange" });
    chat.deliver(after_a_gap(vec![event("$new", BOB, 2, unknown)]))
        .await;
    until_row_says(&chat, ROOM, "strange").await;

    chat.account.settings().set_hide_unknown_events(true);

    until_row_says(&chat, ROOM, "older").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_row_keeps_what_it_showed_until_history_answers() {
    let chat = Chat::start("kept-while-walking", false).await;
    let unknown = json!({ "msgtype": "com.example.unknown", "body": "strange" });
    chat.answer(older_page(vec![text("$older", "older", 1)]));
    chat.deliver(after_a_gap(vec![event("$new", BOB, 7, unknown)]))
        .await;
    until_row_says(&chat, ROOM, "strange").await;
    let held = chat.app.server.requests.hold("/messages");

    chat.account.settings().set_hide_unknown_events(true);

    held.until_arrived().await;
    let row = last_row(&chat);
    assert_eq!(row["lastMessage"]["eventId"], "$new", "{row}");
    assert_eq!(row["lastMessage"]["timestampMillis"], 7, "{row}");
    held.release();
    until_row_says(&chat, ROOM, "older").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn history_proven_empty_clears_what_the_row_kept() {
    let chat = Chat::start("kept-then-empty", false).await;
    let unknown = json!({ "msgtype": "com.example.unknown", "body": "strange" });
    chat.answer(older_page(Vec::new()));
    chat.deliver(after_a_gap(vec![event("$new", BOB, 7, unknown)]))
        .await;
    until_row_says(&chat, ROOM, "strange").await;

    chat.account.settings().set_hide_unknown_events(true);

    until_row(&chat, ROOM, |row| row["lastMessage"].is_null()).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failing_history_leaves_what_the_row_kept() {
    let chat = Chat::start("kept-on-failure", false).await;
    let unknown = json!({ "msgtype": "com.example.unknown", "body": "strange" });
    chat.answer(|line, _| {
        line.contains("from=t1")
            .then(|| Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" })))
    });
    chat.deliver(after_a_gap(vec![event("$new", BOB, 7, unknown)]))
        .await;
    until_row_says(&chat, ROOM, "strange").await;
    let held = chat.app.server.requests.hold("from=t1");

    chat.account.settings().set_hide_unknown_events(true);

    held.until_arrived().await;
    held.release();
    chat.app.sync_rooms(json!({})).await;
    let row = last_row(&chat);
    assert_eq!(row["lastMessage"]["eventId"], "$new", "{row}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_original_from_the_server_is_decrypted_with_a_key_at_hand() {
    let chat = Chat::start("encrypted-original", true).await;
    let bob = Writer::new(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let (original, _) = bob.encrypted("$original", plain("first"), 1).await;
    let (edit, _) = bob
        .encrypted("$edit", edit_of("$original", "edited"), 2)
        .await;
    chat.answer(move |line, _| {
        line.contains("/event/")
            .then(|| Route::ok(original.clone()))
    });

    chat.deliver(after_a_gap(vec![edit])).await;

    until_row(&chat, ROOM, shows_edit_of_original).await;
}

fn plain(body: &str) -> Value {
    json!({ "msgtype": "m.text", "body": body })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_shows_its_history_while_another_is_still_waiting_for_its_own() {
    let chat = Chat::start("rooms-apart", true).await;
    let bob = Writer::new(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let (secret, _) = bob.encrypted("$message", plain("secret"), 1).await;
    chat.answer(move |line, _| {
        if line.contains("other") {
            let mut older = text("$slow", "slow", 1);
            older["room_id"] = json!(OTHER);
            return Some(Route::ok(json!({ "chunk": [older], "start": "t1" })));
        }
        line.contains("from=t1")
            .then(|| Route::ok(json!({ "chunk": [secret.clone()], "start": "t1" })))
    });
    let held = chat.app.server.requests.hold("other");
    let mut other = new_room(vec![member(ALICE, "join", None)], false);
    let mut invisible = reaction("$other-reaction", 2);
    invisible["room_id"] = json!(OTHER);
    other["timeline"] = json!([invisible]);
    other["prev_batch"] = json!("t1");
    other["limited"] = json!(true);
    chat.app.sync_rooms(json!({ OTHER: other })).await;
    held.until_arrived().await;

    chat.deliver(after_a_gap(vec![reaction("$reaction", 2)]))
        .await;

    until_row_says(&chat, ROOM, "secret").await;
    held.release();
    until_row_says(&chat, OTHER, "slow").await;
}
