//! Which timelines of a room are open, and what happens to them.

use super::{Chat, ROOM, event, focused_on, must, room, text, thread_of};
use crate::crypto::test_server::ALICE;
use crate::timelines::room::RoomChange;
use crate::timelines::{Commit, Retention, RoomCommit, TimelineTarget};
use meteor_dto::ErrorCode;
use meteor_net::testing::{HeldAnswers, Route};
use ruma::{OwnedEventId, OwnedRoomId, RoomId};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::sync::mpsc;

fn message_ids(chat: &Chat, target: &TimelineTarget) -> HashMap<String, String> {
    chat.shown(target)
        .iter()
        .map(|message| {
            (
                message["eventId"].as_str().unwrap_or_default().to_owned(),
                message["id"].as_str().unwrap_or_default().to_owned(),
            )
        })
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_open_timeline_follows_the_setting_and_keeps_its_message_ids() {
    let chat = Chat::start("refilter", false).await;
    let weather = event(
        "$weather",
        ALICE,
        2,
        json!({ "msgtype": "org.example.weather", "body": "Sunny" }),
    );
    chat.say(vec![
        text("$before", "Before", 1),
        weather,
        text("$after", "After", 3),
    ])
    .await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["Before", "Sunny", "After"])
        .await;
    let shown = message_ids(&chat, &target);

    chat.app.manager.settings().set_hide_unknown_events(true);
    chat.until_bodies(&target, &["Before", "After"]).await;
    let hidden = message_ids(&chat, &target);
    chat.app.manager.settings().set_hide_unknown_events(false);
    chat.until_bodies(&target, &["Before", "Sunny", "After"])
        .await;
    let shown_again = message_ids(&chat, &target);

    // Dart keeps the layout and scroll position of the messages it already
    // shows only if they keep their ids.
    assert_eq!(shown["$before"], hidden["$before"]);
    assert_eq!(shown["$after"], hidden["$after"]);
    assert_eq!(shown["$after"], shown_again["$after"]);
}

fn context(event: Value) -> Route {
    Route::ok(json!({
        "event": event,
        "events_before": [],
        "events_after": [],
        "start": "b0",
        "end": "f0",
        "state": [],
    }))
}

async fn must_arrive(asked: &mut mpsc::UnboundedReceiver<()>) {
    assert!(asked.recv().await.is_some(), "the server is gone");
}

fn in_thread(mut event: Value, root: &str) -> Value {
    event["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": root });
    event
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_concurrent_forwards_pagination_loads_the_next_page() {
    let chat = Chat::start("forwards", false).await;
    let (asking, mut asked) = mpsc::unbounded_channel();
    chat.answer(move |line, _| {
        if line.contains("/context/") {
            return Some(context(text("$focused", "Focused", 100)));
        }
        if !line.contains("/messages") || !line.contains("dir=f") {
            return None;
        }
        if line.contains("from=f0") {
            let _ = asking.send(());
            let mut route = Route::ok(json!({
                "chunk": [text("$after", "After", 101)],
                "start": "f0",
                "end": "f1",
            }));
            route.delay = Duration::from_millis(100);
            return Some(route);
        }
        Some(Route::ok(json!({ "chunk": [], "start": "f1" })))
    });
    let target = focused_on("$focused");
    must(chat.session.timelines.open_focused(&target).await);

    let (timelines, paged) = (chat.session.timelines.clone(), target.clone());
    let first = tokio::spawn(async move { timelines.load_next(&paged, 20).await });
    must_arrive(&mut asked).await;
    let second = chat.session.timelines.load_next(&target, 20).await;

    assert!(matches!(must(first.await), Ok(false)));
    assert!(matches!(second, Ok(true)), "{second:?}");
    chat.until_bodies(&target, &["Focused", "After"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn closing_a_focused_timeline_ends_its_forwards_paginations() {
    let chat = Chat::start("closing-paging", false).await;
    let (asking, mut asked) = mpsc::unbounded_channel();
    chat.answer(move |line, _| {
        if line.contains("/context/") {
            return Some(context(text("$focused", "Focused", 100)));
        }
        (line.contains("/messages") && line.contains("dir=f")).then(|| {
            let _ = asking.send(());
            let mut route = Route::ok(json!({ "chunk": [], "start": "f0" }));
            // Longer than a test may run: only closing ends the wait.
            route.delay = Duration::from_secs(60);
            route
        })
    });
    let target = focused_on("$focused");
    must(chat.session.timelines.open_focused(&target).await);
    let page = |target: TimelineTarget| {
        let timelines = chat.session.timelines.clone();
        tokio::spawn(async move { timelines.load_next(&target, 20).await })
    };
    let in_flight = page(target.clone());
    must_arrive(&mut asked).await;
    let queued = page(target.clone());
    tokio::task::yield_now().await;

    chat.session.timelines.close(&target).await;

    let code = |paged: Result<bool, crate::error::OpError>| paged.err().map(|error| error.code);
    assert_eq!(code(must(in_flight.await)), Some(ErrorCode::NotFound));
    assert_eq!(code(must(queued.await)), Some(ErrorCode::NotFound));
    assert!(chat.account.timelines().current(&target.key()).is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_concurrent_load_of_the_past_waits_for_the_one_in_flight() {
    let chat = Chat::start("back-waits", false).await;
    chat.deliver(json!({
        "timeline": [text("$c", "c", 3)],
        "prev_batch": "t1",
        "limited": true,
    }))
    .await;
    let (asking, mut asked) = mpsc::unbounded_channel();
    chat.answer(move |line, _| {
        line.contains("from=t1").then(|| {
            let _ = asking.send(());
            let mut route = Route::ok(json!({
                "chunk": [text("$b", "b", 2)],
                "start": "t1",
            }));
            route.delay = Duration::from_millis(100);
            route
        })
    });
    let target = chat.open().await;
    chat.until_bodies(&target, &["c"]).await;

    let (timelines, paged) = (chat.session.timelines.clone(), target.clone());
    let first = tokio::spawn(async move { timelines.load_previous(&paged, 20).await });
    must_arrive(&mut asked).await;
    let second = chat.session.timelines.load_previous(&target, 20).await;

    assert!(must(first.await).is_ok());
    assert!(second.is_ok(), "{second:?}");
    assert_eq!(chat.requests_with("from=t1").len(), 1);
    assert_eq!(chat.bodies(&target), ["b", "c"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn focusing_a_reply_of_a_thread_opens_the_thread_around_it() {
    let chat = Chat::start("focus-thread", false).await;
    chat.answer(|line, _| {
        line.contains("/context/")
            .then(|| context(in_thread(text("$reply", "Reply", 2), "$root")))
    });
    let target = focused_on("$reply");

    let opening = must(chat.session.timelines.open_focused(&target).await);

    assert_eq!(
        opening.thread_root.as_deref().map(|root| root.as_str()),
        Some("$root")
    );
    let thread = must(TimelineTarget::parse(ROOM, Some("$root"), Some("$reply")));
    assert_eq!(chat.bodies(&thread), ["Reply"]);
    assert!(chat.account.timelines().current(&target.key()).is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_focused_thread_timeline_stays_on_the_thread() {
    let chat = Chat::start("focus-in-thread", false).await;
    chat.answer(|line, _| {
        line.contains("/context/").then(|| {
            Route::ok(json!({
                "event": in_thread(text("$reply", "Reply", 2), "$root"),
                "events_before": [text("$other", "Other", 1)],
                "events_after": [],
                "start": "b0",
                "end": "f0",
                "state": [],
            }))
        })
    });
    let target = must(TimelineTarget::parse(ROOM, Some("$root"), Some("$reply")));

    must(chat.session.timelines.open_focused(&target).await);

    assert_eq!(chat.bodies(&target), ["Reply"]);
}

/// Commands run on a thread of the default size, whose stack is all that the
/// deepest of them gets, and debug builds take the most of it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn opening_a_focused_timeline_fits_the_stack_of_the_hub_thread() {
    const DEFAULT_THREAD_STACK: usize = 2 << 20;
    let chat = Chat::start("focus-stack", false).await;
    chat.answer(|line, _| {
        line.contains("/context/").then(|| {
            Route::ok(json!({
                "event": text("$focused", "Focused", 2),
                "events_before": [text("$other", "Other", 1)],
                "events_after": [],
                "start": "b0",
                "end": "f0",
                "state": [],
            }))
        })
    });
    let target = must(TimelineTarget::parse(ROOM, None, Some("$focused")));
    let timelines = chat.session.timelines.clone();
    let opening = target.clone();

    let opened = tokio::task::spawn_blocking(move || {
        let on_the_hub_thread = std::thread::Builder::new()
            .stack_size(DEFAULT_THREAD_STACK)
            .spawn(move || {
                let hub = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build();
                must(hub).block_on(timelines.open_focused(&opening))
            });
        must(on_the_hub_thread).join()
    })
    .await;

    assert!(matches!(opened, Ok(Ok(Ok(_)))));
    assert_eq!(chat.bodies(&target), ["Other", "Focused"]);
}

/// How a server repeats an event it has redacted, with no redaction event
/// for the client to go by.
fn redacted_copy(mut event: Value) -> Value {
    event["content"] = json!({});
    event["unsigned"] = json!({
        "redacted_because": {
            "type": "m.room.redaction",
            "sender": ALICE,
            "event_id": "$redaction",
            "origin_server_ts": 900,
            "content": {},
        },
    });
    event
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_copy_reaches_a_focused_timeline_with_no_live_one_open() {
    let chat = Chat::start("copy-focused", false).await;
    let focused = text("$focused", "Focused", 100);
    let answered = focused.clone();
    chat.answer(move |line, _| {
        line.contains("/context/")
            .then(|| context(answered.clone()))
    });
    let target = focused_on("$focused");
    must(chat.session.timelines.open_focused(&target).await);
    assert_eq!(chat.bodies(&target), ["Focused"]);

    chat.say(vec![redacted_copy(focused)]).await;

    chat.until_shown(&target, |shown| {
        shown[0]["content"]["redaction"].is_object()
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_copy_reaches_a_thread_timeline_with_no_live_one_open() {
    let chat = Chat::start("copy-thread", false).await;
    let reply = in_thread(text("$reply", "Reply", 2), "$root");
    chat.say(vec![text("$root", "Root", 1), reply.clone()])
        .await;
    let thread = thread_of("$root");
    chat.open_target(&thread).await;
    chat.until_bodies(&thread, &["Root", "Reply"]).await;

    chat.say(vec![redacted_copy(reply)]).await;

    chat.until_shown(&thread, |shown| {
        shown.len() == 2 && shown[1]["content"]["redaction"].is_object()
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_copy_fetched_by_id_reaches_the_timeline_showing_the_event() {
    let chat = Chat::start("copy-fetched", false).await;
    let reply = in_thread(text("$reply", "Reply", 2), "$root");
    chat.say(vec![text("$root", "Root", 1), reply.clone()])
        .await;
    let thread = thread_of("$root");
    chat.open_target(&thread).await;
    chat.until_bodies(&thread, &["Root", "Reply"]).await;
    let copy = redacted_copy(reply);
    chat.answer(move |line, _| line.contains("/event/").then(|| Route::ok(copy.clone())));

    let reply_id = must(ruma::OwnedEventId::try_from("$reply"));
    must(chat.session.timelines.fetch_event(room(), &reply_id).await);

    chat.until_shown(&thread, |shown| {
        shown.len() == 2 && shown[1]["content"]["redaction"].is_object()
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_copy_in_a_page_of_history_reaches_what_is_shown_after_the_gap() {
    let chat = Chat::start("copy-gap", false).await;
    let newest = text("$e", "e", 5);
    chat.deliver(json!({ "timeline": [newest.clone()], "prev_batch": "t1", "limited": true }))
        .await;
    let copy = redacted_copy(newest);
    chat.answer(move |line, _| {
        (line.contains("/messages") && line.contains("from=t1")).then(|| {
            let page = [copy.clone(), text("$d", "d", 4)];
            Route::ok(json!({ "chunk": page, "start": "t1" }))
        })
    });
    let live = chat.open().await;
    chat.until_bodies(&live, &["e"]).await;

    must(chat.session.timelines.load_previous(&live, 20).await);

    chat.until_shown(&live, |shown| {
        shown
            .last()
            .is_some_and(|last| last["content"]["redaction"].is_object())
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn closing_removes_a_timeline_and_its_snapshot() {
    let chat = Chat::start("closing", false).await;
    chat.say(vec![text("$root", "Root", 1)]).await;
    let thread = thread_of("$root");
    chat.open_target(&thread).await;
    chat.until_bodies(&thread, &["Root"]).await;

    chat.session.timelines.close(&thread).await;

    assert!(chat.account.timelines().current(&thread.key()).is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_finishing_after_its_timeline_closed_does_not_reopen_it() {
    let chat = Chat::start("late-page", false).await;
    chat.deliver(json!({
        "timeline": [text("$c", "c", 3)],
        "prev_batch": "t1",
        "limited": true,
    }))
    .await;
    let (asking, mut asked) = mpsc::unbounded_channel();
    chat.answer(move |line, _| {
        line.contains("from=t1").then(|| {
            let _ = asking.send(());
            let mut route = Route::ok(json!({ "chunk": [text("$b", "b", 2)], "start": "t1" }));
            route.delay = Duration::from_secs(60);
            route
        })
    });
    let root = thread_of("$c");
    chat.open_target(&root).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["c"]).await;
    let (timelines, paged) = (chat.session.timelines.clone(), target.clone());
    let in_flight = tokio::spawn(async move { timelines.load_previous(&paged, 20).await });
    must_arrive(&mut asked).await;

    chat.session.timelines.drop_view(&target);

    assert!(must(in_flight.await).is_err());
    assert!(chat.account.timelines().current(&target.key()).is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_leave_command_takes_down_the_rooms_timelines() {
    let chat = Chat::start("timeline-leave-command", false).await;
    chat.say(vec![text("$a", "a", 1)]).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["a"]).await;
    chat.answer(|line, _| line.contains("/leave").then(|| Route::ok(json!({}))));

    must(crate::ops::leave_room(&chat.account, ROOM).await);

    assert!(chat.account.timelines().current(&target.key()).is_none());
    assert!(
        chat.session
            .timelines
            .existing_core(&target.room_id)
            .is_none()
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_room_has_its_identities_followed_while_a_view_shows_it() {
    let chat = Chat::start("identities-shown", true).await;
    let security = chat.session.security.clone();
    let target = chat.open().await;
    assert!(security.follows_identities_of(&target.room_id));

    must(chat.session.timelines.open(&target).await);
    chat.session.timelines.close(&target).await;
    assert!(security.follows_identities_of(&target.room_id));

    chat.session.timelines.close(&target).await;
    assert!(!security.follows_identities_of(&target.room_id));
    assert!(chat.account.timelines().current(&target.key()).is_some());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_in_the_clear_has_no_identities_to_follow() {
    let chat = Chat::start("identities-clear", false).await;
    let target = chat.open().await;
    assert!(!chat.session.security.follows_identities_of(&target.room_id));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thread_alone_does_not_follow_identities() {
    let chat = Chat::start("identities-thread", true).await;
    let thread = thread_of("$root");
    must(chat.session.timelines.open(&thread).await);
    assert!(!chat.session.security.follows_identities_of(&thread.room_id));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_close_that_overtook_its_open_leaves_nothing_followed() {
    let chat = Chat::start("identities-overtaken", true).await;
    let target = TimelineTarget::room(room());
    chat.session.timelines.close(&target).await;
    must(chat.session.timelines.open(&target).await);
    assert!(!chat.session.security.follows_identities_of(&target.room_id));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thread_root_shows_its_summary_in_the_room_and_none_in_the_thread() {
    let chat = Chat::start("thread-summary-view", false).await;
    chat.say(vec![
        text("$root", "root", 1),
        in_thread(text("$reply", "reply", 2), "$root"),
    ])
    .await;
    let target = chat.open().await;
    let thread = thread_of("$root");
    must(chat.session.timelines.open(&thread).await);
    chat.until_shown(&target, |shown| {
        shown[0]["threadSummary"]["numReplies"] == 1
    })
    .await;
    chat.until_bodies(&thread, &["root", "reply"]).await;

    let shown = chat.shown(&thread);
    assert!(shown[0]["threadSummary"].is_null(), "{shown:?}");
}

/// A root whose summary gives only the content of its latest reply.
fn root_counting(count: u32) -> Value {
    let mut root = text("$root", "root", 1);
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

fn summary_says(shown: &[Value], replies: u32) -> bool {
    shown
        .first()
        .is_some_and(|root| root["threadSummary"]["numReplies"] == replies)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn stored_replies_a_summary_may_have_counted_do_not_count_twice() {
    let chat = Chat::start("thread-summary-count", false).await;
    answering_as_of(&chat, 2, in_thread(text("$b", "b", 3), "$root"));
    chat.say(vec![
        root_counting(2),
        in_thread(text("$a", "a", 2), "$root"),
        in_thread(text("$b", "b", 3), "$root"),
    ])
    .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| summary_says(shown, 2))
        .await;

    chat.say(vec![in_thread(text("$c", "c", 4), "$root")]).await;

    chat.until_shown(&target, |shown| summary_says(shown, 3))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_summary_nothing_can_bound_yet_keeps_its_count() {
    let chat = Chat::start("thread-summary-unstored", false).await;
    chat.say(vec![
        root_counting(5),
        in_thread(text("$a", "a", 2), "$root"),
    ])
    .await;
    let target = chat.open().await;

    chat.until_shown(&target, |shown| summary_says(shown, 5))
        .await;
}

/// A homeserver that bundles the content of the latest reply only, and has
/// `count` replies, `latest` the newest.
fn answering_as_of(chat: &Chat, count: u32, latest: Value) {
    chat.answer(move |line, _| {
        if line.contains("/relations/") {
            return Some(listing(count, &latest));
        }
        line.contains("/event/")
            .then(|| Route::ok(root_counting(count)))
    });
}

/// `/relations` of a thread with `count` replies, `latest` the newest.
fn listing(count: u32, latest: &Value) -> Route {
    let mut replies = vec![latest.clone()];
    replies.extend(
        (1..count).map(|number| in_thread(text(&format!("$older-{number}"), "older", 1), "$root")),
    );
    Route::ok(json!({ "chunk": replies }))
}

fn redaction_of(target: &str, ts: u64) -> Value {
    let mut redaction = text(&format!("$redaction-{ts}"), "", ts);
    redaction["type"] = json!("m.room.redaction");
    redaction["redacts"] = json!(target);
    redaction["content"] = json!({ "redacts": target });
    redaction
}

fn root_counting_until(count: u32, latest: Value) -> Value {
    let mut root = root_counting(count);
    root["unsigned"]["m.relations"]["m.thread"]["latest_event"] = latest;
    root
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_after_part_of_a_counted_thread_was_stored_adds_to_the_count() {
    let chat = Chat::start("thread-partly-stored", false).await;
    let stored = in_thread(text("$e", "e", 6), "$root");
    answering_as_of(&chat, 5, stored.clone());
    chat.say(vec![root_counting(5), stored]).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| summary_says(shown, 5))
        .await;

    chat.say(vec![in_thread(text("$f", "f", 7), "$root")]).await;

    chat.until_shown(&target, |shown| summary_says(shown, 6))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn replies_that_came_while_no_timeline_was_open_count_once() {
    let chat = Chat::start("thread-stale-root", false).await;
    let newest = in_thread(text("$g", "g", 8), "$root");
    answering_as_of(&chat, 7, newest.clone());
    chat.say(vec![
        root_counting(5),
        in_thread(text("$f", "f", 7), "$root"),
        newest,
    ])
    .await;

    let target = chat.open().await;

    chat.until_shown(&target, |shown| summary_says(shown, 7))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn older_replies_paged_in_later_were_counted_already() {
    let chat = Chat::start("thread-backfill", false).await;
    let latest = in_thread(text("$c", "c", 4), "$root");
    chat.say(vec![root_counting_until(3, latest.clone()), latest])
        .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| summary_says(shown, 3))
        .await;

    chat.say(vec![in_thread(text("$a", "a", 2), "$root")]).await;
    chat.settled(&target).await;

    assert!(summary_says(&chat.shown(&target), 3));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn redacting_a_counted_reply_takes_it_off_the_count() {
    let chat = Chat::start("thread-redacted", false).await;
    let replies: Vec<Value> = (0..5)
        .map(|n| in_thread(text(&format!("$r{n}"), "reply", n + 2), "$root"))
        .collect();
    let mut events = vec![root_counting_until(5, replies[4].clone())];
    events.extend(replies);
    chat.say(events).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| summary_says(shown, 5))
        .await;

    chat.say(vec![redaction_of("$r1", 20)]).await;

    chat.until_shown(&target, |shown| summary_says(shown, 4))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_redacted_before_the_server_counted_is_not_taken_off_again() {
    let chat = Chat::start("thread-redacted-before", false).await;
    let replies: Vec<Value> = (0..3)
        .map(|n| in_thread(text(&format!("$r{n}"), "reply", n + 2), "$root"))
        .collect();
    let newest = replies[2].clone();
    answering_as_of(&chat, 2, newest);
    let mut events = vec![root_counting(3)];
    events.extend(replies);
    events.push(redaction_of("$r1", 20));
    chat.say(events).await;

    let target = chat.open().await;

    chat.until_shown(&target, |shown| summary_says(shown, 2))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_before_any_timeline_opened_comes_off_the_count_it_followed() {
    let chat = Chat::start("thread-redacted-closed", false).await;
    let replies: Vec<Value> = (0..2)
        .map(|n| in_thread(text(&format!("$r{n}"), "reply", n + 2), "$root"))
        .collect();
    let mut events = vec![root_counting_until(4, replies[1].clone())];
    events.extend(replies);
    chat.say(events).await;
    chat.say(vec![redaction_of("$r0", 20)]).await;

    let target = chat.open().await;

    chat.until_shown(&target, |shown| summary_says(shown, 3))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thread_with_all_its_replies_redacted_shows_no_summary() {
    let chat = Chat::start("thread-emptied", false).await;
    let reply = in_thread(text("$a", "a", 2), "$root");
    chat.say(vec![root_counting_until(1, reply.clone()), reply])
        .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| summary_says(shown, 1))
        .await;

    chat.say(vec![redaction_of("$a", 20)]).await;

    chat.until_shown(&target, |shown| {
        shown
            .first()
            .is_some_and(|root| root["threadSummary"].is_null())
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_count_the_server_could_not_bound_is_asked_about_at_the_next_reply() {
    let chat = Chat::start("thread-bound-later", false).await;
    let asked = Arc::new(AtomicUsize::new(0));
    let first_asked = asked.clone();
    let latest = in_thread(text("$f", "f", 7), "$root");
    chat.answer(move |line, _| {
        if line.contains("/relations/") {
            return Some(listing(6, &latest));
        }
        if !line.contains("/event/") {
            return None;
        }
        Some(match first_asked.fetch_add(1, Ordering::SeqCst) {
            0 => Route::with_status(
                "503 Service Unavailable",
                json!({ "errcode": "M_UNKNOWN", "error": "no" }),
            ),
            _ => Route::ok(root_counting(6)),
        })
    });
    chat.say(vec![root_counting(5)]).await;
    let target = chat.open().await;
    while asked.load(Ordering::SeqCst) == 0 {
        tokio::task::yield_now().await;
    }

    chat.say(vec![in_thread(text("$f", "f", 7), "$root")]).await;

    chat.until_shown(&target, |shown| summary_says(shown, 6))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_landing_between_the_count_and_its_bound_counts_once() {
    let chat = Chat::start("thread-bound-race", false).await;
    let (first, second, landed) = (
        in_thread(text("$a", "a", 2), "$root"),
        in_thread(text("$b", "b", 3), "$root"),
        in_thread(text("$c", "c", 4), "$root"),
    );
    let listed = vec![landed.clone(), second.clone(), first.clone()];
    chat.answer(move |line, _| {
        if line.contains("/relations/") {
            return Some(Route::ok(json!({ "chunk": listed })));
        }
        line.contains("/event/")
            .then(|| Route::ok(root_counting(2)))
    });
    chat.say(vec![root_counting(2), first, second]).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| summary_says(shown, 3))
        .await;

    chat.say(vec![landed]).await;
    chat.say(vec![in_thread(text("$d", "d", 5), "$root")]).await;

    chat.until_shown(&target, |shown| summary_says(shown, 4))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thread_that_never_goes_quiet_is_counted_all_the_same() {
    let chat = Chat::start("thread-bound-busy", false).await;
    let newest = AtomicUsize::new(10);
    let (first, second) = (
        in_thread(text("$a", "a", 2), "$root"),
        in_thread(text("$b", "b", 3), "$root"),
    );
    chat.answer(move |line, _| {
        if line.contains("/event/") {
            return Some(Route::ok(root_counting(2)));
        }
        if !line.contains("/relations/") {
            return None;
        }
        if line.contains("from=older") {
            return Some(Route::ok(json!({ "chunk": [second, first] })));
        }
        let ts = newest.fetch_add(1, Ordering::SeqCst) as u64;
        let reply = in_thread(text(&format!("$new-{ts}"), "new", ts), "$root");
        Some(Route::ok(
            json!({ "chunk": [reply, second], "next_batch": "older" }),
        ))
    });
    chat.say(vec![root_counting(2)]).await;

    let target = chat.open().await;

    chat.until_shown(&target, |shown| summary_says(shown, 3))
        .await;
    assert_eq!(chat.requests_with("/relations/").len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_latest_reply_known_by_its_id_alone_bounds_the_count_of_its_answer() {
    let chat = Chat::start("thread-bound-id", false).await;
    let mut named = root_counting(3);
    named["unsigned"]["m.relations"]["m.thread"]["latest_event"]["event_id"] = json!("$c");
    chat.answer(move |line, _| line.contains("/event/").then(|| Route::ok(named.clone())));
    chat.say(vec![
        root_counting(2),
        in_thread(text("$c", "c", 4), "$root"),
    ])
    .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| summary_says(shown, 3))
        .await;

    chat.say(vec![in_thread(text("$d", "d", 5), "$root")]).await;

    chat.until_shown(&target, |shown| summary_says(shown, 4))
        .await;
    assert!(chat.requests_with("/relations/").is_empty());
}

fn three_replies() -> Vec<Value> {
    vec![
        in_thread(text("$a", "a", 2), "$root"),
        in_thread(text("$b", "b", 3), "$root"),
        in_thread(text("$c", "c", 4), "$root"),
    ]
}

/// `$a` is redacted while `held` keeps back the answer that still counts it,
/// and `server_redacts` after that.
async fn redacting_during_an_answer(
    chat: &Chat,
    held: &HeldAnswers,
    server_redacts: impl FnOnce(),
) -> TimelineTarget {
    chat.say([vec![root_counting(3)], three_replies()].concat())
        .await;
    let target = chat.open().await;
    held.until_arrived().await;

    chat.say(vec![redaction_of("$a", 9)]).await;
    chat.all_taken().await;
    server_redacts();
    held.release();

    chat.until_shown(&target, |shown| summary_says(shown, 2))
        .await;
    target
}

/// Answers `/event` of `$root` with as many replies up to `$c` as `count`
/// holds when asked, holding back the first answer with `held`.
fn counting_from(chat: &Chat, count: &Arc<AtomicUsize>, held: &HeldAnswers) {
    let (count, held) = (count.clone(), held.clone());
    let asked = AtomicUsize::new(0);
    chat.answer(move |line, _| {
        if !line.contains("/event/") {
            return None;
        }
        let now = count.load(Ordering::SeqCst) as u32;
        let latest = in_thread(text("$c", "c", 4), "$root");
        let route = Route::ok(root_counting_until(now, latest));
        Some(if asked.fetch_add(1, Ordering::SeqCst) == 0 {
            route.held_by(&held)
        } else {
            route
        })
    });
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_after_the_server_counted_comes_off_its_count() {
    let chat = Chat::start("thread-redacted-stated", false).await;
    let (count, held) = (Arc::new(AtomicUsize::new(3)), HeldAnswers::default());
    counting_from(&chat, &count, &held);

    let target =
        redacting_during_an_answer(&chat, &held, || count.store(2, Ordering::SeqCst)).await;
    while chat.requests_with("/event/").len() < 2 {
        tokio::task::yield_now().await;
    }
    chat.settled(&target).await;
    assert!(summary_says(&chat.shown(&target), 2));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_after_the_replies_were_listed_comes_off_them() {
    let chat = Chat::start("thread-redacted-listed", false).await;
    let held = HeldAnswers::default();
    let holding = held.clone();
    let mut listed = three_replies();
    listed.reverse();
    chat.answer(move |line, _| {
        if line.contains("/relations/") {
            return Some(Route::ok(json!({ "chunk": listed })).held_by(&holding));
        }
        line.contains("/event/")
            .then(|| Route::ok(root_counting(3)))
    });

    redacting_during_an_answer(&chat, &held, || ()).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_count_with_no_time_of_its_answer_takes_off_no_redaction_twice() {
    let chat = Chat::start("thread-redacted-untimed", false).await;
    let (count, held) = (Arc::new(AtomicUsize::new(2)), HeldAnswers::default());
    counting_from(&chat, &count, &held);

    let target = redacting_during_an_answer(&chat, &held, || ()).await;
    while chat.requests_with("/event/").len() < 2 {
        tokio::task::yield_now().await;
    }
    chat.settled(&target).await;

    assert!(
        summary_says(&chat.shown(&target), 2),
        "{:?}",
        chat.shown(&target)
    );
    assert_eq!(chat.requests_with("/event/").len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_from_long_ago_that_reached_the_server_late_comes_off() {
    let chat = Chat::start("thread-redacted-federated", false).await;
    let count = Arc::new(AtomicUsize::new(4));
    let counted = count.clone();
    chat.answer(move |line, _| {
        let now = counted.load(Ordering::SeqCst) as u32;
        let newest = in_thread(text("$d", "d", 5), "$root");
        line.contains("/event/")
            .then(|| Route::ok(root_counting_until(now, newest)))
    });
    chat.say([vec![root_counting(4)], three_replies()].concat())
        .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| {
        shown[0]["threadSummary"]["latestReply"]["eventId"] == "$d"
    })
    .await;

    count.store(3, Ordering::SeqCst);
    chat.say(vec![redaction_of("$a", 2)]).await;

    chat.until_shown(&target, |shown| summary_says(shown, 3))
        .await;
    while chat.requests_with("/event/").len() < 2 {
        tokio::task::yield_now().await;
    }
    chat.settled(&target).await;
    assert!(summary_says(&chat.shown(&target), 3));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_redacted_by_its_copy_and_then_by_an_event_comes_off_once() {
    let chat = Chat::start("thread-redacted-twice", false).await;
    let newest = in_thread(text("$d", "d", 5), "$root");
    let answered = root_counting_until(3, newest);
    chat.answer(move |line, _| {
        line.contains("/event/")
            .then(|| Route::ok(answered.clone()))
    });
    let mut copy = in_thread(text("$a", "a", 2), "$root");
    copy["content"] = json!({});
    copy["unsigned"] = json!({ "redacted_because": redaction_of("$a", 6) });
    chat.say([vec![root_counting(3)], three_replies(), vec![copy]].concat())
        .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| {
        summary_says(shown, 3) && shown[0]["threadSummary"]["latestReply"]["eventId"] == "$d"
    })
    .await;

    chat.say(vec![redaction_of("$a", 20)]).await;
    chat.settled(&target).await;

    assert!(
        summary_says(&chat.shown(&target), 3),
        "{:?}",
        chat.shown(&target)
    );
    assert_eq!(chat.requests_with("/event/").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limited_count_is_asked_again_when_the_server_said() {
    let chat = Chat::start("thread-bound-rate-limited", false).await;
    let asked = AtomicUsize::new(0);
    chat.answer(move |line, _| {
        if !line.contains("/event/") {
            return None;
        }
        Some(match asked.fetch_add(1, Ordering::SeqCst) {
            0 => Route::with_status(
                "429 Too Many Requests",
                json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow", "retry_after_ms": 1 }),
            ),
            _ => Route::ok(root_counting_until(
                6,
                in_thread(text("$f", "f", 7), "$root"),
            )),
        })
    });
    chat.say(vec![root_counting(5)]).await;

    let target = chat.open().await;

    chat.until_shown(&target, |shown| summary_says(shown, 6))
        .await;
    assert_eq!(chat.requests_with("/event/").len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_newest_threads_are_asked_about_first() {
    let chat = Chat::start("thread-bound-order", false).await;
    let root = |id: &str, ts: u64| {
        let mut root = root_counting(2);
        root["event_id"] = json!(id);
        root["origin_server_ts"] = json!(ts);
        root
    };
    chat.say(vec![root("$early", 1), root("$late", 5)]).await;

    let target = chat.open().await;
    chat.settled(&target).await;

    let sent = chat.session.timelines.bounds_sent(room());
    assert_eq!(
        sent,
        ["$late", "$early"].map(|id| must(OwnedEventId::try_from(id)))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thread_slow_to_answer_holds_up_no_other() {
    let chat = Chat::start("thread-bound-side-by-side", false).await;
    let held = HeldAnswers::default();
    let holding = held.clone();
    let mut other = root_counting(1);
    other["event_id"] = json!("$other");
    let answered = other.clone();
    let reply = in_thread(text("$o", "o", 6), "$other");
    let listed = reply.clone();
    chat.answer(move |line, _| {
        if line.contains("/relations/") {
            return Some(Route::ok(json!({ "chunk": [listed, listed] })));
        }
        if !line.contains("/event/") {
            return None;
        }
        Some(if line.contains("other") {
            Route::ok(answered.clone())
        } else {
            Route::ok(root_counting(2)).held_by(&holding)
        })
    });
    chat.say(vec![root_counting(2)]).await;
    let target = chat.open().await;
    held.until_arrived().await;

    chat.say(vec![other, reply]).await;
    chat.say(vec![in_thread(text("$p", "p", 7), "$other")])
        .await;

    chat.until_shown(&target, |shown| {
        shown.iter().any(|message| {
            message["eventId"] == "$other" && message["threadSummary"]["numReplies"] == 2
        })
    })
    .await;
    held.release();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_root_short_of_what_a_summary_needs_still_shows() {
    let chat = Chat::start("thread-summary-short", false).await;
    let mut root = root_counting(2);
    let summary = &mut root["unsigned"]["m.relations"]["m.thread"];
    if let Some(summary) = summary.as_object_mut() {
        summary.remove("current_user_participated");
    }
    chat.say(vec![root]).await;

    let target = chat.open().await;

    chat.until_bodies(&target, &["root"]).await;
    assert!(summary_says(&chat.shown(&target), 2));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn leaving_a_room_takes_down_its_timelines_and_a_return_starts_anew() {
    let chat = Chat::start("timeline-forget-room", false).await;
    chat.say(vec![text("$a", "a", 1)]).await;
    let target = chat.open().await;
    let thread = thread_of("$a");
    must(chat.session.timelines.open(&thread).await);
    chat.until_bodies(&target, &["a"]).await;

    chat.session.timelines.forget_room(&target.room_id);

    assert!(chat.account.timelines().current(&target.key()).is_none());
    assert!(chat.account.timelines().current(&thread.key()).is_none());
    assert!(
        chat.session
            .timelines
            .existing_core(&target.room_id)
            .is_none()
    );

    chat.say(vec![text("$b", "b", 2)]).await;
    chat.all_taken().await;
    assert!(chat.account.timelines().current(&target.key()).is_none());

    let again = chat.open().await;
    chat.until_bodies(&again, &["a", "b"]).await;
}

mod retention {
    use super::*;
    use crate::timelines::MAX_RETAINED_MAIN_TIMELINES;

    fn room_ids(count: usize) -> Vec<OwnedRoomId> {
        (0..count)
            .map(|number| must(RoomId::parse(format!("!{number}:localhost"))))
            .collect()
    }

    #[test]
    fn keeps_shown_and_recently_opened_main_timelines() {
        let rooms = room_ids(MAX_RETAINED_MAIN_TIMELINES + 2);
        let mut retention = Retention::default();
        retention.open(&rooms[0]);
        let mut dropped = Vec::new();
        for room in &rooms[1..] {
            retention.open(room);
            dropped.extend(retention.close(room));
        }
        assert!(dropped.len() == 1, "{dropped:?}");
        assert_eq!(dropped[0], rooms[1]);

        let gone = retention.close(&rooms[0]);

        assert_eq!(gone, [rooms[0].clone()]);
        assert!(retention.open_views.is_empty());
    }

    #[test]
    fn counts_every_view_of_a_room() {
        let room = &room_ids(1)[0];
        let mut retention = Retention::default();
        retention.open(room);
        retention.open(room);
        retention.close(room);

        assert_eq!(retention.open_views.get(room), Some(&1));
    }

    #[test]
    fn pairs_a_close_that_overtakes_its_open() {
        let room = &room_ids(1)[0];
        let mut retention = Retention::default();

        retention.close(room);
        retention.open(room);
        assert!(retention.open_views.is_empty());

        retention.close(room);
        retention.open(room);
        retention.open(room);
        retention.close(room);
        assert!(retention.open_views.is_empty());
    }
}

/// The commit of what a view already read from the store comes after it
/// opened: of a batch longer than a view opens on, the part it did not show
/// is older than all it shows.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_view_opened_before_the_commit_of_what_it_shows_keeps_the_order() {
    let chat = Chat::start("view-before-commit", false).await;
    let batch: Vec<Value> = (0..600)
        .map(|index| text(&format!("$e{index}"), &format!("{index}"), 1_000 + index))
        .collect();
    chat.say(batch).await;
    let target = chat.open().await;
    chat.all_taken().await;
    let shown = chat.bodies(&target);
    assert!(shown.len() < 600);

    let fresh = (0..600).map(|index| format!("$e{index}"));
    let fresh = fresh.map(|id| must(OwnedEventId::try_from(id))).collect();
    let change = RoomChange {
        fresh,
        ..RoomChange::default()
    };
    let room_commit = RoomCommit {
        change,
        ..RoomCommit::default()
    };
    chat.session.timelines.committed(Commit {
        rooms: [(room().to_owned(), room_commit)].into(),
        ..Commit::default()
    });
    chat.all_taken().await;

    assert_eq!(chat.bodies(&target), shown);
}

/// Two commits, of which sync wrote the second before the first got here. The
/// view opened on the second alone, so nothing of the first is in it to tell
/// where that belongs.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_view_opened_on_a_later_batch_keeps_a_commit_from_before_it_out() {
    let chat = Chat::start("view-before-older-commit", false).await;
    let older: Vec<Value> = (0..50)
        .map(|index| {
            text(
                &format!("$old{index}"),
                &format!("old {index}"),
                1_000 + index,
            )
        })
        .collect();
    let newer: Vec<Value> = (0..600)
        .map(|index| {
            text(
                &format!("$new{index}"),
                &format!("new {index}"),
                2_000 + index,
            )
        })
        .collect();
    chat.say(older).await;
    chat.say(newer).await;
    let target = chat.open().await;
    chat.all_taken().await;
    let shown = chat.bodies(&target);
    assert!(shown.iter().all(|body| body.starts_with("new")));

    let fresh = (0..50).map(|index| format!("$old{index}"));
    let fresh = fresh.map(|id| must(OwnedEventId::try_from(id))).collect();
    let change = RoomChange {
        fresh,
        ..RoomChange::default()
    };
    let room_commit = RoomCommit {
        change,
        ..RoomCommit::default()
    };
    chat.session.timelines.committed(Commit {
        rooms: [(room().to_owned(), room_commit)].into(),
        ..Commit::default()
    });
    chat.all_taken().await;

    assert_eq!(chat.bodies(&target), shown);
}
