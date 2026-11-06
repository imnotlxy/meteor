//! What someone ignored sent stays stored and stops showing, in every
//! timeline, without asking the server for anything.

use super::{Chat, event, focused_on, must, text, thread_of};
use crate::crypto::test_server::{ALICE, BOB};
use crate::runtime::testing::state_event;
use meteor_net::testing::Route;
use serde_json::{Value, json};

const CAROL: &str = "@carol:localhost";

async fn ignore(chat: &Chat, users: &[&str]) {
    let ignored: serde_json::Map<String, Value> = users
        .iter()
        .map(|user| ((*user).to_owned(), json!({})))
        .collect();
    let list = json!({
        "type": "m.ignored_user_list",
        "content": { "ignored_users": ignored },
    });
    chat.app
        .sync_response(json!({}), json!({ "account_data": { "global": [list] } }))
        .await;
}

fn by(sender: &str, id: &str, body: &str, ts: u64) -> Value {
    event(id, sender, ts, json!({ "msgtype": "m.text", "body": body }))
}

fn reaction(id: &str, sender: &str, target: &str, ts: u64) -> Value {
    let mut reaction = event(
        id,
        sender,
        ts,
        json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": target, "key": "👍" } }),
    );
    reaction["type"] = json!("m.reaction");
    reaction
}

fn in_thread(mut event: Value, root: &str) -> Value {
    event["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": root });
    event
}

#[tokio::test]
async fn ignoring_hides_what_was_shown_and_stopping_brings_it_back_in_place() {
    let chat = Chat::start("ignore-hides", false).await;
    chat.say(vec![
        text("$a", "a", 1),
        by(CAROL, "$b", "b", 2),
        text("$c", "c", 3),
    ])
    .await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["a", "b", "c"]).await;

    ignore(&chat, &[CAROL]).await;
    chat.until_bodies(&target, &["a", "c"]).await;

    ignore(&chat, &[]).await;
    chat.until_bodies(&target, &["a", "b", "c"]).await;
    assert!(chat.requests_with("/messages").is_empty());
    assert!(chat.requests_with("/event/").is_empty());
}

#[tokio::test]
async fn a_timeline_opened_while_ignoring_leaves_them_out() {
    let chat = Chat::start("ignore-open", false).await;
    chat.say(vec![text("$a", "a", 1), by(CAROL, "$b", "b", 2)])
        .await;
    ignore(&chat, &[CAROL]).await;
    chat.all_taken().await;

    let target = chat.open().await;

    chat.until_bodies(&target, &["a"]).await;
}

#[tokio::test]
async fn ignoring_reaches_thread_and_focused_timelines() {
    let chat = Chat::start("ignore-views", false).await;
    let hidden = in_thread(by(CAROL, "$hidden", "hidden", 3), "$root");
    let shown = in_thread(text("$reply", "reply", 2), "$root");
    chat.say(vec![text("$root", "root", 1), shown, hidden])
        .await;
    let thread = thread_of("$root");
    chat.open_target(&thread).await;
    chat.until_bodies(&thread, &["root", "reply", "hidden"])
        .await;
    chat.answer(|line, _| {
        line.contains("/context/").then(|| {
            Route::ok(json!({
                "event": text("$focused", "focused", 100),
                "events_before": [by(CAROL, "$before", "before", 99)],
                "events_after": [],
                "start": "b0",
                "end": "f0",
                "state": [],
            }))
        })
    });
    let focused = focused_on("$focused");
    must(chat.session.timelines.open_focused(&focused).await);
    chat.until_bodies(&focused, &["before", "focused"]).await;

    ignore(&chat, &[CAROL]).await;

    chat.until_bodies(&thread, &["root", "reply"]).await;
    chat.until_bodies(&focused, &["focused"]).await;
}

#[tokio::test]
async fn the_summary_of_a_thread_goes_by_the_replies_that_show() {
    let chat = Chat::start("ignore-summary", false).await;
    let hidden = in_thread(by(CAROL, "$hidden", "hidden", 3), "$root");
    let shown = in_thread(text("$reply", "reply", 2), "$root");
    chat.say(vec![text("$root", "root", 1), shown, hidden])
        .await;
    let target = chat.open().await;
    let summary = |shown: &[Value]| shown[0]["threadSummary"].clone();
    chat.until_shown(&target, |shown| summary(shown)["numReplies"] == 2)
        .await;

    ignore(&chat, &[CAROL]).await;

    chat.until_shown(&target, |shown| {
        let summary = summary(shown);
        summary["numReplies"] == 1 && summary["latestReply"]["eventId"] == "$reply"
    })
    .await;
}

#[tokio::test]
async fn their_reactions_go_and_those_of_others_stay() {
    let chat = Chat::start("ignore-reactions", false).await;
    chat.say(vec![
        text("$a", "a", 1),
        reaction("$bob", BOB, "$a", 2),
        reaction("$carol", CAROL, "$a", 3),
    ])
    .await;
    let target = chat.open().await;
    let senders = |shown: &[Value]| shown[0]["reactions"][0]["senders"].as_array().map(Vec::len);
    chat.until_shown(&target, |shown| senders(shown) == Some(2))
        .await;

    ignore(&chat, &[CAROL]).await;

    chat.until_shown(&target, |shown| senders(shown) == Some(1))
        .await;
}

#[tokio::test]
async fn a_reply_to_them_quotes_nothing() {
    let chat = Chat::start("ignore-quote", false).await;
    let mut reply = text("$reply", "reply", 2);
    reply["content"]["m.relates_to"] = json!({ "m.in_reply_to": { "event_id": "$b" } });
    chat.say(vec![by(CAROL, "$b", "b", 1), reply]).await;
    let target = chat.open().await;
    let quoted = |shown: &[Value]| shown.last().map(|last| last["replyDetails"].clone());
    chat.until_shown(&target, |shown| {
        quoted(shown).is_some_and(|details| details["status"] == "ready")
    })
    .await;

    ignore(&chat, &[CAROL]).await;

    chat.until_shown(&target, |shown| {
        shown.len() == 1 && quoted(shown).is_some_and(|details| details["status"] == "error")
    })
    .await;
    assert!(chat.requests_with("/event/").is_empty());
}

#[tokio::test]
async fn a_pin_of_theirs_goes_without_a_message() {
    let chat = Chat::start("ignore-pin", false).await;
    chat.say(vec![by(CAROL, "$b", "b", 1)]).await;
    chat.deliver(json!({ "required_state": [
        state_event("m.room.pinned_events", "", json!({ "pinned": ["$b"] })),
    ] }))
    .await;
    chat.open().await;
    let pin_body = |heard: &[crate::runtime::testing::Heard]| {
        let mut pins = heard.iter().filter(|heard| heard.name == "pinned_messages");
        pins.next_back()
            .map(|pins| pins.data["messages"][0]["message"]["body"].clone())
    };
    chat.app
        .heard
        .until(|heard| pin_body(heard) == Some(json!("b")))
        .await;

    ignore(&chat, &[CAROL]).await;

    chat.app
        .heard
        .until(|heard| pin_body(heard) == Some(Value::Null))
        .await;
}

#[tokio::test]
async fn ignoring_yourself_hides_nothing() {
    let chat = Chat::start("ignore-self", false).await;
    chat.say(vec![by(ALICE, "$a", "a", 1)]).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["a"]).await;

    ignore(&chat, &[ALICE]).await;
    chat.all_taken().await;

    assert_eq!(chat.bodies(&target), ["a"]);
}
