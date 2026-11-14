use super::*;
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room};
use meteor_dto::ErrorCode;
use meteor_net::testing::{HeldAnswers, Route};
use meteor_store::PendingReadRow;
use serde_json::{Value, json};
use std::sync::{
    Mutex as StdMutex,
    atomic::{AtomicUsize, Ordering as Atomic},
};
use tokio::sync::Semaphore;

const ROOM: &str = "!room:localhost";
const BOB: &str = "@bob:localhost";

fn message(id: &str, sender: &str, relates_to: Option<Value>) -> Value {
    let mut content = json!({ "msgtype": "m.text", "body": id });
    if let Some(relation) = relates_to {
        content["m.relates_to"] = relation;
    }
    json!({
        "type": "m.room.message",
        "sender": sender,
        "event_id": id,
        "origin_server_ts": 10,
        "content": content,
    })
}

async fn room_with(test: &str, timeline: Vec<Value>) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let members = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    app.sync_rooms(json!({ ROOM: new_room(members, false) }))
        .await;
    more_messages(&app, timeline).await;
    (app, account)
}

async fn more_messages(app: &App, timeline: Vec<Value>) {
    app.sync_rooms(json!({ ROOM: { "timeline": timeline } }))
        .await;
}

fn room_id() -> OwnedRoomId {
    match RoomId::parse(ROOM) {
        Ok(room) => room,
        Err(error) => panic!("{error}"),
    }
}

fn session_of_test(account: &Account) -> Arc<Session> {
    match account.session() {
        Some(session) => session,
        None => panic!("the account has no session"),
    }
}

async fn echo_of(account: &Account) -> Option<OwnedEventId> {
    let position = session_of_test(account)
        .rooms
        .read_position(room_id())
        .await;
    match position {
        Ok(position) => position.local_read_echo,
        Err(error) => panic!("{error}"),
    }
}

async fn waiting_read(account: &Account) -> Option<PendingReadRow> {
    let read = session_of_test(account)
        .rooms
        .pending_read(&room_id())
        .await;
    match read {
        Ok(read) => read,
        Err(error) => panic!("{error}"),
    }
}

async fn until_nothing_waits(account: &Account) {
    while waiting_read(account).await.is_some() {
        tokio::task::yield_now().await;
    }
}

fn unread_of(account: &Account) -> Option<u64> {
    let rooms = session_of_test(account).rooms.snapshot();
    let row = rooms.rows.iter().find(|row| row.room_id.as_str() == ROOM)?;
    let summary: Value = serde_json::from_slice(&row.encoded).ok()?;
    summary["unreadCount"].as_u64()
}

fn receipts(app: &App) -> Vec<(String, Value)> {
    let state = app.server.state();
    let receipts = state.requests.iter();
    let receipts = receipts.filter(|(line, _)| line.contains("/receipt/"));
    receipts.cloned().collect()
}

fn refuse_receipt(app: &App) {
    let body = json!({ "errcode": "M_UNKNOWN", "error": "nope" });
    let route = Route::with_status("500 Internal Server Error", body);
    app.server.state().failures.push(("/receipt/", route));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn reading_sends_a_receipt_for_the_newest_event_of_the_main_timeline() {
    let threaded = json!({ "rel_type": "m.thread", "event_id": "$first" });
    let (app, account) = room_with(
        "reading_sends_a_receipt_for_the_newest_event_of_the_main_timeline",
        vec![
            message("$first", BOB, None),
            message("$reply", BOB, Some(threaded)),
        ],
    )
    .await;

    let read = mark_room_as_read(&account, ROOM).await;

    assert_eq!(read, Ok(()));
    let sent = receipts(&app);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].0.contains("/receipt/m.read/"), "{}", sent[0].0);
    assert!(sent[0].0.contains("$first") || sent[0].0.contains("%24first"));
    assert_eq!(sent[0].1["thread_id"], "main");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn private_receipts_are_sent_when_the_user_says_so() {
    let (app, account) = room_with(
        "private_receipts_are_sent_when_the_user_says_so",
        vec![message("$first", BOB, None)],
    )
    .await;
    account.settings().set_send_read_receipts(false);

    let read = mark_room_as_read(&account, ROOM).await;

    assert_eq!(read, Ok(()));
    assert!(receipts(&app)[0].0.contains("/receipt/m.read.private/"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_the_user_sent_needs_no_receipt() {
    let (app, account) = room_with(
        "an_event_the_user_sent_needs_no_receipt",
        vec![message("$mine", ALICE, None)],
    )
    .await;

    let read = mark_room_as_read(&account, ROOM).await;

    assert_eq!(read, Ok(()));
    assert!(receipts(&app).is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn reading_counts_at_once_and_a_refused_receipt_gives_the_messages_back() {
    let (app, account) = room_with(
        "reading_counts_at_once_and_a_refused_receipt_gives_the_messages_back",
        vec![message("$first", BOB, None)],
    )
    .await;
    assert_eq!(unread_of(&account), Some(1));
    // For good: the sync of the setup may ask for a retry, which would get
    // through a single refusal.
    let refusal = Route::with_status(
        "500 Internal Server Error",
        json!({ "errcode": "M_UNKNOWN", "error": "nope" }),
    );
    let outage = ("/receipt/".to_owned(), refusal);
    app.server.state().outages.push(outage);
    let held = app.server.requests.hold("/receipt/");

    let reading = {
        let account = account.clone();
        tokio::spawn(async move { mark_room_as_read(&account, ROOM).await })
    };
    held.until_arrived().await;
    assert_eq!(unread_of(&account), Some(0), "reading counts at once");
    held.release();
    let read = match reading.await {
        Ok(read) => read,
        Err(error) => panic!("{error}"),
    };

    assert_eq!(read.map_err(|error| error.code), Err(ErrorCode::Server));
    // Such a retry sets the echo while it runs.
    let turn = session_of_test(&account).reads.turns.of(&room_id());
    let _no_retry_under_way = turn.lock().await;
    assert_eq!(echo_of(&account).await, None);
    assert_eq!(unread_of(&account), Some(1));
}

/// Turns are what keep the older failure off the newer echo, so this holds
/// the first request until the second one is waiting behind it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_failure_does_not_clear_the_echo_of_a_newer_read() {
    let (app, account) = room_with(
        "an_older_failure_does_not_clear_the_echo_of_a_newer_read",
        vec![message("$first", BOB, None)],
    )
    .await;
    let held = app.server.requests.hold("/receipt/");
    refuse_receipt(&app);
    let older = {
        let account = account.clone();
        tokio::spawn(async move { mark_room_as_read(&account, ROOM).await })
    };
    held.until_arrived().await;
    more_messages(&app, vec![message("$second", BOB, None)]).await;
    let newer = {
        let account = account.clone();
        tokio::spawn(async move { mark_room_as_read(&account, ROOM).await })
    };
    let turn = session_of_test(&account).reads.turns.of(&room_id());
    let older_newer_and_this_one = 3;
    while Arc::strong_count(&turn) < older_newer_and_this_one {
        tokio::task::yield_now().await;
    }

    held.release();
    let (older, newer) = match tokio::try_join!(older, newer) {
        Ok(results) => results,
        Err(error) => panic!("{error}"),
    };

    assert!(older.is_err());
    assert_eq!(newer, Ok(()));
    let echo = echo_of(&account).await.map(|event| event.to_string());
    assert_eq!(echo.as_deref(), Some("$second"));
    assert_eq!(unread_of(&account), Some(0));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_receipt_keeps_the_echo_that_stood_before_it() {
    let (app, account) = room_with(
        "a_failed_receipt_keeps_the_echo_that_stood_before_it",
        vec![message("$first", BOB, None)],
    )
    .await;
    assert_eq!(mark_room_as_read(&account, ROOM).await, Ok(()));
    more_messages(&app, vec![message("$second", BOB, None)]).await;
    refuse_receipt(&app);

    let read = mark_room_as_read(&account, ROOM).await;

    assert!(read.is_err());
    let echo = echo_of(&account).await.map(|event| event.to_string());
    assert_eq!(echo.as_deref(), Some("$first"));
    assert_eq!(unread_of(&account), Some(1));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_receipt_goes_out_again_when_sync_recovers() {
    let (app, account) = room_with(
        "a_failed_receipt_goes_out_again_when_sync_recovers",
        vec![message("$first", BOB, None)],
    )
    .await;
    refuse_receipt(&app);
    assert!(mark_room_as_read(&account, ROOM).await.is_err());

    session_of_test(&account).reads.retry_failed(true);
    until_nothing_waits(&account).await;

    assert_eq!(receipts(&app).len(), 2);
    assert_eq!(unread_of(&account), Some(0));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_resent_receipt_names_what_was_read_not_what_came_since() {
    let (app, account) = room_with(
        "a_resent_receipt_names_what_was_read_not_what_came_since",
        vec![message("$first", BOB, None)],
    )
    .await;
    refuse_receipt(&app);
    assert!(mark_room_as_read(&account, ROOM).await.is_err());
    more_messages(&app, vec![message("$second", BOB, None)]).await;

    session_of_test(&account).reads.retry_failed(true);
    until_nothing_waits(&account).await;

    let sent = receipts(&app);
    assert!(sent[1].0.contains("first"), "{sent:?}");
    assert_eq!(unread_of(&account), Some(1));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_resent_receipt_keeps_the_type_it_was_read_with() {
    let (app, account) = room_with(
        "a_resent_receipt_keeps_the_type_it_was_read_with",
        vec![message("$first", BOB, None)],
    )
    .await;
    let session = session_of_test(&account);
    let read = session
        .rooms
        .begin_read(&room_id(), "m.read.private".to_owned())
        .await;
    assert!(matches!(read, Ok(Some(_))), "{read:?}");

    assert_eq!(resume_read(&session, &room_id()).await, Ok(()));

    let sent = receipts(&app);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].0.contains("/receipt/m.read.private/"), "{sent:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_read_clears_the_mark_once_it_gets_through() {
    let (app, account) = room_with(
        "a_failed_read_clears_the_mark_once_it_gets_through",
        vec![message("$first", BOB, None)],
    )
    .await;
    assert_eq!(set_room_marked_unread(&account, ROOM, true).await, Ok(()));
    refuse_receipt(&app);
    assert!(mark_room_as_read(&account, ROOM).await.is_err());

    session_of_test(&account).reads.retry_failed(true);
    until_nothing_waits(&account).await;

    let stored = session_of_test(&account).rooms.stored_mark(room_id()).await;
    assert!(stored.is_ok_and(|mark| !mark.marked));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mark_set_after_a_failed_read_stays() {
    let (app, account) = room_with(
        "a_mark_set_after_a_failed_read_stays",
        vec![message("$first", BOB, None)],
    )
    .await;
    assert_eq!(set_room_marked_unread(&account, ROOM, true).await, Ok(()));
    refuse_receipt(&app);
    assert!(mark_room_as_read(&account, ROOM).await.is_err());

    assert_eq!(set_room_marked_unread(&account, ROOM, true).await, Ok(()));
    session_of_test(&account).reads.retry_failed(true);
    until_nothing_waits(&account).await;

    let stored = session_of_test(&account).rooms.stored_mark(room_id()).await;
    assert!(stored.is_ok_and(|mark| mark.marked));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mark_set_while_a_failed_read_goes_out_again_stays() {
    let (app, account) = room_with(
        "a_mark_set_while_a_failed_read_goes_out_again_stays",
        vec![message("$first", BOB, None)],
    )
    .await;
    assert_eq!(set_room_marked_unread(&account, ROOM, true).await, Ok(()));
    let retry = HeldAnswers::default();
    let held = retry.clone();
    let mut refused = false;
    app.server.state().rooms_api = Some(Box::new(move |line, _| {
        if !line.contains("/receipt/") {
            return None;
        }
        let first = !std::mem::replace(&mut refused, true);
        let body = json!({ "errcode": "M_UNKNOWN", "error": "nope" });
        Some(match first {
            true => Route::with_status("500 Internal Server Error", body),
            false => Route::ok(json!({})).held_by(&held),
        })
    }));
    assert!(mark_room_as_read(&account, ROOM).await.is_err());

    session_of_test(&account).reads.retry_failed(true);
    retry.until_arrived().await;
    let marking = set_room_marked_unread(&account, ROOM, true);
    tokio::pin!(marking);
    let early = tokio::time::timeout(Duration::from_millis(100), &mut marking);
    assert!(early.await.is_err(), "the mark did not wait for the read");
    retry.release();
    assert_eq!(marking.await, Ok(()));
    until_nothing_waits(&account).await;

    let stored = session_of_test(&account).rooms.stored_mark(room_id()).await;
    assert!(stored.is_ok_and(|mark| mark.marked));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_left_since_is_not_sent_a_receipt() {
    let (app, account) = room_with(
        "a_room_left_since_is_not_sent_a_receipt",
        vec![message("$first", BOB, None)],
    )
    .await;
    refuse_receipt(&app);
    assert!(mark_room_as_read(&account, ROOM).await.is_err());
    let session = session_of_test(&account);
    let left = session.rooms.mark_left(&room_id()).await;
    assert!(left.is_ok());

    let rooms = waiting_rooms(&session).await;

    assert!(rooms.is_empty());
    assert_eq!(waiting_read(&account).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn marking_shows_at_once_and_reading_clears_it() {
    let (app, account) = room_with(
        "marking_shows_at_once_and_reading_clears_it",
        vec![message("$first", BOB, None)],
    )
    .await;
    let session = session_of_test(&account);

    let marked = set_room_marked_unread(&account, ROOM, true).await;

    assert_eq!(marked, Ok(()));
    let stored = session.rooms.stored_mark(room_id()).await;
    assert!(stored.is_ok_and(|mark| mark.marked));

    assert_eq!(mark_room_as_read(&account, ROOM).await, Ok(()));

    let stored = session.rooms.stored_mark(room_id()).await;
    assert!(stored.is_ok_and(|mark| !mark.marked));
    let state = app.server.state();
    let writes = state.requests.iter();
    let flags: Vec<&Value> = writes
        .filter(|(line, _)| line.contains("/account_data/m.marked_unread"))
        .map(|(_, body)| body)
        .collect();
    assert_eq!(flags, [&json!({"unread": true}), &json!({"unread": false})]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn reading_an_unmarked_room_writes_no_mark() {
    let (app, account) = room_with(
        "reading_an_unmarked_room_writes_no_mark",
        vec![message("$first", BOB, None)],
    )
    .await;

    assert_eq!(mark_room_as_read(&account, ROOM).await, Ok(()));

    let state = app.server.state();
    assert!(
        !state
            .requests
            .iter()
            .any(|(line, _)| line.starts_with("PUT") && line.contains("/account_data/"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_mark_is_retried_though_the_receipt_got_through() {
    let (app, account) = room_with(
        "a_failed_mark_is_retried_though_the_receipt_got_through",
        vec![message("$first", BOB, None)],
    )
    .await;
    assert_eq!(set_room_marked_unread(&account, ROOM, true).await, Ok(()));
    let body = json!({ "errcode": "M_UNKNOWN", "error": "nope" });
    let route = Route::with_status("500 Internal Server Error", body);
    app.server
        .state()
        .failures
        .push(("/account_data/m.marked_unread", route));

    let read = mark_room_as_read(&account, ROOM).await;

    assert!(read.is_err());
    let echo = echo_of(&account).await.map(|event| event.to_string());
    assert_eq!(echo.as_deref(), Some("$first"), "the receipt stands");
    assert!(waiting_read(&account).await.is_some());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn marks_of_another_account_stay_apart() {
    let app = App::start("marks_of_another_account_stay_apart").await;
    let account = app.login("alice").await;

    let marked = set_room_marked_unread(&account, ROOM, true).await;

    assert_eq!(
        marked.map_err(|error| error.code),
        Err(ErrorCode::NotFound),
        "a room this account does not know is not looked for elsewhere",
    );
}

fn retries_counted() -> (Arc<AtomicUsize>, Arc<RetryRequests>) {
    (Arc::default(), Arc::default())
}

async fn serve_counting(
    requests: Arc<RetryRequests>,
    count: Arc<AtomicUsize>,
    cancel: CancellationToken,
    interval: Duration,
) {
    requests
        .serve(
            cancel,
            interval,
            || async { vec![()] },
            |_| {
                let count = count.clone();
                async move {
                    count.fetch_add(1, Atomic::SeqCst);
                }
            },
        )
        .await;
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn retries_wait_for_the_interval_unless_sync_recovered() {
    let (count, requests) = retries_counted();
    let cancel = CancellationToken::new();
    let interval = Duration::from_secs(30);
    let worker = tokio::spawn(serve_counting(
        requests.clone(),
        count.clone(),
        cancel.clone(),
        interval,
    ));

    requests.request(false);
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(count.load(Atomic::SeqCst), 1);

    requests.request(false);
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(count.load(Atomic::SeqCst), 1, "too soon after the last");

    requests.request(true);
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(count.load(Atomic::SeqCst), 2, "sync recovered");

    requests.request(false);
    tokio::time::sleep(interval).await;
    assert_eq!(count.load(Atomic::SeqCst), 3);

    cancel.cancel();
    assert!(worker.await.is_ok());
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn nothing_failed_leaves_the_interval_unused() {
    let requests = Arc::new(RetryRequests::default());
    let cancel = CancellationToken::new();
    let seen: Arc<StdMutex<Vec<Instant>>> = Arc::default();
    let pending = Arc::new(Semaphore::new(0));
    let worker = {
        let (requests, cancel, seen, pending) = (
            requests.clone(),
            cancel.clone(),
            seen.clone(),
            pending.clone(),
        );
        tokio::spawn(async move {
            requests
                .serve(
                    cancel,
                    Duration::from_secs(30),
                    || {
                        let rooms = pending.available_permits();
                        pending.forget_permits(rooms);
                        async move { vec![(); rooms] }
                    },
                    |_| {
                        let seen = seen.clone();
                        async move {
                            if let Ok(mut seen) = seen.lock() {
                                seen.push(Instant::now());
                            }
                        }
                    },
                )
                .await;
        })
    };

    requests.request(false);
    tokio::time::sleep(Duration::from_secs(1)).await;
    pending.add_permits(1);
    requests.request(false);
    tokio::time::sleep(Duration::from_secs(1)).await;

    let retried = seen.lock().map(|seen| seen.len()).unwrap_or_default();
    assert_eq!(retried, 1, "a round with nothing to send does not count");
    cancel.cancel();
    assert!(worker.await.is_ok());
}

fn marks_sent(app: &App) -> Vec<Value> {
    let state = app.server.state();
    let marks = state.requests.iter();
    let marks = marks.filter(|(line, _)| line.contains("/read_markers"));
    marks.map(|(_, body)| body.clone()).collect()
}

fn event(id: &str) -> OwnedEventId {
    match EventId::parse(id) {
        Ok(event) => event,
        Err(error) => panic!("{error}"),
    }
}

async fn read_by_notification(account: &Account, id: &str) -> Result<(), HubError> {
    read_up_to(account, &session_of_test(account), &room_id(), event(id)).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_button_of_a_notification_moves_both_markers_up_to_its_event() {
    let (app, account) = room_with(
        "the_button_of_a_notification_moves_both_markers_up_to_its_event",
        vec![message("$first", BOB, None), message("$second", BOB, None)],
    )
    .await;

    let read = read_by_notification(&account, "$first").await;

    assert_eq!(read, Ok(()));
    let expected = json!({ "m.fully_read": "$first", "m.read": "$first" });
    assert_eq!(marks_sent(&app), vec![expected]);
    assert_eq!(echo_of(&account).await, Some(event("$first")));
    assert_eq!(unread_of(&account), Some(1));
    assert_eq!(waiting_read(&account).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_notification_for_an_event_sync_has_not_brought_still_reaches_the_server() {
    let (app, account) = room_with(
        "a_notification_for_an_event_sync_has_not_brought_still_reaches_the_server",
        vec![message("$first", BOB, None)],
    )
    .await;

    let read = read_by_notification(&account, "$later").await;

    assert_eq!(read, Ok(()));
    assert_eq!(marks_sent(&app).len(), 1);
    assert_eq!(echo_of(&account).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_notification_older_than_what_was_read_leaves_the_markers_alone() {
    let (app, account) = room_with(
        "a_notification_older_than_what_was_read_leaves_the_markers_alone",
        vec![message("$first", BOB, None), message("$second", BOB, None)],
    )
    .await;
    assert_eq!(mark_room_as_read(&account, ROOM).await, Ok(()));

    let read = read_by_notification(&account, "$first").await;

    assert_eq!(read, Ok(()));
    assert!(marks_sent(&app).is_empty());
    assert_eq!(echo_of(&account).await, Some(event("$second")));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_notification_read_stays_stored_and_the_messages_come_back() {
    let (app, account) = room_with(
        "a_refused_notification_read_stays_stored_and_the_messages_come_back",
        vec![message("$first", BOB, None)],
    )
    .await;
    let refusal = Route::with_status(
        "500 Internal Server Error",
        json!({ "errcode": "M_UNKNOWN", "error": "nope" }),
    );
    app.server.state().failures.push(("/read_markers", refusal));

    let read = read_by_notification(&account, "$first").await;

    assert!(read.is_err());
    assert_eq!(echo_of(&account).await, None);
    let waiting = waiting_read(&account).await;
    assert!(waiting.is_some_and(|read| read.sets_fully_read));
}
