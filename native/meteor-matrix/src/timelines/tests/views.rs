//! Which timelines of a room are open, and what happens to them.

use super::{Chat, ROOM, event, focused_on, must, room, text, thread_of};
use crate::crypto::test_server::ALICE;
use crate::timelines::{Retention, TimelineTarget};
use meteor_dto::ErrorCode;
use meteor_net::testing::Route;
use ruma::{OwnedRoomId, RoomId};
use serde_json::{Value, json};
use std::{collections::HashMap, time::Duration};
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

    let code = |paged: Result<bool, meteor_dto::HubError>| paged.err().map(|error| error.code);
    assert_eq!(code(must(in_flight.await)), Some(ErrorCode::NotFound));
    assert_eq!(code(must(queued.await)), Some(ErrorCode::NotFound));
    assert!(chat.account.timelines().current(&target.key()).is_none());
}

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

    chat.until_shown(&target, |shown| shown[0]["redaction"].is_object())
        .await;
}

#[tokio::test]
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
        shown.len() == 2 && shown[1]["redaction"].is_object()
    })
    .await;
}

#[tokio::test]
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
        shown.len() == 2 && shown[1]["redaction"].is_object()
    })
    .await;
}

#[tokio::test]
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
            .is_some_and(|last| last["redaction"].is_object())
    })
    .await;
}

#[tokio::test]
async fn closing_removes_a_timeline_and_its_snapshot() {
    let chat = Chat::start("closing", false).await;
    chat.say(vec![text("$root", "Root", 1)]).await;
    let thread = thread_of("$root");
    chat.open_target(&thread).await;
    chat.until_bodies(&thread, &["Root"]).await;

    chat.session.timelines.close(&thread).await;

    assert!(chat.account.timelines().current(&thread.key()).is_none());
}

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
async fn a_room_in_the_clear_has_no_identities_to_follow() {
    let chat = Chat::start("identities-clear", false).await;
    let target = chat.open().await;
    assert!(!chat.session.security.follows_identities_of(&target.room_id));
}

#[tokio::test]
async fn a_thread_alone_does_not_follow_identities() {
    let chat = Chat::start("identities-thread", true).await;
    let thread = thread_of("$root");
    must(chat.session.timelines.open(&thread).await);
    assert!(!chat.session.security.follows_identities_of(&thread.room_id));
}

#[tokio::test]
async fn a_close_that_overtook_its_open_leaves_nothing_followed() {
    let chat = Chat::start("identities-overtaken", true).await;
    let target = TimelineTarget::room(room());
    chat.session.timelines.close(&target).await;
    must(chat.session.timelines.open(&target).await);
    assert!(!chat.session.security.follows_identities_of(&target.room_id));
}

#[tokio::test]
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

#[tokio::test]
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
