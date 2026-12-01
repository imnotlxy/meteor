//! Searching what a room's timeline shows, going back in it as far as the
//! search may.

use super::{Chat, ROOM, event, must, room, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::error::OpResult;
use crate::search::{MessageSearchCriteria, MessageSearchRequest};
use crate::timelines::local_search::WindowSearch;
use meteor_dto::{ChatMessageData, ErrorCode, MessageContentKind, MessageSearchFilterData};
use meteor_net::testing::{HeldAnswers, Route};
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use tokio_util::sync::CancellationToken;

fn criteria(query: &str, filter: MessageSearchFilterData) -> MessageSearchCriteria {
    let Some(criteria) = MessageSearchCriteria::new(query, &filter) else {
        panic!("the search should have criteria");
    };
    criteria
}

fn query(query: &str) -> MessageSearchCriteria {
    criteria(query, MessageSearchFilterData::default())
}

async fn search(
    chat: &Chat,
    criteria: &MessageSearchCriteria,
    anchor: Option<&str>,
    limit: u32,
    window: u32,
) -> OpResult<(Vec<ChatMessageData>, bool)> {
    let search = WindowSearch::new(room(), criteria, anchor, limit, window);
    chat.session
        .timelines
        .search_window(&search, &CancellationToken::new())
        .await
}

/// The event IDs of all the pages of a search, ten at a time.
async fn search_pages(chat: &Chat, criteria: &MessageSearchCriteria) -> Vec<String> {
    let mut found = Vec::new();
    let mut anchor = None::<String>;
    loop {
        let (page, reached_start) = must(search(chat, criteria, anchor.as_deref(), 10, 1000).await);
        anchor = page.last().map(|message| message.id.clone()).or(anchor);
        found.extend(page.into_iter().filter_map(|message| message.event_id));
        if reached_start {
            return found;
        }
    }
}

fn numbered(count: u64, needle_at: u64) -> Vec<Value> {
    (0..count)
        .map(|index| {
            let body = if index == needle_at {
                "the needle".to_owned()
            } else {
                format!("message {index}")
            };
            text(&format!("$e{index}"), &body, 1_000 + index)
        })
        .collect()
}

fn pages_answer(line: &str, pages: &[(&str, Vec<Value>, Option<&str>)]) -> Option<Route> {
    if !line.contains("/messages") {
        return None;
    }
    let (token, events, end) = pages
        .iter()
        .find(|(token, _, _)| line.contains(&format!("from={token}")))?;
    Some(Route::ok(
        json!({ "chunk": events, "start": token, "end": end }),
    ))
}

async fn say_after_a_gap(chat: &Chat, events: Vec<Value>) {
    chat.deliver(json!({ "timeline": events, "prev_batch": "t1", "limited": true }))
        .await;
}

/// Every fifth event is Bob's image, and one of Bob's events could not be
/// decrypted; the others are files and text.
fn mixed_history() -> Vec<Value> {
    (0..200)
        .map(|index| {
            let event_id = format!("$e{index}");
            let timestamp = 1_000 + index;
            if index == 150 {
                let mut encrypted = event(
                    &event_id,
                    BOB,
                    timestamp,
                    json!({
                        "algorithm": "m.megolm.v1.aes-sha2",
                        "ciphertext": "AwgAEnACgAkLmt6qF84IK++J7UDH2Za1YVchHyprqTqsg",
                        "device_id": "BOBDEVICE",
                        "sender_key": "aV9BpqYFqJpKYmgERyGv/6QyKMcgLqxM05V0gvzg9Yk",
                        "session_id": "mHRq8aX9vY0qP8C3EVpBKlkbqVLGsWgaRF5e0aq7xpI",
                    }),
                );
                encrypted["type"] = json!("m.room.encrypted");
                return encrypted;
            }
            match index % 5 {
                0 => event(
                    &event_id,
                    BOB,
                    timestamp,
                    json!({
                        "msgtype": "m.image",
                        "body": format!("photo-{index}.png"),
                        "url": "mxc://localhost/image",
                    }),
                ),
                1 => event(
                    &event_id,
                    ALICE,
                    timestamp,
                    json!({
                        "msgtype": "m.file",
                        "body": format!("notes-{index}.txt"),
                        "url": "mxc://localhost/file",
                    }),
                ),
                _ => event(
                    &event_id,
                    ALICE,
                    timestamp,
                    json!({ "msgtype": "m.text", "body": format!("message {index}") }),
                ),
            }
        })
        .collect()
}

async fn with_mixed_history(name: &str) -> Chat {
    let chat = Chat::start(name, false).await;
    chat.say(mixed_history()).await;
    chat
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_missing_anchor_is_not_taken_for_either_end() {
    let chat = Chat::start("window-missing-anchor", false).await;
    chat.say(numbered(4, 9)).await;
    let target = chat.open().await;
    chat.settled(&target).await;

    let result = search(&chat, &query("message"), Some("id-$gone"), 10, 100).await;

    assert_eq!(
        result.err().map(|error| error.code),
        Some(ErrorCode::NotFound)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn search_sees_history_the_timeline_held_back() {
    let chat = Chat::start("window-held-back", false).await;
    chat.say(numbered(600, 10)).await;
    let target = chat.open().await;
    chat.settled(&target).await;
    assert!(chat.bodies(&target).len() < 590);

    let (results, _) = must(search(&chat, &query("needle"), None, 1, 600).await);

    assert_eq!(results.len(), 1);
    assert_eq!(results[0].body, "the needle");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn search_goes_to_the_server_for_what_the_store_does_not_hold() {
    let chat = Chat::start("window-server", false).await;
    let older = numbered(200, 10);
    let newest_first: Vec<Value> = older.into_iter().rev().collect();
    chat.answer(move |line, _| pages_answer(line, &[("t1", newest_first.clone(), None)]));
    say_after_a_gap(&chat, vec![text("$latest", "hello", 5_000)]).await;

    let (results, _) = must(search(&chat, &query("needle"), None, 1, 300).await);

    assert_eq!(results.len(), 1);
    assert_eq!(results[0].body, "the needle");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn empty_server_pages_count_against_the_window_one_request_each() {
    let chat = Chat::start("window-empty-pages", false).await;
    let requests = Arc::new(AtomicUsize::new(0));
    let counter = requests.clone();
    chat.answer(move |line, _| {
        line.contains("/messages").then(|| {
            let page = counter.fetch_add(1, Ordering::SeqCst);
            Route::ok(json!({
                "chunk": [],
                "start": format!("next{page}"),
                "end": format!("next{}", page + 1),
            }))
        })
    });
    say_after_a_gap(&chat, vec![text("$e0", "hello", 1_000)]).await;

    let (results, window_covered) = must(search(&chat, &query("needle"), None, 1, 300).await);

    assert!(results.is_empty());
    assert!(window_covered);
    assert_eq!(requests.load(Ordering::SeqCst), 3);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn search_stops_paginating_once_cancelled() {
    let chat = Chat::start("window-cancelled", false).await;
    let cancel = CancellationToken::new();
    let cancelling = cancel.clone();
    let requests = Arc::new(AtomicUsize::new(0));
    let counter = requests.clone();
    chat.answer(move |line, _| {
        line.contains("/messages").then(|| {
            let page = counter.fetch_add(1, Ordering::SeqCst);
            if page == 1 {
                cancelling.cancel();
            }
            Route::ok(json!({
                "chunk": [],
                "start": format!("next{page}"),
                "end": format!("next{}", page + 1),
            }))
        })
    });
    say_after_a_gap(&chat, vec![text("$e0", "the needle", 1_000)]).await;
    let criteria = query("needle");
    let window = WindowSearch::new(room(), &criteria, None, 25, 5000);

    let (results, covered) = must(chat.session.timelines.search_window(&window, &cancel).await);

    assert_eq!(requests.load(Ordering::SeqCst), 2);
    assert_eq!(results.len(), 1);
    assert!(!covered);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cancelled_search_asks_nothing_of_the_server() {
    let chat = Chat::start("window-cancelled-first", false).await;
    say_after_a_gap(&chat, vec![text("$e0", "hello", 1_000)]).await;
    let cancel = CancellationToken::new();
    cancel.cancel();
    let criteria = query("needle");
    let window = WindowSearch::new(room(), &criteria, None, 25, 5000);

    let (results, covered) = must(chat.session.timelines.search_window(&window, &cancel).await);

    assert!(results.is_empty());
    assert!(!covered);
    assert!(chat.requests_with("/messages").is_empty());
}

/// A room that answers `/messages` for its first page only once told to.
async fn with_a_held_page(name: &str) -> (Arc<Chat>, HeldAnswers) {
    let chat = Arc::new(Chat::start(name, false).await);
    let held = HeldAnswers::default();
    let holding = held.clone();
    chat.answer(move |line, _| {
        line.contains("/messages").then(|| {
            Route::ok(json!({ "chunk": [text("$old", "the needle", 500)], "start": "t1" }))
                .held_by(&holding)
        })
    });
    say_after_a_gap(&chat, vec![text("$e0", "hello", 1_000)]).await;
    (chat, held)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn search_waits_for_the_turn_of_a_pagination_in_flight() {
    let (chat, held) = with_a_held_page("window-parks").await;
    let target = chat.open().await;
    let paging = {
        let (chat, target) = (chat.clone(), target.clone());
        tokio::spawn(async move { chat.session.timelines.load_previous(&target, 20).await })
    };
    held.until_arrived().await;

    let searching = {
        let chat = chat.clone();
        tokio::spawn(async move {
            let criteria = query("needle");
            search(&chat, &criteria, None, 1, 100)
                .await
                .map(|(results, _)| results.len())
        })
    };
    chat.account.backfill_turns().until_foreground_work(2).await;
    held.release();

    assert!(matches!(must(paging.await), Ok(true)));
    assert_eq!(must(must(searching.await)), 1);
    assert_eq!(chat.requests_with("/messages").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_newer_search_or_closing_the_page_cancels_the_room_search() {
    let (chat, held) = with_a_held_page("window-superseded").await;
    let request = |query: &str| MessageSearchRequest {
        room_id: ROOM.to_owned(),
        query: query.to_owned(),
        filter: MessageSearchFilterData::default(),
        anchor_message_id: None,
        limit: 25,
        search_backwards_limit: 100,
        use_server_search: false,
        use_local_index: false,
        server_next_batch: None,
    };
    let first = {
        let (chat, request) = (chat.clone(), request("needle"));
        tokio::spawn(async move { chat.session.search_messages(request).await })
    };
    held.until_arrived().await;

    let second = {
        let (chat, request) = (chat.clone(), request("other"));
        tokio::spawn(async move { chat.session.search_messages(request).await })
    };
    let first = must(must(first.await));
    assert!(!first.reached_start);

    chat.session.search.cancel(room());
    let second = must(must(second.await));
    assert!(!second.reached_start);
    held.release();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pages_keep_the_filters_without_duplicates_or_gaps() {
    let chat = with_mixed_history("window-pages").await;
    let criteria = criteria(
        "",
        MessageSearchFilterData {
            sender_ids: vec![BOB.to_owned()],
            kinds: vec![MessageContentKind::Image],
            ..MessageSearchFilterData::default()
        },
    );

    let found = search_pages(&chat, &criteria).await;

    let expected: Vec<String> = (0..200)
        .rev()
        .filter(|index| index % 5 == 0 && *index != 150)
        .map(|index| format!("$e{index}"))
        .collect();
    assert_eq!(found, expected);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn filters_find_nothing_in_undecryptable_events() {
    let chat = with_mixed_history("window-undecryptable").await;
    let criteria = criteria(
        "",
        MessageSearchFilterData {
            sender_ids: vec![BOB.to_owned()],
            from_millis: Some(1_146),
            until_millis: Some(1_156),
            ..MessageSearchFilterData::default()
        },
    );

    let found = search_pages(&chat, &criteria).await;

    assert_eq!(found, ["$e155"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn kind_filter_narrows_a_query() {
    let chat = with_mixed_history("window-kind").await;
    let criteria = criteria(
        "19",
        MessageSearchFilterData {
            kinds: vec![MessageContentKind::File],
            ..MessageSearchFilterData::default()
        },
    );

    let found = search_pages(&chat, &criteria).await;

    // Texts like "message 192" and images like "photo-195.png" match too.
    assert_eq!(found, ["$e196", "$e191"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn stops_going_back_once_history_is_older_than_the_date_range() {
    let chat = Chat::start("window-date-range", false).await;
    let older: Vec<Value> = (0..5u64)
        .rev()
        .map(|index| text(&format!("$old{index}"), "older", 100 + index))
        .collect();
    chat.answer(move |line, _| {
        pages_answer(
            line,
            &[
                ("t1", older.clone(), Some("t2")),
                ("t2", vec![text("$older", "much older", 50)], None),
            ],
        )
    });
    say_after_a_gap(&chat, numbered(3, 9)).await;
    let criteria = criteria(
        "",
        MessageSearchFilterData {
            from_millis: Some(1_000),
            ..MessageSearchFilterData::default()
        },
    );

    let (results, ended) = must(search(&chat, &criteria, None, 25, 5000).await);

    assert_eq!(results.len(), 3);
    assert!(ended);
    assert_eq!(chat.requests_with("/messages").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_voice_messages_are_voice_and_other_audio_is_a_file() {
    let chat = Chat::start("window-voice", false).await;
    let file = |id: &str, ts, content| event(id, BOB, ts, content);
    chat.say(vec![
        file(
            "$voice",
            1_000,
            json!({
                "msgtype": "m.audio",
                "body": "Voice message",
                "url": "mxc://localhost/voice",
                "org.matrix.msc1767.audio": { "duration": 2_000, "waveform": [] },
                "org.matrix.msc3245.voice": {},
            }),
        ),
        file(
            "$song",
            1_001,
            json!({ "msgtype": "m.audio", "body": "song.mp3", "url": "mxc://localhost/song" }),
        ),
        file(
            "$notes",
            1_002,
            json!({ "msgtype": "m.file", "body": "notes.txt", "url": "mxc://localhost/notes" }),
        ),
        file(
            "$clip",
            1_003,
            json!({ "msgtype": "m.video", "body": "clip.mp4", "url": "mxc://localhost/clip" }),
        ),
    ])
    .await;
    let of_kind = |kind| {
        criteria(
            "",
            MessageSearchFilterData {
                kinds: vec![kind],
                ..MessageSearchFilterData::default()
            },
        )
    };

    assert_eq!(
        search_pages(&chat, &of_kind(MessageContentKind::Voice)).await,
        ["$voice"]
    );
    assert_eq!(
        search_pages(&chat, &of_kind(MessageContentKind::File)).await,
        ["$notes", "$song"]
    );
    assert_eq!(
        search_pages(&chat, &of_kind(MessageContentKind::Video)).await,
        ["$clip"]
    );
}
