//! Read receipts, the read marker and what they make of unread messages.

use super::{Chat, ROOM, event, must, room, text, thread_of};
use crate::crypto::test_server::{ALICE, BOB};
use crate::ops::{mark_room_as_read, set_room_marked_unread};
use crate::runtime::{
    MatrixRuntime,
    testing::{App, SessionEnder},
};
use crate::timelines::{Commit, TimelineTarget};
use meteor_net::testing::Route;
use meteor_store::PendingReadProgressRow;
use ruma::OwnedEventId;
use serde_json::{Value, json};
use std::sync::{
    Arc, Mutex, MutexGuard, PoisonError,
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

async fn see(chat: &Chat, seen: &str, reached_latest: bool) -> crate::error::OpResult<()> {
    chat.session
        .timelines
        .mark_read_up_to(room(), id(seen), reached_latest, true)
        .await
}

async fn see_the_end_without_deleted_messages(
    chat: &Chat,
    seen: &str,
) -> crate::error::OpResult<()> {
    chat.session
        .timelines
        .mark_read_up_to(room(), id(seen), true, false)
        .await
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_marker_that_failed_is_sent_again_with_the_same_event_once_sync_recovers() {
    let chat = room_with("resent", messages(0..4), json!({}), fully_read("$0")).await;
    failing_first_marker(&chat, "503 Service Unavailable");
    let target = chat.open().await;

    assert!(see(&chat, "$2", false).await.is_err());
    assert_eq!(read_receipts(&chat), ["$2"]);

    chat.settled(&target).await;
    chat.session.reads.retry_failed(true);
    until_nothing_waits(&chat).await;

    assert_eq!(read_markers(&chat), ["$2", "$2"]);
    assert_eq!(read_receipts(&chat), ["$2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_marker_the_server_turned_down_is_not_sent_again() {
    let chat = room_with("refused", messages(0..4), json!({}), fully_read("$0")).await;
    failing_first_marker(&chat, "400 Bad Request");
    let target = chat.open().await;
    chat.settled(&target).await;

    assert!(see(&chat, "$2", false).await.is_err());
    assert_eq!(stored_progress(&chat).await, None);
    chat.settled(&target).await;
    chat.session.reads.retry_failed(true);
    until_nothing_waits(&chat).await;

    assert_eq!(read_markers(&chat), ["$2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn leaving_a_room_forgets_what_failed_to_go_out() {
    let chat = room_with("left", messages(0..4), json!({}), fully_read("$0")).await;
    // Refused for good, so only forgetting it ends the wait below.
    answering_with(&chat, Arc::new(Mutex::new(Some("503 Service Unavailable"))));
    let target = chat.open().await;
    chat.settled(&target).await;
    assert!(see(&chat, "$2", false).await.is_err());

    must(chat.session.rooms.mark_left(room()).await);
    chat.session.timelines.committed(Commit {
        left: vec![room().to_owned()],
        ..Commit::default()
    });
    chat.all_taken().await;
    chat.session.reads.retry_failed(true);
    until_nothing_waits(&chat).await;

    assert_eq!(stored_progress(&chat).await, None);
}

/// Answers every receipt and unread mark with `status` while it is set.
fn answering_with(chat: &Chat, status: Arc<Mutex<Option<&'static str>>>) {
    chat.answer(move |line, _| {
        let is_read_progress = line.contains("/receipt/") || line.contains("/account_data/");
        if !is_read_progress {
            return None;
        }
        Some(match *lock(&status) {
            Some(status) => {
                Route::with_status(status, json!({ "errcode": "M_UNKNOWN", "error": "no" }))
            }
            None => Route::ok(json!({})),
        })
    });
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn failing() -> Arc<Mutex<Option<&'static str>>> {
    Arc::new(Mutex::new(Some("503 Service Unavailable")))
}

async fn stored_progress(chat: &Chat) -> Option<PendingReadProgressRow> {
    let store = &chat.session.timelines.inner.store;
    let reading = store.read(|tx| tx.pending_read_progress(room()));
    must(reading.await)
}

async fn until_nothing_waits(chat: &Chat) {
    while !must(chat.session.rooms.rooms_with_pending_reads().await).is_empty() {
        tokio::task::yield_now().await;
    }
}

/// The app again on what it left on disk, with no timeline open.
async fn restarted(chat: Chat) -> Chat {
    let Chat {
        app,
        session,
        account,
    } = chat;
    drop((session, account));
    let (server, dir) = app.stop().await;
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;
    app.heard.until_listed(ROOM).await;
    let account = app.foreground();
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    Chat {
        app,
        account,
        session,
    }
}

/// The first answer of sync is what sends what the last run left.
async fn first_sync_answers(chat: &Chat) {
    chat.say(vec![]).await;
    until_nothing_waits(chat).await;
}

fn unread_marks_written(chat: &Chat) -> Vec<bool> {
    chat.requests_with("/account_data/m.marked_unread")
        .iter()
        .filter_map(|(_, body)| body["unread"].as_bool())
        .collect()
}

fn marked_unread() -> Value {
    json!({ "type": "m.marked_unread", "content": { "unread": true } })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_failed_to_go_out_does_after_a_restart() {
    let chat = room_with("restart-all", messages(0..4), json!({}), fully_read("$0")).await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$2", false).await.is_err());
    let left = stored_progress(&chat).await;
    assert_eq!(
        left.as_ref().and_then(|row| row.fully_read.as_deref()),
        Some(&*id("$2"))
    );
    assert_eq!(
        left.as_ref().and_then(|row| row.read.as_deref()),
        Some(&*id("$2"))
    );
    let attempts = read_receipts(&chat).len();

    let chat = restarted(chat).await;
    *lock(&status) = None;
    first_sync_answers(&chat).await;

    assert_eq!(stored_progress(&chat).await, None);
    assert_eq!(read_markers(&chat).last().map(String::as_str), Some("$2"));
    assert_eq!(read_receipts(&chat).len(), attempts + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_marker_another_device_moved_past_stays_where_it_went() {
    let chat = room_with(
        "restart-passed",
        messages(0..4),
        json!({}),
        fully_read("$0"),
    )
    .await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$1", false).await.is_err());
    let attempts = read_markers(&chat).len();

    let chat = restarted(chat).await;
    *lock(&status) = None;
    chat.say_with(vec![], own_receipt("$3"), fully_read("$3"))
        .await;
    until_nothing_waits(&chat).await;

    assert_eq!(read_markers(&chat).len(), attempts);
    assert_eq!(read_receipts(&chat).len(), attempts);
    assert_eq!(stored_progress(&chat).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_marker_the_server_already_has_does_not_go_out_again() {
    let chat = room_with(
        "restart-echoed",
        messages(0..4),
        json!({}),
        fully_read("$0"),
    )
    .await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$2", false).await.is_err());
    let attempts = read_markers(&chat).len();

    let chat = restarted(chat).await;
    *lock(&status) = None;
    chat.say_with(vec![], own_receipt("$2"), fully_read("$2"))
        .await;
    until_nothing_waits(&chat).await;

    assert_eq!(read_markers(&chat).len(), attempts);
    assert_eq!(stored_progress(&chat).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_marker_no_event_stored_places_is_left_to_the_server() {
    let chat = room_with(
        "restart-unplaced",
        messages(0..4),
        json!({}),
        fully_read("$0"),
    )
    .await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$2", false).await.is_err());

    let chat = restarted(chat).await;
    *lock(&status) = None;
    chat.say_with(vec![], json!({}), fully_read("$elsewhere"))
        .await;
    until_nothing_waits(&chat).await;

    assert_eq!(read_markers(&chat).last().map(String::as_str), Some("$2"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_of_the_whole_room_another_device_moved_past_stays_unsaid() {
    let chat = room_with("restart-room-read", messages(0..3), json!({}), vec![]).await;
    let status = failing();
    answering_with(&chat, status.clone());
    let read = mark_room_as_read(&chat.account, ROOM).await;
    assert!(read.is_err());
    let attempts = read_receipts(&chat).len();

    let chat = restarted(chat).await;
    *lock(&status) = None;
    chat.say_with(messages(3..5), own_receipt("$4"), vec![])
        .await;
    until_nothing_waits(&chat).await;

    assert_eq!(read_receipts(&chat).len(), attempts);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_restart_sends_again_only_what_had_not_gone_out() {
    let chat = room_with("restart-part", messages(0..4), json!({}), fully_read("$0")).await;
    failing_first_marker(&chat, "503 Service Unavailable");
    chat.open().await;
    assert!(see(&chat, "$2", false).await.is_err());
    let left = stored_progress(&chat).await;
    assert_eq!(left.and_then(|row| row.read), None);

    let chat = restarted(chat).await;
    first_sync_answers(&chat).await;

    // A retry of the last run may have got its marker to the server without
    // living to remember that, so the marker can go once more.
    let markers = read_markers(&chat);
    assert!(markers.len() >= 2, "{markers:?}");
    assert!(markers.iter().all(|marker| marker == "$2"), "{markers:?}");
    assert_eq!(read_receipts(&chat), ["$2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refusal_after_a_restart_ends_the_retries() {
    let chat = room_with(
        "restart-refused",
        messages(0..4),
        json!({}),
        fully_read("$0"),
    )
    .await;
    let status = failing();
    answering_with(&chat, status.clone());
    assert!(see(&chat, "$2", false).await.is_err());

    let chat = restarted(chat).await;
    *lock(&status) = Some("400 Bad Request");
    first_sync_answers(&chat).await;

    assert_eq!(stored_progress(&chat).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_read_before_a_restart_is_pulled_back_by_what_is_seen_after_it() {
    let chat = room_with("restart-back", messages(0..4), json!({}), fully_read("$0")).await;
    let status = failing();
    answering_with(&chat, status.clone());
    assert!(see(&chat, "$2", false).await.is_err());

    let chat = restarted(chat).await;
    assert!(see(&chat, "$1", false).await.is_err());

    let left = stored_progress(&chat).await;
    assert_eq!(left.and_then(|row| row.fully_read), Some(id("$2")));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_read_to_its_end_before_a_restart_settles_without_a_timeline() {
    let data = vec![marked_unread()];
    let chat = room_with("restart-settle", messages(0..4), json!({}), data).await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$3", true).await.is_err());
    assert_eq!(unread_marks_written(&chat), Vec::<bool>::new());

    let chat = restarted(chat).await;
    *lock(&status) = None;
    first_sync_answers(&chat).await;

    assert_eq!(unread_marks_written(&chat), [false]);
    let position = must(chat.session.rooms.read_position(room().to_owned()).await);
    assert_eq!(position.local_read_echo, Some(id("$3")));
}

/// Adds to the last message, which stays the newest one the room shows.
fn additions_to(target: &str) -> Vec<Value> {
    let mut reaction = text("$reaction", "", 100);
    reaction["type"] = json!("m.reaction");
    reaction["content"] = json!({
        "m.relates_to": { "rel_type": "m.annotation", "event_id": target, "key": "👍" },
    });
    let mut edit = text("$edit", "* edited", 101);
    edit["content"]["m.new_content"] = json!({ "msgtype": "m.text", "body": "edited" });
    edit["content"]["m.relates_to"] = json!({ "rel_type": "m.replace", "event_id": target });
    vec![reaction, edit]
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_and_an_edit_after_the_last_message_leave_it_the_newest() {
    let mut events = messages(0..4);
    events.extend(additions_to("$3"));
    let data = vec![marked_unread()];
    let chat = room_with("restart-tail", events, json!({}), data).await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$3", true).await.is_err());

    let chat = restarted(chat).await;
    *lock(&status) = None;
    first_sync_answers(&chat).await;

    assert_eq!(unread_marks_written(&chat), [false]);
    let position = must(chat.session.rooms.read_position(room().to_owned()).await);
    assert_eq!(position.local_read_echo, Some(id("$edit")));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_settles_with_only_a_thread_open() {
    let data = vec![marked_unread()];
    let chat = room_with("thread-settle", messages(0..4), json!({}), data).await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$3", true).await.is_err());

    let chat = restarted(chat).await;
    chat.open_target(&thread_of("$0")).await;
    *lock(&status) = None;
    first_sync_answers(&chat).await;

    assert_eq!(unread_marks_written(&chat), [false]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_in_a_thread_leaves_the_last_message_the_newest() {
    let mut events = messages(0..4);
    let mut reply = text("$reply", "in a thread", 100);
    reply["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": "$0" });
    events.push(reply);
    let data = vec![marked_unread()];
    let chat = room_with("restart-thread-tail", events, json!({}), data).await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$3", true).await.is_err());

    let chat = restarted(chat).await;
    *lock(&status) = None;
    first_sync_answers(&chat).await;

    assert_eq!(unread_marks_written(&chat), [false]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_that_came_during_the_restart_stays_unread() {
    let data = vec![marked_unread()];
    let chat = room_with("restart-newer", messages(0..4), json!({}), data).await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$3", true).await.is_err());

    let chat = restarted(chat).await;
    *lock(&status) = None;
    chat.say(messages(4..5)).await;
    until_nothing_waits(&chat).await;

    assert_eq!(unread_marks_written(&chat), Vec::<bool>::new());
    assert_eq!(stored_progress(&chat).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn marking_a_room_unread_outlasts_the_read_that_waits() {
    let chat = room_with("mark-kept", messages(0..4), json!({}), vec![]).await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$3", true).await.is_err());
    *lock(&status) = None;

    must(set_room_marked_unread(&chat.account, ROOM, true).await);
    assert_eq!(
        stored_progress(&chat).await.and_then(|row| row.settles_at),
        None
    );
    chat.session.reads.retry_failed(true);
    until_nothing_waits(&chat).await;

    assert_eq!(unread_marks_written(&chat), [true]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_receipt_going_out_after_a_restart_keeps_to_the_setting_of_that_moment() {
    let chat = room_with(
        "restart-private",
        messages(0..4),
        json!({}),
        fully_read("$0"),
    )
    .await;
    let status = failing();
    answering_with(&chat, status.clone());
    assert!(see(&chat, "$2", false).await.is_err());
    let attempts = read_receipts(&chat).len();

    let chat = restarted(chat).await;
    chat.account.settings().set_send_read_receipts(false);
    *lock(&status) = None;
    first_sync_answers(&chat).await;

    assert_eq!(read_receipts(&chat).len(), attempts);
    assert_eq!(receipts(&chat, "m.read.private"), ["$2"]);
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_marker_on_an_in_thread_reply_points_at_the_next_message_of_the_room() {
    let mut events = messages(0..2);
    events.push(in_thread(text("$t", "in thread", 3), "$1"));
    let mut later = messages(2..3);
    later[0]["origin_server_ts"] = json!(20);
    events.extend(later);
    let chat = room_with("on-thread", events, json!({}), fully_read("$t")).await;

    assert_eq!(body_marked(&chat).await.as_deref(), Some("message 2"));
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

    #[tokio::test(crate = "crate::testing::scoped")]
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

    #[tokio::test(crate = "crate::testing::scoped")]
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

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn nothing_is_unread_after_reading_the_newest_message() {
        let events = vec![
            mentioning_me(text("$mention", "hi me", 10)),
            text("$newest", "bye", 11),
        ];
        assert!(mentions(events, "no-mentions", "$newest").await.is_empty());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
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

    #[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn reading_the_whole_room_takes_the_read_marker_out_of_the_open_timeline() {
    let chat = room_with("whole-read", messages(0..6), json!({}), fully_read("$2")).await;
    assert_eq!(body_marked(&chat).await.as_deref(), Some("message 3"));

    must(mark_room_as_read(&chat.account, ROOM).await);

    assert_eq!(body_marked(&chat).await, None);
    assert_eq!(read_receipts(&chat), ["$5"]);
}

/// The marker with no retry moving it: the sync of the setup may have asked
/// for one, and it runs at any time.
async fn settled_body_marked(chat: &Chat) -> Option<String> {
    let turn = chat.session.reads.turns.of(room());
    let _no_retry_under_way = turn.lock().await;
    body_marked(chat).await
}

#[tokio::test(crate = "crate::testing::scoped")]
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

    assert_eq!(
        settled_body_marked(&chat).await.as_deref(),
        Some("message 3")
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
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
    assert_eq!(
        settled_body_marked(&chat).await.as_deref(),
        Some("message 3")
    );

    refusing.store(false, Ordering::SeqCst);
    chat.session.reads.retry_failed(true);
    while must(chat.session.rooms.pending_read(room()).await).is_some() {
        tokio::task::yield_now().await;
    }

    assert_eq!(body_marked(&chat).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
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

const CALL_MEMBER: &str = "org.matrix.msc3401.call.member";

fn bobs_call_membership(id: &str, ts: u64, content: Value) -> Value {
    let mut membership = event(id, BOB, ts, content);
    membership["type"] = json!(CALL_MEMBER);
    membership["state_key"] = json!(format!("_{BOB}_BOBDEV_m.call"));
    membership
}

/// Bob calling Alice and hanging up, as Element Call writes it: his
/// membership, the notification ringing her, and his leaving.
fn a_call_come_and_gone(ts: u64) -> Vec<Value> {
    let joined = bobs_call_membership(
        "$joined",
        ts,
        json!({
            "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "BOBDEV",
            "membershipID": format!("{BOB}:BOBDEV"), "expires": 14_400_000, "created_ts": ts,
            "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
            "foci_preferred": [{ "type": "livekit", "livekit_service_url": "http://sfu.localhost" }],
        }),
    );
    let mut ring = event(
        "$ring",
        BOB,
        ts + 1,
        json!({
            "slot_id": "m.call#ROOM",
            "m.mentions": { "user_ids": [ALICE], "room": true },
            "notification_type": "ring",
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$joined" },
            "sender_ts": ts + 1,
            "lifetime": 30_000,
            "m.call.intent": "audio",
        }),
    );
    ring["type"] = json!("org.matrix.msc4075.rtc.notification");
    let left = bobs_call_membership("$left", ts + 2, json!({}));
    vec![joined, ring, left]
}

/// A call of the kind from before MatrixRTC, rung and hung up.
fn a_legacy_call_come_and_gone(ts: u64) -> Vec<Value> {
    let mut invite = event(
        "$invite",
        BOB,
        ts,
        json!({
            "call_id": "c1", "party_id": "p1", "version": "1", "lifetime": 60_000,
            "offer": { "type": "offer", "sdp": "v=0" },
        }),
    );
    invite["type"] = json!("m.call.invite");
    let mut hangup = event(
        "$hangup",
        BOB,
        ts + 1,
        json!({ "call_id": "c1", "party_id": "p1", "version": "1", "reason": "user_hangup" }),
    );
    hangup["type"] = json!("m.call.hangup");
    vec![invite, hangup]
}

async fn unread(chat: &Chat) -> (u64, u64, u64) {
    let state = must(chat.session.rooms.unread_state(room().to_owned()).await);
    let state = state.unwrap_or_default();
    (
        state.unread_messages,
        state.notification_count,
        state.highlight_count,
    )
}

/// What the user sees last in the open room, as the page reports it.
fn newest_shown(chat: &Chat, target: &TimelineTarget) -> String {
    let shown = chat.shown(target);
    let newest = shown.last().and_then(|message| message["eventId"].as_str());
    newest.unwrap_or_default().to_owned()
}

async fn reading_to_the_end_leaves_nothing_unread(name: &str, call: Vec<Value>, private: bool) {
    let mut events = messages(0..2);
    events.extend(call);
    let chat = room_with(name, events, json!({}), vec![]).await;
    if private {
        chat.account.settings().set_send_read_receipts(false);
    }
    assert_ne!(unread(&chat).await, (0, 0, 0));
    let target = chat.open().await;

    let seen = newest_shown(&chat, &target);
    assert!(see(&chat, &seen, true).await.is_ok());
    assert_eq!(unread(&chat).await, (0, 0, 0), "after reading up to {seen}");

    let receipt_type = if private { "m.read.private" } else { "m.read" };
    let sent = receipts(&chat, receipt_type);
    let Some(sent) = sent.last() else {
        panic!("no receipt went out");
    };
    let echoed =
        json!({ sent.as_str(): { receipt_type: { ALICE: { "ts": 1, "thread_id": "main" } } } });
    chat.say_with(vec![], echoed, vec![]).await;
    assert_eq!(
        unread(&chat).await,
        (0, 0, 0),
        "after the receipt for {sent}"
    );

    let chat = restarted(chat).await;
    first_sync_answers(&chat).await;
    assert_eq!(unread(&chat).await, (0, 0, 0), "after a restart");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_read_to_its_end_leaves_nothing_unread() {
    reading_to_the_end_leaves_nothing_unread("call-read", a_call_come_and_gone(10), false).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_read_to_its_end_with_private_receipts_leaves_nothing_unread() {
    reading_to_the_end_leaves_nothing_unread("call-read-private", a_call_come_and_gone(10), true)
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_legacy_call_read_to_its_end_leaves_nothing_unread() {
    let call = a_legacy_call_come_and_gone(10);
    reading_to_the_end_leaves_nothing_unread("legacy-call-read", call, false).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_a_call_adds_while_its_room_is_read_goes_with_seeing_it_again() {
    let mut events = messages(0..2);
    let mut call = a_call_come_and_gone(10);
    let later = call.split_off(1);
    events.extend(call);
    let chat = room_with("call-goes-on", events, json!({}), vec![]).await;
    let target = chat.open().await;
    assert!(see(&chat, "$joined", true).await.is_ok());
    assert_eq!(unread(&chat).await, (0, 0, 0));

    chat.say(later).await;
    chat.all_taken().await;
    assert_eq!(unread(&chat).await, (0, 1, 0));
    assert_eq!(newest_shown(&chat, &target), "$joined");

    assert!(see(&chat, "$joined", true).await.is_ok());
    assert_eq!(unread(&chat).await, (0, 0, 0));
    assert_eq!(read_receipts(&chat), ["$joined", "$left"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_read_to_its_end_before_a_restart_settles_without_a_timeline() {
    let mut events = messages(0..2);
    events.extend(a_call_come_and_gone(10));
    let chat = room_with("call-restart-settle", events, json!({}), vec![]).await;
    let status = failing();
    answering_with(&chat, status.clone());
    chat.open().await;
    assert!(see(&chat, "$joined", true).await.is_err());

    let chat = restarted(chat).await;
    *lock(&status) = None;
    first_sync_answers(&chat).await;

    assert_eq!(
        read_receipts(&chat).last().map(String::as_str),
        Some("$left")
    );
    let position = must(chat.session.rooms.read_position(room().to_owned()).await);
    assert_eq!(position.local_read_echo, Some(id("$left")));
    assert_eq!(unread(&chat).await, (0, 0, 0));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_after_a_call_stays_unread_when_the_call_was_seen() {
    let mut events = messages(0..2);
    events.extend(a_call_come_and_gone(10));
    events.push(text("$after", "are you there?", 20));
    let chat = room_with("call-then-message", events, json!({}), vec![]).await;
    chat.open().await;

    assert!(see(&chat, "$joined", true).await.is_ok());

    assert_eq!(read_receipts(&chat), ["$joined"]);
    let position = must(chat.session.rooms.read_position(room().to_owned()).await);
    assert_eq!(position.local_read_echo, None);
}

fn deletion_of(target: &str, ts: u64) -> Value {
    let mut deletion = event("$deletion", BOB, ts, json!({ "redacts": target }));
    deletion["type"] = json!("m.room.redaction");
    deletion["redacts"] = json!(target);
    deletion
}

/// A message, a deleted one after it, and then a call that shows nothing.
fn a_deleted_message_before_a_legacy_call() -> Vec<Value> {
    let mut events = messages(0..2);
    events.push(deletion_of("$1", 5));
    events.extend(a_legacy_call_come_and_gone(10));
    events
}

async fn reading_past_a_hidden_deleted_message_leaves_nothing_unread(name: &str, private: bool) {
    let chat = room_with(
        name,
        a_deleted_message_before_a_legacy_call(),
        json!({}),
        vec![],
    )
    .await;
    if private {
        chat.account.settings().set_send_read_receipts(false);
    }
    assert_ne!(unread(&chat).await, (0, 0, 0));
    let target = chat.open().await;
    assert_eq!(newest_shown(&chat, &target), "$1");

    assert!(
        see_the_end_without_deleted_messages(&chat, "$0")
            .await
            .is_ok()
    );
    assert_eq!(unread(&chat).await, (0, 0, 0), "after reading");

    let receipt_type = if private { "m.read.private" } else { "m.read" };
    assert_eq!(receipts(&chat, receipt_type), ["$hangup"]);
    let echoed =
        json!({ "$hangup": { receipt_type: { ALICE: { "ts": 1, "thread_id": "main" } } } });
    chat.say_with(vec![], echoed, vec![]).await;
    assert_eq!(unread(&chat).await, (0, 0, 0), "after the receipt");

    let chat = restarted(chat).await;
    first_sync_answers(&chat).await;
    assert_eq!(unread(&chat).await, (0, 0, 0), "after a restart");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_after_a_hidden_deleted_message_is_read_from_the_message_before() {
    reading_past_a_hidden_deleted_message_leaves_nothing_unread("deleted-then-call", false).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_after_a_hidden_deleted_message_is_read_with_private_receipts() {
    reading_past_a_hidden_deleted_message_leaves_nothing_unread("deleted-then-call-private", true)
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_deleted_message_that_shows_is_not_read_from_the_message_before() {
    let events = a_deleted_message_before_a_legacy_call();
    let chat = room_with("deleted-shown-then-call", events, json!({}), vec![]).await;
    chat.open().await;

    assert!(see(&chat, "$0", true).await.is_ok());

    assert_eq!(read_receipts(&chat), ["$0"]);
    assert_ne!(unread(&chat).await, (0, 0, 0));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_after_a_hidden_deleted_one_stays_unread() {
    let mut events = a_deleted_message_before_a_legacy_call();
    events.push(text("$after", "are you there?", 20));
    let chat = room_with("deleted-then-message", events, json!({}), vec![]).await;
    chat.open().await;

    assert!(
        see_the_end_without_deleted_messages(&chat, "$0")
            .await
            .is_ok()
    );

    assert_eq!(read_receipts(&chat), ["$0"]);
    let position = must(chat.session.rooms.read_position(room().to_owned()).await);
    assert_eq!(position.local_read_echo, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_arriving_after_a_hidden_deleted_one_was_read_past_stays_unread() {
    let events = a_deleted_message_before_a_legacy_call();
    let chat = room_with("deleted-read-then-message", events, json!({}), vec![]).await;
    chat.open().await;
    assert!(
        see_the_end_without_deleted_messages(&chat, "$0")
            .await
            .is_ok()
    );
    assert_eq!(unread(&chat).await, (0, 0, 0));

    chat.say(vec![text("$after", "are you there?", 20)]).await;
    chat.all_taken().await;

    assert_eq!(unread(&chat).await.0, 1);
    assert_eq!(read_receipts(&chat), ["$hangup"]);
}
