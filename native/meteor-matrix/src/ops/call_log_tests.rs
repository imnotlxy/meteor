use super::*;
use crate::crypto::test_server::ALICE;
use crate::runtime::MatrixRuntime;
use crate::runtime::testing::{App, Heard, SessionEnder, member, new_room, state_event};
use meteor_rules::calls::CALL_MEMBER;
use serde_json::{Value, json};
use std::time::{SystemTime, UNIX_EPOCH};

const ROOM: &str = "!room:localhost";
const OTHER: &str = "!other:localhost";
const BOB: &str = "@bob:localhost";

fn now_millis() -> u64 {
    let since_epoch = SystemTime::now().duration_since(UNIX_EPOCH);
    since_epoch.map_or(0, |since| since.as_millis() as u64)
}

fn bobs_join(id: &str, ts: u64) -> Value {
    json!({
        "type": "org.matrix.msc4143.rtc.member",
        "event_id": id,
        "sender": BOB,
        "origin_server_ts": ts,
        "content": {
            "application": { "type": "m.call", "m.call.intent": "audio" },
            "slot_id": "m.call#ROOM",
            "member": { "id": "BOB", "device_id": "BOB", "user_id": BOB, "membership": "join" },
            "msc4354_sticky_key": "BOB",
            "transports": {
                "published": [{ "type": "livekit", "livekit_service_url": "http://sfu.localhost" }],
            },
        },
        "msc4354_sticky": { "duration_ms": 3_600_000 },
        "unsigned": { "msc4354_sticky_duration_ttl_ms": 3_600_000 },
    })
}

fn bobs_ring(id: &str, ts: u64, membership: &str) -> Value {
    json!({
        "type": "org.matrix.msc4075.rtc.notification",
        "event_id": id,
        "sender": BOB,
        "origin_server_ts": ts,
        "content": {
            "slot_id": "m.call#ROOM",
            "notification_type": "ring",
            "m.mentions": { "user_ids": [ALICE], "room": false },
            "m.relates_to": { "rel_type": "m.reference", "event_id": membership },
            "sender_ts": ts,
            "lifetime": 60_000,
            "m.call.intent": "audio",
        },
    })
}

fn bobs_leave(id: &str, ts: u64) -> Value {
    json!({
        "type": "org.matrix.msc4143.rtc.member",
        "event_id": id,
        "sender": BOB,
        "origin_server_ts": ts,
        "content": {
            "slot_id": "m.call#ROOM",
            "member": { "id": "BOB", "membership": "leave" },
            "msc4354_sticky_key": "BOB",
        },
        "msc4354_sticky": { "duration_ms": 3_600_000 },
        "unsigned": { "msc4354_sticky_duration_ttl_ms": 3_600_000 },
    })
}

/// Bob calls Alice in `room` and hangs up before she answers.
fn missed_call(prefix: &str, at: u64) -> Vec<Value> {
    let joined = format!("${prefix}_in");
    vec![
        bobs_join(&joined, at),
        bobs_ring(&format!("${prefix}_ring"), at + 10, &joined),
        bobs_leave(&format!("${prefix}_out"), at + 20_000),
    ]
}

fn room_named(name: &str) -> Value {
    let mut room = new_room(
        vec![
            member(ALICE, "join", None),
            member(BOB, "join", Some("Bob")),
        ],
        false,
    );
    named(&mut room, name);
    room
}

fn named(room: &mut Value, name: &str) {
    if let Some(state) = room["required_state"].as_array_mut() {
        state.push(state_event("m.room.name", "", json!({ "name": name })));
    }
}

async fn until_unseen(app: &App, unseen: u64) {
    app.heard
        .until(|heard| {
            heard
                .iter()
                .rev()
                .find(|heard| heard.name == "call_log_changed")
                .is_some_and(|heard| heard.data["unseenMissed"] == unseen)
        })
        .await;
}

async fn page(account: &Arc<Account>, missed_only: bool, query: Option<&str>) -> Vec<String> {
    let page = call_log(account, None, 50, missed_only, query.map(str::to_owned)).await;
    match page {
        Ok(page) => page
            .entries
            .iter()
            .map(|entry| entry.event_id.clone())
            .collect(),
        Err(error) => panic!("reading the call log failed: {error:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_missed_call_is_logged_and_counted_until_seen() {
    let app = App::start("a_missed_call_is_logged_and_counted_until_seen").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge") })).await;
    until_unseen(&app, 0).await;

    let at = now_millis();
    app.sync_rooms(json!({ ROOM: { "timeline": missed_call("call", at) } }))
        .await;

    until_unseen(&app, 1).await;
    assert_eq!(page(&account, false, None).await, ["$call_in"]);
    assert_eq!(page(&account, true, None).await, ["$call_in"]);
    let Ok(page) = call_log(&account, None, 50, false, None).await else {
        panic!("no page");
    };
    let entry = &page.entries[0];
    assert_eq!(entry.room_id, ROOM);
    assert_eq!(entry.call.outcome, ChatCallOutcomeData::Missed);
    assert!(!entry.call.is_outgoing);
    assert_eq!(entry.call.participants[0].name, "Bob");
    assert!(!page.has_more);

    let marked = mark_missed_calls_seen(&account).await;
    assert!(marked.is_ok(), "{marked:?}");
    until_unseen(&app, 0).await;
    assert_eq!(unseen_missed_calls(&account).await.ok(), Some(0));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hidden_call_stays_hidden_when_its_room_brings_more() {
    let app = App::start("a_hidden_call_stays_hidden_when_its_room_brings_more").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge") })).await;
    let at = now_millis();
    app.sync_rooms(json!({ ROOM: { "timeline": missed_call("first", at) } }))
        .await;
    until_unseen(&app, 1).await;

    let hidden = hide_call_log_entry(&account, ROOM, "$first_in").await;
    assert!(hidden.is_ok(), "{hidden:?}");
    until_unseen(&app, 0).await;
    app.sync_rooms(json!({ ROOM: { "timeline": missed_call("second", at + 60_000) } }))
        .await;

    until_unseen(&app, 1).await;
    assert_eq!(page(&account, false, None).await, ["$second_in"]);
}

/// The counts of unseen missed calls told after the first `after` events.
fn counts_told(heard: &[Heard], after: usize) -> Vec<u64> {
    heard
        .iter()
        .skip(after)
        .filter(|heard| heard.name == "call_log_changed")
        .filter_map(|heard| heard.data["unseenMissed"].as_u64())
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_count_taken_before_a_call_was_hidden_is_not_told_after_it() {
    let app = App::start("a_count_taken_before_a_call_was_hidden_is_not_told").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge") })).await;
    app.sync_rooms(json!({ ROOM: { "timeline": missed_call("call", now_millis()) } }))
        .await;
    until_unseen(&app, 1).await;
    let counted = crate::crypto::pause::arm(COUNTED_MISSED_CALLS);
    app.sync_rooms(json!({ ROOM: room_named("Den") })).await;
    counted.until_arrived().await;
    let before = app.heard.all().len();

    let hidden = hide_call_log_entry(&account, ROOM, "$call_in").await;
    assert!(hidden.is_ok(), "{hidden:?}");
    counted.release();

    app.heard
        .until(|heard| {
            let counts = counts_told(heard, before);
            counts.contains(&0) && counts.contains(&1)
        })
        .await;
    let counts = counts_told(&app.heard.all(), before);
    let hidden_at = counts.iter().position(|count| *count == 0).unwrap_or(0);
    assert!(
        counts[hidden_at..].iter().all(|count| *count == 0),
        "a count taken before hiding was told after it: {counts:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_search_finds_calls_by_room_and_by_person() {
    let app = App::start("a_search_finds_calls_by_room_and_by_person").await;
    let account = app.login("alice").await;
    let mut other = new_room(
        vec![
            member(ALICE, "join", None),
            member("@carol:localhost", "join", Some("Carol")),
        ],
        false,
    );
    named(&mut other, "Garden");
    app.sync_rooms(json!({ ROOM: room_named("Lounge"), OTHER: other }))
        .await;
    let at = now_millis();
    app.sync_rooms(json!({
        ROOM: { "timeline": missed_call("lounge", at) },
        OTHER: { "timeline": missed_call("garden", at + 60_000) },
    }))
    .await;
    until_unseen(&app, 2).await;

    assert_eq!(
        page(&account, false, None).await,
        ["$garden_in", "$lounge_in"]
    );
    assert_eq!(page(&account, false, Some("loun")).await, ["$lounge_in"]);
    assert_eq!(
        page(&account, false, Some("bob")).await,
        ["$garden_in", "$lounge_in"]
    );
    assert!(page(&account, false, Some("nobody")).await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_going_on_is_among_the_ongoing_calls_until_it_ends() {
    let app = App::start("a_call_going_on_is_among_the_ongoing_calls_until_it_ends").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge"), OTHER: room_named("Garden") }))
        .await;
    let at = now_millis();
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_join("$in", at)] } }))
        .await;
    let ongoing = |account: Arc<Account>| async move {
        match crate::ops::ongoing_calls(&account).await {
            Ok(calls) => calls
                .into_iter()
                .map(|call| (call.room_id, call.participants.len()))
                .collect::<Vec<_>>(),
            Err(error) => panic!("reading the ongoing calls failed: {error:?}"),
        }
    };

    assert_eq!(ongoing(account.clone()).await, [(ROOM.to_owned(), 1)]);
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_leave("$out", at + 1_000)] } }))
        .await;
    assert!(ongoing(account).await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn calls_stored_before_there_was_a_log_are_logged_but_not_badged() {
    let app = App::start("calls_stored_before_there_was_a_log").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge") })).await;
    app.sync_rooms(json!({ ROOM: { "timeline": missed_call("call", now_millis()) } }))
        .await;
    until_unseen(&app, 1).await;
    let database = account.dir().native().join("meteor.sqlite3");
    drop(account);
    let (server, dir) = app.stop().await;
    // As a build before the call log left it.
    let forgotten = rusqlite::Connection::open(&database).and_then(|connection| {
        connection
            .execute_batch("DELETE FROM call_log; DELETE FROM meta WHERE key = 'call_log_since';")
    });
    assert!(forgotten.is_ok(), "{forgotten:?}");

    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;
    let account = app.foreground();

    app.heard
        .until(|heard| heard.iter().any(|heard| heard.name == "call_log_changed"))
        .await;
    assert_eq!(page(&account, false, None).await, ["$call_in"]);
    assert_eq!(unseen_missed_calls(&account).await.ok(), Some(0));
}

fn bobs_call_member(id: &str, ts: u64, content: Value) -> Value {
    json!({
        "type": CALL_MEMBER,
        "event_id": id,
        "sender": BOB,
        "state_key": "_@bob:localhost_BOB_m.call",
        "origin_server_ts": ts,
        "content": content,
    })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_ends_when_its_last_leave_comes_only_as_state() {
    let app = App::start("a_call_ends_when_its_last_leave_comes_only_as_state").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge") })).await;
    let at = now_millis();
    let joined = bobs_call_member(
        "$in",
        at,
        json!({
            "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "BOB",
            "expires": 14_400_000, "m.call.intent": "audio",
            "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
            "foci_preferred": [{ "type": "livekit", "livekit_service_url": "http://sfu.localhost" }],
        }),
    );
    app.sync_rooms(json!({
        ROOM: { "timeline": [joined, bobs_ring("$ring", at + 10, "$in")] },
    }))
    .await;
    // A sync that skips events: Bob's leave comes only as the state it left.
    app.sync_rooms(json!({
        ROOM: {
            "limited": true,
            "prev_batch": "skipped",
            "required_state": [bobs_call_member("$out", at + 20_000, json!({}))],
            "timeline": [{
                "type": "m.room.message",
                "event_id": "$later",
                "sender": BOB,
                "origin_server_ts": at + 30_000,
                "content": { "msgtype": "m.text", "body": "Never mind" },
            }],
        },
    }))
    .await;

    until_unseen(&app, 1).await;
    let Ok(page) = call_log(&account, None, 50, false, None).await else {
        panic!("no page");
    };
    let call = &page.entries[0].call;
    assert!(!call.is_open);
    assert_eq!(call.outcome, ChatCallOutcomeData::Missed);
    assert_eq!(call.ended_at_millis, Some((at + 20_000) as i64));
}

fn bobs_state_join(id: &str, ts: u64, expires: u64) -> Value {
    bobs_call_member(
        id,
        ts,
        json!({
            "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "BOB",
            "expires": expires, "m.call.intent": "audio",
            "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
            "foci_preferred": [{ "type": "livekit", "livekit_service_url": "http://sfu.localhost" }],
        }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_leave_that_came_only_as_state_stays_when_the_member_joins_again() {
    let app = App::start("a_leave_that_came_only_as_state_stays").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge") })).await;
    let at = now_millis();
    app.sync_rooms(json!({
        ROOM: {
            "timeline": [
                bobs_state_join("$first_in", at, 14_400_000),
                bobs_ring("$first_ring", at + 10, "$first_in"),
            ],
        },
    }))
    .await;
    app.sync_rooms(json!({
        ROOM: {
            "limited": true,
            "prev_batch": "skipped",
            "required_state": [bobs_call_member("$first_out", at + 20_000, json!({}))],
            "timeline": [],
        },
    }))
    .await;
    until_unseen(&app, 1).await;

    app.sync_rooms(json!({
        ROOM: {
            "timeline": [
                bobs_state_join("$second_in", at + 60_000, 14_400_000),
                bobs_ring("$second_ring", at + 60_010, "$second_in"),
                bobs_call_member("$second_out", at + 80_000, json!({})),
            ],
        },
    }))
    .await;

    until_unseen(&app, 2).await;
    let Ok(page) = call_log(&account, None, 50, false, None).await else {
        panic!("no page");
    };
    let calls: Vec<_> = page
        .entries
        .iter()
        .map(|entry| (entry.event_id.as_str(), entry.call.ended_at_millis))
        .collect();
    assert_eq!(
        calls,
        [
            ("$second_in", Some((at + 80_000) as i64)),
            ("$first_in", Some((at + 20_000) as i64)),
        ]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_nobody_leaves_ends_when_its_membership_runs_out() {
    let app = App::start("a_call_nobody_leaves_ends_when_its_membership_runs_out").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge") })).await;
    let at = now_millis();
    let runs_for = 2_000;
    app.sync_rooms(json!({
        ROOM: {
            "timeline": [
                bobs_state_join("$in", at, runs_for),
                bobs_ring("$ring", at + 10, "$in"),
            ],
        },
    }))
    .await;

    until_unseen(&app, 1).await;
    let Ok(page) = call_log(&account, None, 50, false, None).await else {
        panic!("no page");
    };
    let call = &page.entries[0].call;
    assert!(!call.is_open);
    assert_eq!(call.outcome, ChatCallOutcomeData::Missed);
    assert_eq!(call.ended_at_millis, Some((at + runs_for) as i64));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_calls_of_a_room_are_listed_only_while_the_user_is_in_it() {
    let app = App::start("the_calls_of_a_room_are_listed_only_while_the_user_is_in_it").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge") })).await;
    let at = now_millis();
    app.sync_rooms(json!({
        ROOM: {
            "timeline": [
                bobs_state_join("$in", at, 14_400_000),
                bobs_ring("$ring", at + 10, "$in"),
                bobs_call_member("$out", at + 20_000, json!({})),
            ],
        },
    }))
    .await;
    until_unseen(&app, 1).await;

    app.sync_rooms(json!({ ROOM: { "required_state": [member(ALICE, "leave", None)] } }))
        .await;

    until_unseen(&app, 0).await;
    assert!(page(&account, false, None).await.is_empty());

    app.sync_rooms(json!({ ROOM: { "required_state": [member(ALICE, "join", None)] } }))
        .await;

    until_unseen(&app, 1).await;
    assert_eq!(page(&account, false, None).await, ["$in"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_calls_of_a_forgotten_room_are_no_longer_counted() {
    let app = App::start("the_calls_of_a_forgotten_room_are_no_longer_counted").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_named("Lounge") })).await;
    app.sync_rooms(json!({ ROOM: { "timeline": missed_call("call", now_millis()) } }))
        .await;
    until_unseen(&app, 1).await;

    let Ok(session) = session_of(&account) else {
        panic!("no session");
    };
    let Ok(room_id) = parse_room(ROOM) else {
        panic!("no room id");
    };
    let forgotten = session.rooms.forget_room(room_id).await;
    assert!(forgotten.is_ok(), "{forgotten:?}");

    until_unseen(&app, 0).await;
    assert!(page(&account, false, None).await.is_empty());
}
