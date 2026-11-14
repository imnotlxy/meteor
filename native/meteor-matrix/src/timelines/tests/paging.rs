//! The live timeline, its history and the holes in it.

use super::{Chat, event, must, text};
use crate::crypto::test_server::BOB;
use meteor_dto::ErrorCode;
use meteor_net::testing::Route;
use serde_json::{Value, json};
use std::time::Duration;
use tokio::sync::mpsc;

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_open_timeline_shows_what_arrives() {
    let chat = Chat::start("arrives", false).await;
    chat.say(vec![text("$a", "a", 1)]).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["a"]).await;

    chat.say(vec![text("$b", "b", 2)]).await;

    chat.until_bodies(&target, &["a", "b"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_opens_on_its_messages_after_an_answer_with_nothing_new() {
    let chat = Chat::start("nothing-new", false).await;
    chat.say(vec![text("$a", "a", 1)]).await;
    chat.deliver(json!({ "timeline": [], "prev_batch": "receipts-only" }))
        .await;

    let target = chat.open().await;

    chat.until_bodies(&target, &["a"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_with_nothing_new_leaves_no_hole_before_the_next_message() {
    let chat = Chat::start("no-hole", false).await;
    chat.say(vec![text("$a", "a", 1)]).await;
    chat.deliver(json!({ "timeline": [], "prev_batch": "receipts-only" }))
        .await;
    chat.say(vec![text("$b", "b", 2)]).await;

    let target = chat.open().await;

    chat.until_bodies(&target, &["a", "b"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_first_answer_without_events_still_leads_back_to_the_history() {
    let chat = Chat::start("first-empty", false).await;
    chat.deliver(json!({ "timeline": [], "prev_batch": "t1" }))
        .await;
    chat.answer(|line, _| {
        (line.contains("/messages") && line.contains("from=t1"))
            .then(|| Route::ok(json!({ "chunk": [text("$a", "a", 1)], "start": "t1" })))
    });
    let target = chat.open().await;

    let reached_start = chat.session.timelines.load_previous(&target, 20).await;

    assert!(matches!(reached_start, Ok(true)), "{reached_start:?}");
    chat.until_bodies(&target, &["a"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn going_back_asks_the_server_from_the_gap_and_shows_the_page() {
    let chat = Chat::start("going-back", false).await;
    chat.deliver(json!({
        "timeline": [text("$c", "c", 3)],
        "prev_batch": "t1",
        "limited": true,
    }))
    .await;
    chat.answer(|line, _| {
        (line.contains("/messages") && line.contains("from=t1")).then(|| {
            Route::ok(json!({
                "chunk": [text("$b", "b", 2), text("$a", "a", 1)],
                "start": "t1",
            }))
        })
    });
    let target = chat.open().await;
    chat.until_bodies(&target, &["c"]).await;

    let reached_start = chat.session.timelines.load_previous(&target, 20).await;

    assert!(matches!(reached_start, Ok(true)), "{reached_start:?}");
    chat.until_bodies(&target, &["a", "b", "c"]).await;
}

fn limited(event: Value, prev_batch: &str) -> Value {
    json!({ "timeline": [event], "prev_batch": prev_batch, "limited": true })
}

fn page_of(events: Vec<Value>, start: &str, end: Option<&str>) -> Route {
    let mut page = json!({ "chunk": events, "start": start });
    if let Some(end) = end {
        page["end"] = json!(end);
    }
    Route::ok(page)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_after_a_reconnect_keeps_the_shown_history_and_fills_on_the_way_back() {
    let chat = Chat::start("reconnect-gap", false).await;
    chat.say(vec![text("$a", "a", 1), text("$b", "b", 2)]).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["a", "b"]).await;

    chat.deliver(limited(text("$d", "d", 4), "t1")).await;
    chat.until_bodies(&target, &["a", "b", "d"]).await;
    chat.answer(|line, _| {
        line.contains("from=t1")
            .then(|| page_of(vec![text("$c", "c", 3), text("$b", "b", 2)], "t1", None))
    });

    must(chat.session.timelines.load_previous(&target, 20).await);

    assert_eq!(chat.bodies(&target), ["a", "b", "c", "d"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_start_stays_reached_across_a_reconnect() {
    let chat = Chat::start("reconnect-start", false).await;
    chat.deliver(limited(text("$b", "b", 2), "t1")).await;
    chat.answer(|line, _| {
        if line.contains("from=t1") {
            return Some(page_of(vec![text("$a", "a", 1)], "t1", None));
        }
        line.contains("from=t2")
            .then(|| page_of(vec![text("$b", "b", 2)], "t2", None))
    });
    let target = chat.open().await;
    chat.until_bodies(&target, &["b"]).await;
    must(chat.session.timelines.load_previous(&target, 20).await);
    assert!(must(
        chat.session.timelines.load_previous(&target, 20).await
    ));
    assert_eq!(chat.bodies(&target), ["a", "b"]);

    chat.deliver(limited(text("$c", "c", 3), "t2")).await;
    chat.until_bodies(&target, &["a", "b", "c"]).await;

    assert!(must(
        chat.session.timelines.load_previous(&target, 20).await
    ));
    assert_eq!(chat.requests_with("from=t1").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_of_hidden_events_goes_on_to_what_shows() {
    let chat = Chat::start("hidden-page", false).await;
    chat.deliver(limited(text("$c", "c", 3), "t1")).await;
    chat.answer(|line, _| {
        if line.contains("from=t1") {
            let relation = json!({ "rel_type": "m.annotation", "event_id": "$c", "key": "x" });
            let mut hidden = event("$reaction", BOB, 2, json!({ "m.relates_to": relation }));
            hidden["type"] = json!("m.reaction");
            return Some(page_of(vec![hidden], "t1", Some("t2")));
        }
        line.contains("from=t2")
            .then(|| page_of(vec![text("$a", "a", 1)], "t2", None))
    });
    let target = chat.open().await;
    chat.until_bodies(&target, &["c"]).await;

    must(chat.session.timelines.load_previous(&target, 20).await);

    assert_eq!(chat.bodies(&target), ["a", "c"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn signing_out_ends_a_page_in_flight_and_publishes_nothing_of_it() {
    let chat = Chat::start("signing-out", false).await;
    chat.deliver(limited(text("$c", "c", 3), "t1")).await;
    let (asking, mut asked) = mpsc::unbounded_channel();
    chat.answer(move |line, _| {
        line.contains("from=t1").then(|| {
            let _ = asking.send(());
            let mut route = page_of(vec![text("$b", "b", 2)], "t1", None);
            // Longer than a test may run: only signing out ends the wait.
            route.delay = Duration::from_secs(60);
            route
        })
    });
    let target = chat.open().await;
    chat.until_bodies(&target, &["c"]).await;
    let (timelines, paged) = (chat.session.timelines.clone(), target.clone());
    let in_flight = tokio::spawn(async move { timelines.load_previous(&paged, 20).await });
    assert!(asked.recv().await.is_some());

    chat.app.manager.logout(&chat.app.issued()).await;

    let error = must(in_flight.await).err().map(|error| error.code);
    assert_eq!(error, Some(ErrorCode::SessionEnded));
    assert!(!chat.bodies(&target).contains(&"b".to_owned()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_batch_a_room_subscription_brings_shows_what_came_before_the_shown_events() {
    let chat = Chat::start("timeline-subscription-batch", false).await;
    chat.say(vec![text("$c", "c", 3)]).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["c"]).await;

    chat.deliver(json!({
        "timeline": [text("$a", "a", 1), text("$b", "b", 2), text("$c", "c", 3)],
        "limited": true,
        "prev_batch": "before-a",
    }))
    .await;

    chat.until_bodies(&target, &["a", "b", "c"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_reaching_past_the_known_events_keeps_the_rest_for_the_way_back() {
    let chat = Chat::start("timeline-gap-page-overlap", false).await;
    chat.deliver(json!({
        "timeline": [text("$c", "c", 3), text("$d", "d", 4)],
        "limited": true,
        "prev_batch": "before-c",
    }))
    .await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["c", "d"]).await;
    chat.answer(|line, _| {
        let chunk = if line.contains("from=before-e") {
            vec![text("$d", "d", 4), text("$c", "c", 3), text("$b", "b", 2)]
        } else if line.contains("from=before-c") {
            vec![text("$b", "b", 2), text("$a", "a", 1)]
        } else {
            return None;
        };
        Some(Route::ok(json!({ "chunk": chunk, "start": "s" })))
    });

    chat.deliver(json!({
        "timeline": [text("$e", "e", 5)],
        "limited": true,
        "prev_batch": "before-e",
    }))
    .await;
    chat.until_bodies(&target, &["c", "d", "e"]).await;
    chat.all_taken().await;
    assert_eq!(chat.bodies(&target), ["c", "d", "e"]);

    must(chat.session.timelines.load_previous(&target, 10).await);
    chat.until_bodies(&target, &["a", "b", "c", "d", "e"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_batch_repeating_all_after_a_gap_leaves_one_gap() {
    let chat = Chat::start("timeline-gap-collapse", false).await;
    chat.deliver(limited(text("$c", "c", 3), "before-c")).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["c"]).await;
    chat.answer(|line, _| {
        line.contains("from=again-before-c")
            .then(|| page_of(vec![text("$b", "b", 2)], "s", None))
    });

    chat.deliver(json!({
        "timeline": [text("$c", "c", 3), text("$d", "d", 4)],
        "limited": true,
        "prev_batch": "again-before-c",
    }))
    .await;
    chat.until_bodies(&target, &["c", "d"]).await;
    chat.all_taken().await;

    let reached_start = chat.session.timelines.load_previous(&target, 10).await;

    assert!(matches!(reached_start, Ok(true)), "{reached_start:?}");
    chat.until_bodies(&target, &["b", "c", "d"]).await;
    assert!(chat.requests_with("from=before-c").is_empty());
}
