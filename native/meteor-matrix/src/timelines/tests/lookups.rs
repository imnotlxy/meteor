//! What is asked of the server about single events: quotes, pins, jumps and
//! thread lists.

use super::{Chat, event, focused_on, must, room, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::runtime::testing::{App, state_event};
use meteor_dto::ErrorCode;
use meteor_net::testing::{HeldAnswers, Route};
use ruma::event_id;
use serde_json::{Value, json};
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::sync::mpsc;

fn not_found(errcode: &str) -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": errcode, "error": "no" }),
    )
}

fn reply(id: &str, to: &str, ts: u64) -> Value {
    let mut reply = text(id, "Reply", ts);
    reply["content"]["m.relates_to"] = json!({ "m.in_reply_to": { "event_id": to } });
    reply
}

fn reply_server(line: &str) -> Option<Route> {
    if line.contains("/context/") {
        return Some(Route::ok(json!({
            "event": reply("$reply", "$ancient", 1_000),
            "events_before": [],
            "events_after": [],
            "state": [],
        })));
    }
    if !line.contains("/event/") {
        return None;
    }
    Some(if line.contains("ancient") {
        Route::ok(text("$ancient", "Long ago", 1))
    } else {
        not_found("M_NOT_FOUND")
    })
}

fn details_of(shown: &[Value], event_id: &str) -> Value {
    let message = shown.iter().find(|message| message["eventId"] == event_id);
    message.map_or(Value::Null, |message| message["replyDetails"].clone())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_to_an_ancient_message_quotes_it_without_paging_back() {
    let chat = Chat::start("ancient-reply", false).await;
    chat.deliver(json!({
        "timeline": [reply("$reply", "$ancient", 1_000)],
        "prev_batch": "far-from-the-start",
        "limited": true,
    }))
    .await;
    chat.answer(|line, _| reply_server(line));
    let target = chat.open().await;
    chat.until_shown(&target, |shown| {
        details_of(shown, "$reply")["status"] == "unavailable"
    })
    .await;

    let fetched = chat
        .session
        .timelines
        .fetch_reply_details(&target, event_id!("$reply"))
        .await;

    assert!(matches!(fetched, Ok(true)), "{fetched:?}");
    chat.until_shown(&target, |shown| {
        details_of(shown, "$reply")["status"] == "ready"
    })
    .await;
    let quoted = details_of(&chat.shown(&target), "$reply");
    assert_eq!(quoted["preview"]["eventId"], "$ancient");
    assert_eq!(quoted["preview"]["senderId"], BOB);
    assert_eq!(chat.requests_with("/event/").len(), 1);
    assert!(chat.requests_with("/messages").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_to_a_message_that_cannot_be_fetched_says_so() {
    let chat = Chat::start("orphan-reply", false).await;
    chat.say(vec![reply("$orphan", "$gone", 1_000)]).await;
    chat.answer(|line, _| reply_server(line));
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 1).await;

    let fetched = chat
        .session
        .timelines
        .fetch_reply_details(&target, event_id!("$orphan"))
        .await;

    assert!(fetched.is_ok(), "{fetched:?}");
    chat.until_shown(&target, |shown| {
        details_of(shown, "$orphan")["status"] == "error"
    })
    .await;
    assert_eq!(chat.requests_with("/event/").len(), 1);
    assert!(chat.requests_with("/messages").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_focused_reply_quotes_its_replied_to_message() {
    let chat = Chat::start("focused-reply", false).await;
    chat.answer(|line, _| reply_server(line));
    let target = focused_on("$reply");
    must(chat.session.timelines.open_focused(&target).await);

    let fetched = chat
        .session
        .timelines
        .fetch_reply_details(&target, event_id!("$reply"))
        .await;

    assert!(fetched.is_ok(), "{fetched:?}");
    chat.until_shown(&target, |shown| {
        details_of(shown, "$reply")["preview"]["eventId"] == "$ancient"
    })
    .await;
}

fn pinned(ids: &[&str]) -> Value {
    json!({ "required_state": [state_event("m.room.pinned_events", "", json!({ "pinned": ids }))] })
}

async fn pins_read(chat: &Chat, condition: impl Fn(&Value) -> bool) {
    chat.app
        .heard
        .until(|heard| {
            let mut pins = heard.iter().filter(|heard| heard.name == "pinned_messages");
            pins.next_back().is_some_and(|pins| condition(&pins.data))
        })
        .await;
}

fn pin_ids(pins: &Value) -> Vec<String> {
    let messages = pins["messages"].as_array().cloned().unwrap_or_default();
    messages
        .iter()
        .map(|pin| pin["eventId"].as_str().unwrap_or_default().to_owned())
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pins_keep_their_order_without_duplicates_and_fetch_what_is_missing_once() {
    let chat = Chat::start("pin-order", false).await;
    chat.say(vec![text("$a", "first", 1)]).await;
    chat.deliver(pinned(&["$b", "$a", "$b"])).await;
    chat.answer(|line, _| {
        line.contains("/event/")
            .then(|| Route::ok(text("$b", "second", 2)))
    });

    chat.open().await;

    pins_read(&chat, |pins| {
        pins["isLoading"] == false && pins["messages"][0]["message"]["body"] == "second"
    })
    .await;
    let pins = must(chat.session.timelines.pinned_messages(room()).await);
    let order: Vec<_> = pins
        .messages
        .iter()
        .map(|pin| pin.event_id.as_str())
        .collect();
    assert_eq!(order, ["$b", "$a"]);
    assert!(pins.messages.iter().all(|pin| {
        pin.message
            .as_ref()
            .is_some_and(|message| message.is_pinned)
    }));
    assert_eq!(chat.requests_with("/event/").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn redacted_and_unavailable_pins_come_without_a_message() {
    let chat = Chat::start("pin-gone", false).await;
    let mut redacted = text("$gone", "", 1);
    redacted["content"] = json!({});
    redacted["unsigned"] = json!({
        "redacted_because": {
            "type": "m.room.redaction",
            "sender": BOB,
            "event_id": "$redaction",
            "origin_server_ts": 2,
            "content": {},
        },
    });
    chat.say(vec![redacted]).await;
    chat.deliver(pinned(&["$gone", "$missing"])).await;
    chat.answer(|line, _| line.contains("/event/").then(|| not_found("M_NOT_FOUND")));

    chat.open().await;

    pins_read(&chat, |pins| pins["isLoading"] == false).await;
    let pins = must(chat.session.timelines.pinned_messages(room()).await);
    assert!(pins.messages[0].is_redacted && pins.messages[0].message.is_none());
    assert!(!pins.messages[1].is_redacted && pins.messages[1].message.is_none());
}

/// `$pin` pinned and asked for once, which the server failed.
async fn with_a_pin_failed_for_now(name: &str) -> Chat {
    let chat = Chat::start(name, false).await;
    chat.answer(|line, _| {
        line.contains("/event/").then(|| {
            Route::with_status(
                "400 Bad Request",
                json!({ "errcode": "M_UNKNOWN", "error": "not now" }),
            )
        })
    });
    chat.deliver(pinned(&["$pin"])).await;
    chat.open().await;
    pins_read(&chat, |pins| pins["isLoading"] == false).await;
    assert_eq!(chat.requests_with("/event/").len(), 1);
    chat
}

/// A change to the room whose load of the pins the test can wait for.
async fn pin_one_more(chat: &Chat, pinned_before: &str) {
    chat.say(vec![text("$more", "more", 2)]).await;
    chat.deliver(pinned(&[pinned_before, "$more"])).await;
    pins_read(chat, |pins| {
        pins["messages"][1]["message"]["body"] == "more" && pins["isLoading"] == false
    })
    .await;
}

fn the_pin_is_back(chat: &Chat) {
    chat.answer(|line, _| {
        line.contains("/event/")
            .then(|| Route::ok(text("$pin", "pinned", 1)))
    });
}

async fn until_the_pin_shows(chat: &Chat) {
    pins_read(chat, |pins| {
        pins["messages"][0]["message"]["body"] == "pinned"
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pin_that_failed_for_now_is_not_asked_for_with_every_change_in_the_room() {
    let chat = with_a_pin_failed_for_now("pin-quiet").await;

    pin_one_more(&chat, "$pin").await;

    assert_eq!(chat.requests_with("/event/$pin").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pin_that_failed_for_now_comes_when_the_pins_are_asked_for() {
    let chat = with_a_pin_failed_for_now("pin-asked").await;
    the_pin_is_back(&chat);

    must(chat.session.timelines.pinned_messages(room()).await);

    until_the_pin_shows(&chat).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pin_that_failed_for_now_comes_when_sync_recovers() {
    let chat = with_a_pin_failed_for_now("pin-recovered").await;
    the_pin_is_back(&chat);

    let rejected = Route::with_status(
        "400 Bad Request",
        json!({ "errcode": "M_BAD_JSON", "error": "no" }),
    );
    chat.app.server.state().failures.push(("/sync", rejected));
    let is_failing = |state: &Value| state["state"] == "connecting";
    chat.app.heard.until_sync_state(is_failing).await;
    chat.session.sync.retry_now();

    until_the_pin_shows(&chat).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pin_the_server_says_is_gone_is_not_asked_for_again() {
    let chat = Chat::start("pin-settled", false).await;
    chat.answer(|line, _| line.contains("/event/").then(|| not_found("M_NOT_FOUND")));
    chat.deliver(pinned(&["$pin"])).await;
    chat.open().await;
    pins_read(&chat, |pins| pins["isLoading"] == false).await;

    must(chat.session.timelines.pinned_messages(room()).await);
    pin_one_more(&chat, "$pin").await;

    assert_eq!(chat.requests_with("/event/$pin").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_of_a_pinned_message_shows_in_the_pins() {
    let chat = Chat::start("pin-edit", false).await;
    chat.say(vec![text("$a", "before", 1)]).await;
    chat.deliver(pinned(&["$a"])).await;
    let target = chat.open().await;
    pins_read(&chat, |pins| pin_ids(pins) == ["$a"]).await;

    let mut edit = text("$edit", "* after", 2);
    edit["content"]["m.new_content"] = json!({ "msgtype": "m.text", "body": "after" });
    edit["content"]["m.relates_to"] = json!({ "rel_type": "m.replace", "event_id": "$a" });
    chat.say(vec![edit]).await;

    chat.until_bodies(&target, &["after"]).await;
    pins_read(&chat, |pins| {
        pins["messages"][0]["message"]["body"] == "after"
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pinning_writes_the_list_and_keeps_what_others_pinned() {
    let chat = Chat::start("pin-write", false).await;
    chat.say(vec![text("$a", "a", 1), text("$b", "b", 2)]).await;
    chat.deliver(json!({ "required_state": [
        state_event("m.room.pinned_events", "", json!({ "pinned": ["$a"] })),
        state_event("m.room.power_levels", "", json!({ "users": { ALICE: 100 } })),
    ] }))
    .await;
    chat.answer(|line, _| {
        line.contains("/state/m.room.pinned_events")
            .then(|| Route::ok(json!({ "event_id": "$pins" })))
    });
    let target = chat.open().await;
    chat.settled(&target).await;

    must(chat.session.timelines.pin(room(), event_id!("$b")).await);

    let written = chat.requests_with("/state/m.room.pinned_events");
    assert_eq!(written.len(), 1);
    assert_eq!(written[0].1, json!({ "pinned": ["$a", "$b"] }));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn finds_the_first_event_from_the_given_time_on() {
    let chat = Chat::start("date-found", false).await;
    chat.say(vec![text("$found", "morning", 5_000)]).await;
    chat.answer(|line, _| {
        line.contains("/timestamp_to_event")
            .then(|| Route::ok(json!({ "event_id": "$found", "origin_server_ts": 5_000 })))
    });

    let found = chat.session.timelines.room_event_at(room(), 4_000).await;

    assert_eq!(must(found).as_deref(), Some(event_id!("$found")));
    let lookups = chat.requests_with("/timestamp_to_event");
    assert_eq!(lookups.len(), 1);
    assert!(lookups[0].0.contains("/_matrix/client/v1/rooms/"));
    assert!(lookups[0].0.contains("ts=4000"));
    assert!(lookups[0].0.contains("dir=f"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_in_thread_reply_leads_to_the_next_event_outside_threads() {
    let chat = Chat::start("date-thread", false).await;
    chat.say(vec![text("$root", "a thread", 1_000)]).await;
    chat.answer(|line, _| {
        if line.contains("/timestamp_to_event") {
            return Some(Route::ok(
                json!({ "event_id": "$reply", "origin_server_ts": 5_000 }),
            ));
        }
        line.contains("/context/").then(|| {
            let mut reply = text("$reply", "in a thread", 5_000);
            reply["content"]["m.relates_to"] =
                json!({ "rel_type": "m.thread", "event_id": "$root" });
            Route::ok(json!({
                "event": reply,
                "events_before": [],
                "events_after": [text("$next", "back in the room", 6_000)],
                "state": [],
            }))
        })
    });

    let found = chat.session.timelines.room_event_at(room(), 4_000).await;

    assert_eq!(must(found).as_deref(), Some(event_id!("$next")));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_with_nothing_since_then_has_no_event() {
    let chat = Chat::start("date-none", false).await;
    chat.answer(|line, _| {
        line.contains("/timestamp_to_event")
            .then(|| not_found("M_NOT_FOUND"))
    });

    let found = chat.session.timelines.room_event_at(room(), 4_000).await;

    assert_eq!(must(found), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_without_the_endpoint_is_unsupported_without_asking_it() {
    let app = App::start("date-old").await;
    app.server.state().rooms_api = Some(Box::new(|line, _| {
        line.contains("/versions").then(|| {
            Route::ok(json!({
                "versions": ["v1.5"],
                "unstable_features": { "org.matrix.simplified_msc3575": true },
            }))
        })
    }));
    let chat = Chat::on(app, false).await;

    let found = chat.session.timelines.room_event_at(room(), 4_000).await;

    assert_eq!(
        found.err().map(|error| error.code),
        Some(ErrorCode::Unsupported)
    );
    assert!(chat.requests_with("timestamp_to_event").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unrecognized_endpoint_is_unsupported() {
    let chat = Chat::start("date-unknown", false).await;
    chat.answer(|line, _| {
        line.contains("/timestamp_to_event")
            .then(|| not_found("M_UNRECOGNIZED"))
    });

    let found = chat.session.timelines.room_event_at(room(), 4_000).await;

    assert_eq!(
        found.err().map(|error| error.code),
        Some(ErrorCode::Unsupported)
    );
}

fn thread_page() -> Value {
    let mut root = text("$root", "Root", 1);
    root["unsigned"] = json!({
        "m.relations": {
            "m.thread": {
                "latest_event": thread_reply("$reply", "Reply", 2),
                "count": 1,
                "current_user_participated": true,
            },
        },
    });
    json!({ "chunk": [root] })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn loading_more_during_a_reload_answers_with_the_reloaded_list() {
    let chat = Chat::start("thread-list", false).await;
    let pages = Arc::new(AtomicUsize::new(0));
    let served = pages.clone();
    chat.answer(move |line, _| {
        line.contains("/threads").then(|| {
            let mut route = Route::ok(thread_page());
            if served.fetch_add(1, Ordering::SeqCst) == 0 {
                route.delay = Duration::from_millis(200);
            }
            route
        })
    });
    let timelines = chat.session.timelines.clone();
    let first = tokio::spawn(async move { timelines.room_threads(room(), false).await });
    chat.app
        .heard
        .until(|_| pages.load(Ordering::SeqCst) == 1)
        .await;

    let second = chat.session.timelines.room_threads(room(), true).await;
    let first = must(first.await);

    assert_eq!(must(second).threads.len(), 1);
    assert_eq!(must(first).threads.len(), 1);
}

fn thread_reply(id: &str, body: &str, ts: u64) -> Value {
    let mut reply = text(id, body, ts);
    reply["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": "$root" });
    reply
}

/// A root whose summary has a count and only the content of its latest reply.
fn thread_without_latest_id(root: &str, count: u32) -> Value {
    let mut root = text(root, "Root", 1);
    root["unsigned"] = json!({
        "m.relations": {
            "m.thread": {
                "latest_event": { "content": { "msgtype": "m.text", "body": "?" } },
                "count": count,
                "current_user_participated": false,
            },
        },
    });
    root
}

fn relations_page(events: Vec<Value>) -> Route {
    Route::ok(json!({ "chunk": events }))
}

fn listed(page: &meteor_dto::RoomThreadsPageData, index: usize) -> Value {
    must(serde_json::to_value(&page.threads[index]))
}

/// `$root` listed with `$reply` as its only reply, and a second page to load.
async fn with_a_listed_thread(name: &str) -> Chat {
    let chat = Chat::start(name, false).await;
    chat.answer(|line, _| {
        if !line.contains("/threads") {
            return None;
        }
        let mut page = thread_page();
        if line.contains("from=") {
            return Some(Route::ok(json!({ "chunk": [] })));
        }
        page["next_batch"] = json!("more");
        Some(Route::ok(page))
    });
    let page = must(chat.session.timelines.room_threads(room(), false).await);
    assert_eq!(listed(&page, 0)["numReplies"], 1);
    chat
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_after_the_first_page_counts_in_the_next() {
    let chat = with_a_listed_thread("thread-newer").await;

    chat.say(vec![thread_reply("$new", "New", 3)]).await;
    chat.all_taken().await;

    let page = must(chat.session.timelines.room_threads(room(), true).await);
    let thread = listed(&page, 0);
    assert_eq!(thread["numReplies"], 2, "{thread}");
    assert_eq!(thread["latestReply"]["eventId"], "$new", "{thread}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_reply_stored_later_does_not_count_again() {
    let chat = with_a_listed_thread("thread-older").await;

    chat.say(vec![thread_reply("$older", "Older", 2)]).await;
    chat.all_taken().await;

    let page = must(chat.session.timelines.room_threads(room(), true).await);
    let thread = listed(&page, 0);
    assert_eq!(thread["numReplies"], 1, "{thread}");
    assert_eq!(thread["latestReply"]["eventId"], "$reply", "{thread}");
}

fn redaction_of(target: &str, ts: u64) -> Value {
    let mut redaction = event("$redaction", BOB, ts, json!({ "redacts": target }));
    redaction["type"] = json!("m.room.redaction");
    redaction["redacts"] = json!(target);
    redaction
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_reply_comes_off_the_count() {
    let chat = with_a_listed_thread("thread-redacted").await;
    chat.say(vec![thread_reply("$new", "New", 3)]).await;
    chat.say(vec![redaction_of("$reply", 4)]).await;
    chat.all_taken().await;

    let page = must(chat.session.timelines.room_threads(room(), true).await);

    let thread = listed(&page, 0);
    assert_eq!(thread["numReplies"], 1, "{thread}");
    assert_eq!(thread["latestReply"]["eventId"], "$new", "{thread}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_redacted_before_the_count_does_not_come_off_it() {
    let chat = Chat::start("thread-redacted-before", false).await;
    chat.say(vec![thread_reply("$old", "Old", 1)]).await;
    chat.say(vec![redaction_of("$old", 1)]).await;
    chat.all_taken().await;
    chat.answer(|line, _| line.contains("/threads").then(|| Route::ok(thread_page())));

    let page = must(chat.session.timelines.room_threads(room(), false).await);

    assert_eq!(listed(&page, 0)["numReplies"], 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_latest_reply_is_asked_for_again_once() {
    let chat = Chat::start("thread-latest-gone", false).await;
    chat.answer(|line, _| {
        if line.contains("/event/") {
            return Some(Route::ok(root_counting(
                1,
                thread_reply("$before", "Before", 1),
            )));
        }
        line.contains("/threads").then(|| {
            let mut page = thread_page();
            page["chunk"][0]["unsigned"]["m.relations"]["m.thread"]["count"] = json!(2);
            page["next_batch"] = json!("more");
            Route::ok(if line.contains("from=") {
                json!({ "chunk": [] })
            } else {
                page
            })
        })
    });
    must(chat.session.timelines.room_threads(room(), false).await);
    chat.say(vec![redaction_of("$reply", 4)]).await;
    chat.all_taken().await;

    let page = must(chat.session.timelines.room_threads(room(), true).await);

    let thread = listed(&page, 0);
    assert_eq!(thread["numReplies"], 1, "{thread}");
    assert_eq!(thread["latestReply"]["eventId"], "$before", "{thread}");
    must(chat.session.timelines.room_threads(room(), true).await);
    assert_eq!(chat.requests_with("/event/").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn latest_replies_are_filled_at_once_and_only_once() {
    let chat = Chat::start("thread-fill", false).await;
    let held = HeldAnswers::default();
    let holding = held.clone();
    let (asking, mut asked) = mpsc::unbounded_channel();
    chat.answer(move |line, _| {
        if line.contains("/threads") {
            let roots = [
                thread_without_latest_id("$one", 1),
                thread_without_latest_id("$two", 1),
            ];
            let mut page = json!({ "chunk": roots });
            if line.contains("from=") {
                page = json!({ "chunk": [] });
            } else {
                page["next_batch"] = json!("more");
            }
            return Some(Route::ok(page));
        }
        line.contains("/relations/").then(|| {
            let _ = asking.send(());
            let root = if line.contains("/$one/") || line.contains("%24one") {
                "$one"
            } else {
                "$two"
            };
            let mut reply = text(&format!("{root}-reply"), "Reply", 5);
            reply["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": root });
            relations_page(vec![reply]).held_by(&holding)
        })
    });
    let timelines = chat.session.timelines.clone();
    let first = tokio::spawn(async move { timelines.room_threads(room(), false).await });

    must(asked.recv().await.ok_or("nothing was asked"));
    must(asked.recv().await.ok_or("only one was asked"));
    held.release();
    let page = must(must(first.await));
    assert_eq!(listed(&page, 0)["latestReply"]["preview"]["body"], "Reply");
    assert_eq!(listed(&page, 1)["latestReply"]["preview"]["body"], "Reply");

    let page = must(chat.session.timelines.room_threads(room(), true).await);

    assert_eq!(listed(&page, 1)["latestReply"]["preview"]["body"], "Reply");
    assert_eq!(chat.requests_with("/relations/").len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_second_reader_joins_the_fill_on_its_way() {
    let chat = Chat::start("thread-fill-joined", false).await;
    let held = HeldAnswers::default();
    let holding = held.clone();
    let (asking, mut asked) = mpsc::unbounded_channel();
    chat.answer(move |line, _| {
        if line.contains("/threads") {
            let page = if line.contains("from=") {
                json!({ "chunk": [] })
            } else {
                json!({ "chunk": [thread_without_latest_id("$root", 1)], "next_batch": "more" })
            };
            return Some(Route::ok(page));
        }
        line.contains("/relations/").then(|| {
            let _ = asking.send(());
            relations_page(vec![thread_reply("$reply", "Reply", 5)]).held_by(&holding)
        })
    });
    let reading = |load_more| {
        let timelines = chat.session.timelines.clone();
        tokio::spawn(async move { timelines.room_threads(room(), load_more).await })
    };
    let first = reading(false);
    must(asked.recv().await.ok_or("nothing was asked"));

    let second = reading(true);
    let joined = async {
        while chat.session.timelines.thread_fill_readers(room()).await < 2 {
            tokio::task::yield_now().await;
        }
    };
    tokio::select! {
        () = joined => {}
        _ = asked.recv() => panic!("the second reader asked by itself"),
    }
    held.release();

    assert_eq!(
        listed(&must(must(first.await)), 0)["latestReply"]["preview"]["body"],
        "Reply"
    );
    assert_eq!(
        listed(&must(must(second.await)), 0)["latestReply"]["preview"]["body"],
        "Reply"
    );
    assert_eq!(chat.requests_with("/relations/").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_fill_that_failed_gets_its_next_chance() {
    let chat = Chat::start("thread-fill-failed", false).await;
    let replies = Arc::new(AtomicUsize::new(0));
    let served = replies.clone();
    chat.answer(move |line, _| {
        if line.contains("/threads") {
            let page = if line.contains("from=") {
                json!({ "chunk": [] })
            } else {
                json!({ "chunk": [thread_without_latest_id("$root", 1)], "next_batch": "more" })
            };
            return Some(Route::ok(page));
        }
        line.contains("/relations/").then(|| {
            if served.fetch_add(1, Ordering::SeqCst) == 0 {
                return not_found("M_UNKNOWN");
            }
            relations_page(vec![thread_reply("$reply", "Reply", 5)])
        })
    });

    let page = must(chat.session.timelines.room_threads(room(), false).await);
    assert_eq!(listed(&page, 0)["latestReply"], Value::Null);

    let page = must(chat.session.timelines.room_threads(room(), true).await);
    assert_eq!(listed(&page, 0)["latestReply"]["preview"]["body"], "Reply");
}

/// The server's list as of before `$c`, whose `/relations` already has it.
fn listing_past_the_page(chat: &Chat) {
    chat.answer(|line, _| {
        if line.contains("/threads") {
            let page = if line.contains("from=") {
                json!({ "chunk": [] })
            } else {
                json!({ "chunk": [thread_without_latest_id("$root", 2)], "next_batch": "more" })
            };
            return Some(Route::ok(page));
        }
        line.contains("/relations/").then(|| {
            relations_page(vec![
                thread_reply("$c", "C", 4),
                thread_reply("$b", "B", 3),
                thread_reply("$a", "A", 2),
            ])
        })
    });
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_after_the_threads_page_counts_once() {
    let chat = Chat::start("thread-list-race", false).await;
    listing_past_the_page(&chat);

    let page = must(chat.session.timelines.room_threads(room(), false).await);
    let thread = listed(&page, 0);
    assert_eq!(thread["numReplies"], 3, "{thread}");
    assert_eq!(thread["latestReply"]["eventId"], "$c", "{thread}");

    chat.say(vec![thread_reply("$c", "C", 4), thread_reply("$d", "D", 5)])
        .await;
    chat.all_taken().await;

    let page = must(chat.session.timelines.room_threads(room(), true).await);
    let thread = listed(&page, 0);
    assert_eq!(thread["numReplies"], 4, "{thread}");
    assert_eq!(chat.requests_with("/relations/").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_fill_outliving_a_reload_leaves_the_new_list_alone() {
    let chat = Chat::start("thread-fill-reloaded", false).await;
    let held = HeldAnswers::default();
    let holding = held.clone();
    let loads = AtomicUsize::new(0);
    chat.answer(move |line, _| {
        if line.contains("/threads") {
            if line.contains("from=") {
                return Some(Route::ok(json!({ "chunk": [] })));
            }
            let mut page = thread_page();
            page["next_batch"] = json!("more");
            page["chunk"][0]["unsigned"]["m.relations"]["m.thread"]["count"] = json!(5);
            if loads.fetch_add(1, Ordering::SeqCst) == 0 {
                page["chunk"] = json!([thread_without_latest_id("$root", 2)]);
            }
            return Some(Route::ok(page));
        }
        line.contains("/relations/").then(|| {
            relations_page(vec![thread_reply("$b", "B", 1), thread_reply("$a", "A", 1)])
                .held_by(&holding)
        })
    });
    let timelines = chat.session.timelines.clone();
    let before_reload = tokio::spawn(async move { timelines.room_threads(room(), false).await });
    held.until_arrived().await;

    let page = must(chat.session.timelines.room_threads(room(), false).await);
    assert_eq!(listed(&page, 0)["numReplies"], 5);
    held.release();
    must(must(before_reload.await));

    let page = must(chat.session.timelines.room_threads(room(), true).await);
    assert_eq!(listed(&page, 0)["numReplies"], 5);
    assert_eq!(listed(&page, 0)["latestReply"]["eventId"], "$reply");
}

/// `$root` with `count` replies, `latest` the newest, as servers bundle it
/// with no word of when they answered.
fn root_counting(count: u32, latest: Value) -> Value {
    let mut root = text("$root", "Root", 1);
    root["unsigned"] = json!({
        "m.relations": {
            "m.thread": {
                "latest_event": latest,
                "count": count,
                "current_user_participated": false,
            },
        },
    });
    root
}

/// A first page of `/threads` with `$root` alone, as [`root_counting`].
fn threads_page(count: u32, latest: Value) -> Value {
    json!({ "chunk": [root_counting(count, latest)], "next_batch": "more" })
}

fn redaction_at(target: &str, ts: u64) -> Value {
    let mut redaction = redaction_of(target, ts);
    redaction["event_id"] = json!(format!("$redaction-{target}-{ts}"));
    redaction
}

fn second_page_empty(line: &str) -> Option<Route> {
    (line.contains("/threads") && line.contains("from=")).then(|| Route::ok(json!({ "chunk": [] })))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_that_comes_with_a_fill_counts_in_the_same_answer() {
    let chat = Chat::start("thread-fill-new-reply", false).await;
    chat.say(vec![thread_reply("$a", "A", 2), thread_reply("$b", "B", 3)])
        .await;
    chat.answer(|line, _| {
        if let Some(route) = second_page_empty(line) {
            return Some(route);
        }
        if line.contains("/threads") {
            let unnamed = json!({
                "origin_server_ts": 3,
                "content": { "msgtype": "m.text", "body": "B" },
            });
            return Some(Route::ok(threads_page(2, unnamed)));
        }
        line.contains("/relations/")
            .then(|| relations_page(vec![thread_reply("$d", "D", 6)]))
    });

    let page = must(chat.session.timelines.room_threads(room(), false).await);

    let thread = listed(&page, 0);
    assert_eq!(thread["latestReply"]["eventId"], "$d", "{thread}");
    assert_eq!(thread["numReplies"], 3, "{thread}");
    chat.say(vec![thread_reply("$d", "D", 6)]).await;
    chat.all_taken().await;
    let page = must(chat.session.timelines.room_threads(room(), true).await);
    assert_eq!(listed(&page, 0)["numReplies"], 3);
}

/// Answers `/threads` and `/event` of `$root` with as many replies as
/// `count` holds when they are asked, `$c` the newest, holding back the
/// first page of `/threads` with `held`.
fn counting_from(chat: &Chat, count: &Arc<AtomicUsize>, held: &HeldAnswers) {
    let (count, held) = (count.clone(), held.clone());
    chat.answer(move |line, _| {
        if let Some(route) = second_page_empty(line) {
            return Some(route);
        }
        let now = count.load(Ordering::SeqCst) as u32;
        let latest = thread_reply("$c", "C", 4);
        if line.contains("/event/") {
            return Some(Route::ok(root_counting(now, latest)));
        }
        line.contains("/threads")
            .then(|| Route::ok(threads_page(now, latest)).held_by(&held))
    });
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_a_threads_page_may_not_have_seen_is_asked_about() {
    let chat = Chat::start("thread-page-redactions", false).await;
    let (count, held) = (Arc::new(AtomicUsize::new(2)), HeldAnswers::default());
    counting_from(&chat, &count, &held);
    chat.say(vec![
        thread_reply("$a", "A", 2),
        thread_reply("$b", "B", 3),
        thread_reply("$c", "C", 4),
    ])
    .await;
    let timelines = chat.session.timelines.clone();
    let loading = tokio::spawn(async move { timelines.room_threads(room(), false).await });
    held.until_arrived().await;
    chat.say(vec![redaction_at("$b", 15)]).await;
    chat.all_taken().await;
    held.release();
    let page = must(must(loading.await));
    assert_eq!(listed(&page, 0)["numReplies"], 2);
    assert_eq!(chat.requests_with("/event/").len(), 1);

    count.store(1, Ordering::SeqCst);
    chat.say(vec![redaction_at("$a", 1)]).await;
    chat.all_taken().await;

    let page = must(chat.session.timelines.room_threads(room(), true).await);
    assert_eq!(listed(&page, 0)["numReplies"], 1);
    chat.say(vec![redaction_at("$a", 1), redaction_at("$b", 15)])
        .await;
    chat.all_taken().await;
    let page = must(chat.session.timelines.room_threads(room(), false).await);
    assert_eq!(listed(&page, 0)["numReplies"], 1);
    must(chat.session.timelines.room_threads(room(), true).await);
    assert_eq!(chat.requests_with("/event/").len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_listed_thread_named_by_its_latest_reply_alone_takes_in_later_replies() {
    let chat = Chat::start("thread-latest-id-only", false).await;
    chat.say(vec![thread_reply("$a", "A", 2), thread_reply("$b", "B", 3)])
        .await;
    chat.answer(|line, _| {
        if let Some(route) = second_page_empty(line) {
            return Some(route);
        }
        if line.contains("/threads") {
            let named =
                json!({ "event_id": "$b", "content": { "msgtype": "m.text", "body": "B" } });
            return Some(Route::ok(threads_page(2, named)));
        }
        line.contains("/relations/")
            .then(|| relations_page(vec![thread_reply("$b", "B", 3), thread_reply("$a", "A", 2)]))
    });
    must(chat.session.timelines.room_threads(room(), false).await);

    chat.say(vec![thread_reply("$c", "C", 4)]).await;
    chat.all_taken().await;

    let page = must(chat.session.timelines.room_threads(room(), true).await);
    let thread = listed(&page, 0);
    assert_eq!(thread["numReplies"], 3, "{thread}");
    assert_eq!(thread["latestReply"]["eventId"], "$c", "{thread}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thread_summary_shows_its_latest_reply_and_count() {
    let chat = Chat::start("thread-summary", false).await;
    chat.answer(|line, _| line.contains("/threads").then(|| Route::ok(thread_page())));

    let page = must(chat.session.timelines.room_threads(room(), false).await);

    assert!(page.end_reached);
    let encoded = must(serde_json::to_value(&page.threads[0]));
    assert_eq!(encoded["numReplies"], 1, "{encoded}");
    assert_eq!(encoded["latestReply"]["eventId"], "$reply", "{encoded}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_count_no_timeline_shows_is_not_asked_about_for_timelines() {
    let chat = Chat::start("thread-list-only", false).await;
    chat.say(vec![text("$other", "Other", 5)]).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["Other"]).await;
    chat.answer(|line, _| line.contains("/threads").then(|| Route::ok(thread_page())));
    must(chat.session.timelines.room_threads(room(), false).await);

    chat.say(vec![redaction_of("$reply", 4)]).await;
    chat.settled(&target).await;

    assert!(chat.session.timelines.bounds_sent(room()).is_empty());
}
