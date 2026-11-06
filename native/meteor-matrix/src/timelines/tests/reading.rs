//! Read receipts, the read marker and what they make of unread messages.

use super::{Chat, ROOM, event, must, room, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::ops::mark_room_as_read;
use crate::timelines::{Commit, TimelineTarget};
use meteor_net::testing::Route;
use ruma::OwnedEventId;
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};

fn id(event_id: &str) -> OwnedEventId {
    must(OwnedEventId::try_from(event_id))
}

fn messages(numbers: impl IntoIterator<Item = u64>) -> Vec<Value> {
    numbers
        .into_iter()
        .map(|number| {
            text(
                &format!("${number}"),
                &format!("message {number}"),
                number + 1,
            )
        })
        .collect()
}

fn fully_read(event_id: &str) -> Vec<Value> {
    vec![json!({ "type": "m.fully_read", "content": { "event_id": event_id } })]
}

fn own_receipt(event_id: &str) -> Value {
    json!({ event_id: { "m.read": { ALICE: { "ts": 1, "thread_id": "main" } } } })
}

fn accepting_receipts(line: &str) -> Option<Route> {
    (line.starts_with("POST") && line.contains("/receipt/")).then(|| Route::ok(json!({})))
}

async fn room_with(
    name: &str,
    events: Vec<Value>,
    receipts: Value,
    account_data: Vec<Value>,
) -> Chat {
    let chat = Chat::start(name, false).await;
    chat.say_with(events, receipts, account_data).await;
    chat.answer(|line, _| accepting_receipts(line));
    chat
}

/// The events receipts of the type went out for, in order.
fn receipts(chat: &Chat, receipt_type: &str) -> Vec<String> {
    let fragment = format!("/receipt/{receipt_type}/");
    chat.requests_with(&fragment)
        .iter()
        .filter_map(|(line, _)| {
            let (_, rest) = line.split_once(&fragment)?;
            let target = rest.split([' ', '?']).next()?;
            Some(target.replace("%24", "$"))
        })
        .collect()
}

fn read_receipts(chat: &Chat) -> Vec<String> {
    receipts(chat, "m.read")
}

fn read_markers(chat: &Chat) -> Vec<String> {
    receipts(chat, "m.fully_read")
}

async fn see(chat: &Chat, seen: &str, reached_latest: bool) -> meteor_dto::HubResult<()> {
    chat.session
        .timelines
        .mark_read_up_to(room(), id(seen), reached_latest)
        .await
}

#[tokio::test]
async fn a_message_arriving_after_the_newest_one_seen_stays_unread() {
    let chat = room_with("seen", messages(0..4), json!({}), fully_read("$0")).await;
    chat.open().await;

    assert!(see(&chat, "$2", true).await.is_ok());
    assert_eq!(read_receipts(&chat), ["$2"]);
    assert_eq!(read_markers(&chat), ["$2"]);

    assert!(see(&chat, "$3", true).await.is_ok());
    assert_eq!(read_receipts(&chat), ["$2", "$3"]);
    assert_eq!(read_markers(&chat), ["$2", "$3"]);
}

#[tokio::test]
async fn the_read_marker_only_moves_to_events_placed_after_the_one_it_names() {
    let chat = room_with(
        "placed",
        messages(80..101),
        own_receipt("$90"),
        fully_read("$90"),
    )
    .await;
    chat.open().await;

    // Seen in a focused timeline the live one does not overlap.
    let _ = see(&chat, "$10", false).await;
    let _ = see(&chat, "$85", false).await;
    assert!(read_markers(&chat).is_empty());

    let _ = see(&chat, "$95", false).await;
    // Behind what was just sent, though the synced marker still names $90.
    let _ = see(&chat, "$92", false).await;

    assert_eq!(read_markers(&chat), ["$95"]);
    assert_eq!(read_receipts(&chat), ["$95"]);
}

#[tokio::test]
async fn a_read_marker_that_cannot_be_placed_stays_unless_the_newest_message_was_seen() {
    let chat = room_with("unplaced", messages(80..101), json!({}), fully_read("$40")).await;
    chat.open().await;

    let _ = see(&chat, "$10", false).await;
    let _ = see(&chat, "$85", false).await;
    assert!(read_markers(&chat).is_empty());

    let _ = see(&chat, "$100", true).await;

    assert_eq!(read_markers(&chat), ["$100"]);
}

/// Fails the first read marker with `status`.
fn failing_first_marker(chat: &Chat, status: &'static str) {
    let requests = Arc::new(AtomicUsize::new(0));
    chat.answer(move |line, _| {
        if line.contains("/receipt/m.fully_read/") && requests.fetch_add(1, Ordering::SeqCst) == 0 {
            return Some(Route::with_status(
                status,
                json!({ "errcode": "M_UNKNOWN", "error": "no" }),
            ));
        }
        accepting_receipts(line)
    });
}

#[tokio::test]
async fn a_read_marker_that_failed_is_sent_again_with_the_same_event_after_a_sync() {
    let chat = room_with("resent", messages(0..4), json!({}), fully_read("$0")).await;
    failing_first_marker(&chat, "503 Service Unavailable");
    let target = chat.open().await;

    assert!(see(&chat, "$2", false).await.is_err());
    assert_eq!(read_receipts(&chat), ["$2"]);

    chat.settled(&target).await;
    chat.app
        .heard
        .until(|_| read_markers(&chat).len() == 2)
        .await;

    assert_eq!(read_markers(&chat), ["$2", "$2"]);
    assert_eq!(read_receipts(&chat), ["$2"]);
}

#[tokio::test]
async fn a_read_marker_the_server_turned_down_is_not_sent_again() {
    let chat = room_with("refused", messages(0..4), json!({}), fully_read("$0")).await;
    failing_first_marker(&chat, "400 Bad Request");
    let target = chat.open().await;
    chat.settled(&target).await;

    assert!(see(&chat, "$2", false).await.is_err());
    chat.settled(&target).await;
    chat.settled(&target).await;

    assert_eq!(read_markers(&chat), ["$2"]);
}

#[tokio::test]
async fn leaving_a_room_forgets_what_failed_to_go_out() {
    let chat = room_with("left", messages(0..4), json!({}), fully_read("$0")).await;
    failing_first_marker(&chat, "503 Service Unavailable");
    let target = chat.open().await;
    chat.settled(&target).await;
    assert!(see(&chat, "$2", false).await.is_err());

    // Handed over directly: a sync tick of its own would resend first.
    chat.session.timelines.committed(Commit {
        left: vec![room().to_owned()],
        ..Commit::default()
    });
    chat.all_taken().await;

    assert!(!chat.session.timelines.has_failed_reads(room()));
    assert_eq!(read_markers(&chat), ["$2"]);
}

fn reaction(id: &str, to: &str, ts: u64) -> Value {
    let mut reaction = event(
        id,
        BOB,
        ts,
        json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": to, "key": "x" } }),
    );
    reaction["type"] = json!("m.reaction");
    reaction
}

fn in_thread(mut event: Value, root: &str) -> Value {
    event["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": root });
    event
}

async fn body_marked(chat: &Chat) -> Option<String> {
    let target = chat.open().await;
    chat.until_shown(&target, |shown| !shown.is_empty()).await;
    chat.marked(&target)
        .and_then(|message| message["body"].as_str().map(str::to_owned))
}

#[tokio::test]
async fn a_read_marker_on_a_reaction_points_at_the_next_message() {
    let mut events = messages(0..2);
    events.push(reaction("$r", "$1", 3));
    events.extend(messages(2..4).into_iter().map(|mut event| {
        event["origin_server_ts"] = json!(event["origin_server_ts"].as_u64().unwrap_or(0) + 10);
        event
    }));
    let chat = room_with("on-reaction", events, json!({}), fully_read("$r")).await;

    assert_eq!(body_marked(&chat).await.as_deref(), Some("message 2"));
    let focus = chat
        .session
        .timelines
        .unloaded_oldest_unread_event(room())
        .await;
    assert!(matches!(focus, Ok(None)), "{focus:?}");
}

#[tokio::test]
async fn a_read_marker_on_an_in_thread_reply_points_at_the_next_message_of_the_room() {
    let mut events = messages(0..2);
    events.push(in_thread(text("$t", "in thread", 3), "$1"));
    let mut later = messages(2..3);
    later[0]["origin_server_ts"] = json!(20);
    events.extend(later);
    let chat = room_with("on-thread", events, json!({}), fully_read("$t")).await;

    assert_eq!(body_marked(&chat).await.as_deref(), Some("message 2"));
}

#[tokio::test]
async fn an_unloaded_in_thread_read_marker_opens_at_the_next_event_of_the_room() {
    let chat = room_with("unloaded", messages(50..52), json!({}), fully_read("$t")).await;
    chat.answer(|line, _| {
        (line.starts_with("GET") && line.contains("/context/")).then(|| {
            Route::ok(json!({
                "event": in_thread(text("$t", "in thread", 1), "$root"),
                "events_before": [],
                "events_after": [
                    in_thread(text("$t2", "in thread", 2), "$root"),
                    text("$3", "message 3", 3),
                ],
                "start": "before",
                "end": "after",
                "state": [],
            }))
        })
    });
    chat.open().await;

    let focus = chat
        .session
        .timelines
        .unloaded_oldest_unread_event(room())
        .await;

    assert!(
        matches!(&focus, Ok(Some(event_id)) if event_id.as_str() == "$3"),
        "{focus:?}"
    );
}

#[tokio::test]
async fn a_room_its_receipts_count_as_read_has_no_read_marker() {
    let chat = room_with(
        "all-read",
        messages(0..6),
        own_receipt("$5"),
        fully_read("$2"),
    )
    .await;

    assert_eq!(body_marked(&chat).await, None);
}

#[tokio::test]
async fn the_read_marker_points_past_own_messages_at_the_oldest_unread_one() {
    let mut events = messages(0..2);
    events.push(event(
        "$own",
        ALICE,
        3,
        json!({ "msgtype": "m.text", "body": "mine" }),
    ));
    events.extend(messages(5..6));
    let chat = room_with("past-own", events, json!({}), fully_read("$1")).await;

    assert_eq!(body_marked(&chat).await.as_deref(), Some("message 5"));
}

#[tokio::test]
async fn the_read_marker_stays_on_the_oldest_unread_message_when_a_page_loads_the_marked_one() {
    let chat = Chat::start("page-marker", false).await;
    let extensions = json!({
        "account_data": { "rooms": { ROOM: fully_read("$0") } },
    });
    let rooms = json!({ ROOM: {
        "timeline": messages(1..3),
        "prev_batch": "t1",
        "limited": true,
    }});
    chat.app.sync_response(rooms, extensions).await;
    chat.answer(|line, _| {
        line.contains("from=t1")
            .then(|| Route::ok(json!({ "chunk": messages(0..1), "start": "t1" })))
    });
    let target = chat.open().await;
    chat.until_bodies(&target, &["message 1", "message 2"])
        .await;

    assert!(
        chat.session
            .timelines
            .load_previous(&target, 20)
            .await
            .is_ok()
    );

    chat.until_bodies(&target, &["message 0", "message 1", "message 2"])
        .await;
    let marked = chat.marked(&target);
    assert_eq!(
        marked.map(|message| message["body"].clone()),
        Some(json!("message 1"))
    );
}

mod mentions {
    use super::*;

    fn mentioning_me(mut event: Value) -> Value {
        event["content"]["m.mentions"] = json!({ "user_ids": [ALICE] });
        event
    }

    fn edit_of(mut event: Value, original: &str) -> Value {
        event["content"]["m.relates_to"] = json!({ "rel_type": "m.replace", "event_id": original });
        event["content"]["m.new_content"] = json!({ "msgtype": "m.text", "body": "edited" });
        event
    }

    fn read_up_to(event_id: &str) -> Value {
        json!({ event_id: { "m.read": { ALICE: { "ts": 1 } } } })
    }

    async fn mentions(events: Vec<Value>, name: &str, read: &str) -> Vec<String> {
        let chat = room_with(name, events, read_up_to(read), Vec::new()).await;
        let mentions = chat.session.timelines.unread_mentions(room()).await;
        must(mentions).iter().map(ToString::to_string).collect()
    }

    #[tokio::test]
    async fn lists_the_mentions_after_the_read_receipt_oldest_first() {
        let events = vec![
            mentioning_me(text("$read", "already read, me", 10)),
            text("$receipt", "read up to here", 11),
            mentioning_me(text("$first", "hi me", 12)),
            text("$plain", "hello there", 13),
            mentioning_me(text("$second", "me again", 14)),
        ];
        assert_eq!(
            mentions(events, "mentions", "$receipt").await,
            ["$first", "$second"]
        );
    }

    #[tokio::test]
    async fn leaves_out_thread_replies_and_own_messages() {
        let mut own = mentioning_me(text("$own", "note to me", 12));
        own["sender"] = json!(ALICE);
        let events = vec![
            text("$root", "a thread", 10),
            in_thread(mentioning_me(text("$reply", "me in a thread", 11)), "$root"),
            own,
            mentioning_me(text("$main", "me in the room", 13)),
        ];
        assert_eq!(mentions(events, "own-mentions", "$root").await, ["$main"]);
    }

    #[tokio::test]
    async fn nothing_is_unread_after_reading_the_newest_message() {
        let events = vec![
            mentioning_me(text("$mention", "hi me", 10)),
            text("$newest", "bye", 11),
        ];
        assert!(mentions(events, "no-mentions", "$newest").await.is_empty());
    }

    #[tokio::test]
    async fn an_edit_adding_a_mention_leads_to_the_message_it_changed() {
        let events = vec![
            text("$original", "hello", 10),
            text("$receipt", "read up to here", 11),
            mentioning_me(text("$plain_mention", "hi me", 12)),
            mentioning_me(edit_of(text("$edit", "hello me", 13), "$original")),
            mentioning_me(edit_of(text("$edit_again", "hello me!", 14), "$original")),
            mentioning_me(edit_of(
                text("$edit_mention", "hi me!", 15),
                "$plain_mention",
            )),
        ];
        assert_eq!(
            mentions(events, "edit-mentions", "$receipt").await,
            ["$plain_mention", "$original"]
        );
    }

    #[tokio::test]
    async fn leaves_out_edits_that_could_not_apply() {
        let mut someone_else = edit_of(text("$foreign_edit", "hello me", 13), "$original");
        someone_else["sender"] = json!("@third:localhost");
        let events = vec![
            text("$original", "hello", 10),
            text("$root", "a thread", 11),
            in_thread(text("$in_thread", "in a thread", 12), "$root"),
            mentioning_me(someone_else),
            mentioning_me(edit_of(
                text("$thread_edit", "me in a thread", 14),
                "$in_thread",
            )),
            mentioning_me(edit_of(text("$lost_edit", "hi me", 15), "$not_loaded")),
        ];
        assert!(mentions(events, "bad-edits", "$in_thread").await.is_empty());
    }
}

const READER: &str = "@reader:localhost";

fn said_by_reader(id: &str, body: &str, ts: u64) -> Value {
    event(id, READER, ts, json!({ "msgtype": "m.text", "body": body }))
}

fn readers_of(chat: &Chat, target: &TimelineTarget, event_id: &str) -> Vec<String> {
    chat.shown(target)
        .iter()
        .filter(|message| message["eventId"] == event_id)
        .flat_map(|message| {
            message["readReceipts"]
                .as_array()
                .cloned()
                .unwrap_or_default()
        })
        .filter_map(|receipt| receipt["userId"].as_str().map(str::to_owned))
        .collect()
}

#[tokio::test]
async fn a_message_coming_in_takes_its_senders_receipt_along() {
    let chat = Chat::start("receipt-follows-sender", false).await;
    chat.say(vec![
        text("$1", "one", 1),
        said_by_reader("$2", "two", 2),
        text("$3", "three", 3),
    ])
    .await;
    let target = chat.open().await;
    assert_eq!(readers_of(&chat, &target, "$2"), [READER]);

    chat.say(vec![said_by_reader("$4", "four", 4)]).await;
    chat.until_bodies(&target, &["one", "two", "three", "four"])
        .await;
    assert_eq!(readers_of(&chat, &target, "$4"), [READER]);
    assert!(readers_of(&chat, &target, "$2").is_empty());
}

#[tokio::test]
async fn a_receipt_arriving_with_its_message_shows_on_it() {
    let chat = Chat::start("receipt-with-message", false).await;
    chat.say(vec![text("$1", "one", 1)]).await;
    let target = chat.open().await;

    chat.say_with(
        vec![text("$2", "two", 2)],
        json!({ "$2": { "m.read": { READER: { "ts": 2 } } } }),
        Vec::new(),
    )
    .await;
    chat.until_bodies(&target, &["one", "two"]).await;
    assert_eq!(readers_of(&chat, &target, "$2"), [BOB, READER]);
}

#[tokio::test]
async fn reading_the_whole_room_takes_the_read_marker_out_of_the_open_timeline() {
    let chat = room_with("whole-read", messages(0..6), json!({}), fully_read("$2")).await;
    assert_eq!(body_marked(&chat).await.as_deref(), Some("message 3"));

    must(mark_room_as_read(&chat.account, ROOM).await);

    assert_eq!(body_marked(&chat).await, None);
    assert_eq!(read_receipts(&chat), ["$5"]);
}

#[tokio::test]
async fn a_whole_room_read_the_server_refused_brings_the_read_marker_back() {
    let chat = Chat::start("whole-read-refused", false).await;
    chat.say_with(messages(0..6), json!({}), fully_read("$2"))
        .await;
    chat.answer(|line, _| {
        line.contains("/receipt/").then(|| {
            Route::with_status(
                "500 Internal Server Error",
                json!({ "errcode": "M_UNKNOWN", "error": "nope" }),
            )
        })
    });
    assert_eq!(body_marked(&chat).await.as_deref(), Some("message 3"));

    assert!(mark_room_as_read(&chat.account, ROOM).await.is_err());

    assert_eq!(body_marked(&chat).await.as_deref(), Some("message 3"));
}

#[tokio::test]
async fn a_whole_room_read_going_out_again_takes_the_read_marker_away_for_good() {
    let chat = Chat::start("whole-read-resumed", false).await;
    chat.say_with(messages(0..6), json!({}), fully_read("$2"))
        .await;
    let refusing = Arc::new(AtomicBool::new(true));
    let refuses = refusing.clone();
    chat.answer(move |line, _| {
        line.contains("/receipt/").then(|| {
            if refuses.load(Ordering::SeqCst) {
                Route::with_status(
                    "500 Internal Server Error",
                    json!({ "errcode": "M_UNKNOWN", "error": "nope" }),
                )
            } else {
                Route::ok(json!({}))
            }
        })
    });
    assert!(mark_room_as_read(&chat.account, ROOM).await.is_err());
    assert_eq!(body_marked(&chat).await.as_deref(), Some("message 3"));

    refusing.store(false, Ordering::SeqCst);
    chat.session.reads.retry_failed(true);
    while must(chat.session.rooms.pending_read(room()).await).is_some() {
        tokio::task::yield_now().await;
    }

    assert_eq!(body_marked(&chat).await, None);
}

#[tokio::test]
async fn reading_up_to_the_newest_message_clears_a_leftover_unstable_mark() {
    let mark = json!({ "type": "com.famedly.marked_unread", "content": { "unread": true } });
    let chat = room_with("unstable-mark", messages(0..2), json!({}), vec![mark]).await;
    chat.answer(|line, _| {
        (line.starts_with("PUT") && line.contains("/account_data/")).then(|| Route::ok(json!({})))
    });
    chat.open().await;

    assert!(see(&chat, "$1", true).await.is_ok());

    let cleared = chat.requests_with("/account_data/com.famedly.marked_unread");
    assert_eq!(cleared.len(), 1, "{cleared:?}");
    assert_eq!(cleared[0].1["unread"], false);
}
