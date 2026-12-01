//! What an item shows of someone other than its sender, and of the room,
//! follows a change of that as well: the items a change leaves alone are
//! only those that read nothing of it.

use super::{Chat, TimelineTarget, event, must, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::runtime::testing::{member, new_room, state_event};
use crate::timelines::room::INITIAL_EVENTS;
use meteor_net::testing::Route;
use serde_json::{Value, json};

const CAROL: &str = "@carol:localhost";
const DAVE: &str = "@dave:localhost";
const MALLORY: &str = "@mallory:localhost";
const LATER_ROOM: &str = "!later:localhost";

fn by_carol(id: &str, content: Value) -> Value {
    event(id, CAROL, 2, content)
}

fn carol_said(id: &str) -> Value {
    by_carol(id, json!({ "msgtype": "m.text", "body": "hi" }))
}

/// Carol takes a new name, in a room that has four members before and after.
fn renamed() -> Value {
    json!({
        "joined_count": 4,
        "required_state": [member(CAROL, "join", Some("Caroline"))],
    })
}

/// Carol takes a new name as Dave joins, which no push rule tells from the
/// room as it was.
fn renamed_as_the_room_grows() -> Value {
    json!({
        "joined_count": 5,
        "required_state": [
            member(CAROL, "join", Some("Caroline")),
            member(DAVE, "join", None),
        ],
    })
}

/// A room of four in which Carol has her first name.
async fn with_carol(name: &str, events: Vec<Value>) -> (Chat, TimelineTarget) {
    let chat = Chat::start(name, false).await;
    chat.deliver(json!({
        "joined_count": 4,
        "required_state": [member(CAROL, "join", Some("Carol"))],
        "timeline": events,
    }))
    .await;
    let target = chat.open().await;
    (chat, target)
}

fn of<'a>(shown: &'a [Value], event_id: &str) -> &'a Value {
    let found = shown.iter().find(|message| message["eventId"] == event_id);
    found.unwrap_or(&Value::Null)
}

fn summary_names(shown: &[Value]) -> &Value {
    &of(shown, "$root")["threadSummary"]["latestReply"]["senderName"]
}

async fn the_summary_of_a_closed_thread_follows(name: &str, change: Value) {
    let reply = json!({
        "msgtype": "m.text",
        "body": "reply",
        "m.relates_to": { "rel_type": "m.thread", "event_id": "$root" },
    });
    let events = vec![text("$root", "root", 1), by_carol("$reply", reply)];
    let (chat, target) = with_carol(name, events).await;
    chat.until_shown(&target, |shown| summary_names(shown) == "Carol")
        .await;

    chat.deliver(change).await;

    chat.until_shown(&target, |shown| summary_names(shown) == "Caroline")
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_shows_on_the_summary_of_a_thread_that_is_not_open() {
    the_summary_of_a_closed_thread_follows("depends-summary", renamed()).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_shows_on_the_summary_of_a_thread_as_the_room_grows() {
    the_summary_of_a_closed_thread_follows("depends-summary-grows", renamed_as_the_room_grows())
        .await;
}

fn quote_names(shown: &[Value]) -> &Value {
    &of(shown, "$quoting")["replyDetails"]["preview"]["senderName"]
}

/// Bob quotes what Carol said so long ago that the timeline opens without it.
async fn a_quote_from_before_the_view_follows(name: &str, change: Value) {
    let quoting = json!({
        "msgtype": "m.text",
        "body": "indeed",
        "m.relates_to": { "m.in_reply_to": { "event_id": "$quoted" } },
    });
    let mut events = vec![carol_said("$quoted")];
    events.extend((0..INITIAL_EVENTS).map(|index| text(&format!("$later{index}"), "later", 10)));
    events.push(event("$quoting", BOB, 20, quoting));
    let (chat, target) = with_carol(name, events).await;
    chat.until_shown(&target, |shown| quote_names(shown) == "Carol")
        .await;
    assert_eq!(of(&chat.shown(&target), "$quoted"), &Value::Null);

    chat.deliver(change).await;

    chat.until_shown(&target, |shown| quote_names(shown) == "Caroline")
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_shows_on_a_quote_of_a_message_the_view_does_not_hold() {
    a_quote_from_before_the_view_follows("depends-quote", renamed()).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_shows_on_a_quote_as_the_room_grows() {
    a_quote_from_before_the_view_follows("depends-quote-grows", renamed_as_the_room_grows()).await;
}

const CALL_MEMBER: &str = "org.matrix.msc3401.call.member";

fn in_call(id: &str, user: &str, ts: u64) -> Value {
    let content = json!({
        "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "DEV",
        "membershipID": format!("{user}:DEV"), "expires": 14_400_000, "created_ts": ts,
        "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
        "foci_preferred": [{ "type": "livekit", "livekit_service_url": "http://sfu.localhost" }],
    });
    let mut membership = event(id, user, ts, content);
    membership["type"] = json!(CALL_MEMBER);
    membership["state_key"] = json!(format!("_{user}_DEV_m.call"));
    membership
}

fn names_in_call(shown: &[Value]) -> Vec<&Value> {
    let call = shown
        .iter()
        .find(|message| message["content"]["call"].is_object());
    let participants = call.and_then(|call| call["content"]["call"]["participants"].as_array());
    participants
        .into_iter()
        .flatten()
        .map(|participant| &participant["name"])
        .collect()
}

/// Bob started the call, so the item is his, and Carol only took part.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_shows_on_a_call_its_owner_took_part_in() {
    let events = vec![in_call("$bob", BOB, 10), in_call("$carol", CAROL, 11)];
    let (chat, target) = with_carol("depends-call", events).await;
    chat.until_shown(&target, |shown| names_in_call(shown) == ["Bob", "Carol"])
        .await;

    chat.deliver(renamed()).await;

    chat.until_shown(&target, |shown| names_in_call(shown) == ["Bob", "Caroline"])
        .await;
}

fn all_may_be_deleted(shown: &[Value]) -> bool {
    !shown.is_empty() && shown.iter().all(|message| message["canDelete"] == true)
}

/// A room of version 12 gives its creators all power without its power
/// levels saying so.
fn created_by_alice() -> Value {
    state_event("m.room.create", "", json!({ "room_version": "12" }))
}

async fn what_the_creators_may_do_follows(name: &str, count_with_create: u64) {
    let chat = Chat::start(name, false).await;
    chat.deliver(json!({
        "joined_count": 4,
        "timeline": [text("$a", "a", 1), text("$b", "b", 2)],
    }))
    .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 2).await;
    assert!(!all_may_be_deleted(&chat.shown(&target)));

    chat.deliver(json!({
        "joined_count": count_with_create,
        "required_state": [created_by_alice()],
        "timeline": [text("$c", "c", 3)],
    }))
    .await;

    chat.until_shown(&target, |shown| {
        shown.len() == 3 && all_may_be_deleted(shown)
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn creators_that_come_to_be_known_may_delete_what_showed_before() {
    what_the_creators_may_do_follows("depends-create", 4).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn creators_that_come_to_be_known_as_the_room_grows_may_delete_what_showed_before() {
    what_the_creators_may_do_follows("depends-create-grows", 5).await;
}

/// A focused timeline shows the poll before the room is known. The room
/// then comes without power levels, and Mallory may end Bob's poll as its
/// creator.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_end_of_a_poll_is_judged_once_a_room_without_power_levels_is_known() {
    let mut start = event(
        "$poll",
        BOB,
        1,
        json!({
            "org.matrix.msc1767.text": "Lunch?",
            "org.matrix.msc3381.poll.start": {
                "question": { "org.matrix.msc1767.text": "Lunch?" },
                "kind": "org.matrix.msc3381.poll.disclosed",
                "max_selections": 1,
                "answers": [
                    { "id": "a", "org.matrix.msc1767.text": "Yes" },
                    { "id": "b", "org.matrix.msc1767.text": "No" },
                ],
            },
        }),
    );
    start["type"] = json!("org.matrix.msc3381.poll.start");
    let mut end = event(
        "$end",
        MALLORY,
        2,
        json!({
            "org.matrix.msc1767.text": "Ended",
            "org.matrix.msc3381.poll.end": {},
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$poll" },
        }),
    );
    end["type"] = json!("org.matrix.msc3381.poll.end");
    let chat = Chat::start("depends-poll-end", false).await;
    chat.answer(move |line, _| {
        line.contains("/context/").then(|| {
            Route::ok(json!({
                "event": start.clone(),
                "events_before": [],
                "events_after": [end.clone()],
                "start": "b0",
                "end": "f0",
                "state": [],
            }))
        })
    });
    let target = must(TimelineTarget::parse(LATER_ROOM, None, Some("$poll")));
    must(chat.session.timelines.open_focused(&target).await);
    chat.until_shown(&target, |shown| shown.len() == 1).await;
    assert_eq!(chat.shown(&target)[0]["content"]["poll"]["isClosed"], false);

    let mut create = created_by_alice();
    create["sender"] = json!(MALLORY);
    let state = vec![member(ALICE, "join", None), create];
    chat.app
        .sync_rooms(json!({ LATER_ROOM: new_room(state, false) }))
        .await;

    chat.until_shown(&target, |shown| {
        shown[0]["content"]["poll"]["isClosed"] == true
    })
    .await;
}
