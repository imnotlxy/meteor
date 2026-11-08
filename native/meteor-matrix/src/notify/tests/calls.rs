//! A call's notification shows only while it rings, by the same rules as the
//! ringing state: in a process of its own as in the running session.

use super::*;
use ruma::MilliSecondsSinceUnixEpoch;

const CALL_MEMBER: &str = "org.matrix.msc3401.call.member";

fn now() -> u64 {
    MilliSecondsSinceUnixEpoch::now().get().into()
}

fn bobs_membership() -> Value {
    let mut event = state_event(
        CALL_MEMBER,
        &format!("_{BOB}_BOBDEV_m.call"),
        json!({
            "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "BOBDEV",
            "membershipID": format!("{BOB}:BOBDEV"), "expires": 14_400_000,
            "created_ts": now(),
            "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
            "foci_preferred": [{ "type": "livekit", "livekit_service_url": "http://sfu.localhost" }],
        }),
    );
    event["sender"] = json!(BOB);
    event
}

/// Bob ringing Alice, as Element Call does in a direct chat.
fn bobs_ring(sender_ts: u64) -> Value {
    json!({
        "type": "org.matrix.msc4075.rtc.notification",
        "event_id": EVENT,
        "sender": BOB,
        "origin_server_ts": now(),
        "content": {
            "slot_id": "m.call#ROOM",
            "msc4354_sticky_key": "m.call#ROOM",
            "m.mentions": { "user_ids": [ALICE], "room": true },
            "notification_type": "ring",
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$bobs-membership" },
            "sender_ts": sender_ts,
            "lifetime": 90_000,
            "m.call.intent": "audio",
        },
    })
}

fn alices_decline() -> Value {
    json!({
        "type": "org.matrix.msc4310.rtc.decline",
        "event_id": "$decline",
        "sender": ALICE,
        "origin_server_ts": now(),
        "content": {
            "m.relates_to": { "rel_type": "m.reference", "event_id": EVENT },
            "msc4354_sticky_key": EVENT,
        },
    })
}

/// Alice's other device, which left the call after `ring`.
fn alice_left_elsewhere(ring: &Value) -> Value {
    let mut event = state_event(CALL_MEMBER, &format!("_{ALICE}_PHONE_m.call"), json!({}));
    event["origin_server_ts"] = ring["origin_server_ts"].clone();
    event
}

fn call_room(state: Vec<Value>, timeline: Vec<Value>) -> Value {
    let mut room = room_with(timeline);
    if let Some(required) = room["required_state"].as_array_mut() {
        required.extend(state);
    }
    room
}

async fn pushed_alone(test: &str, room: Value) -> PushNotificationData {
    let gone = signed_in_and_gone(test).await;
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));
    gone.fetch().await
}

fn assert_incoming_call(data: &PushNotificationData) {
    assert_status(data, PushNotificationStatus::Event);
    assert!(
        matches!(data.preview, Some(MessagePreviewData::IncomingCall)),
        "{:?}",
        serde_json::to_value(data)
    );
}

#[tokio::test]
async fn a_call_ringing_shows_in_a_process_of_its_own() {
    let room = call_room(vec![bobs_membership()], vec![bobs_ring(now())]);

    let data = pushed_alone("notify-call-rings", room).await;

    assert_incoming_call(&data);
}

#[tokio::test]
async fn a_call_whose_caller_hung_up_shows_nothing() {
    let room = call_room(Vec::new(), vec![bobs_ring(now())]);

    let data = pushed_alone("notify-call-hung-up", room).await;

    assert_status(&data, PushNotificationStatus::FilteredOut);
}

#[tokio::test]
async fn a_call_that_rang_out_shows_nothing() {
    let room = call_room(vec![bobs_membership()], vec![bobs_ring(now() - 90_000)]);

    let data = pushed_alone("notify-call-rang-out", room).await;

    assert_status(&data, PushNotificationStatus::FilteredOut);
}

#[tokio::test]
async fn a_call_declined_or_answered_elsewhere_shows_nothing() {
    let declined = call_room(
        vec![bobs_membership()],
        vec![bobs_ring(now()), alices_decline()],
    );
    let ring = bobs_ring(now());
    let answered = call_room(
        vec![bobs_membership(), alice_left_elsewhere(&ring)],
        vec![ring],
    );

    let declined = pushed_alone("notify-call-declined", declined).await;
    let answered = pushed_alone("notify-call-answered", answered).await;

    assert_status(&declined, PushNotificationStatus::FilteredOut);
    assert_status(&answered, PushNotificationStatus::FilteredOut);
}

/// Element Call mentions the room for every call, which Bob may not
/// notify here: only Alice's push rules tell whether it shows.
#[tokio::test]
async fn a_call_nobody_may_ring_alice_for_shows_when_her_push_rules_notify() {
    let in_room_bob_may_not_notify = || {
        let mut ring = bobs_ring(now());
        ring["content"]["m.mentions"] = json!({ "user_ids": [], "room": true });
        let only_alice = state_event(
            "m.room.power_levels",
            "",
            json!({ "users": { ALICE: 100 } }),
        );
        call_room(vec![bobs_membership(), only_alice], vec![ring])
    };
    let every_message = json!({ "account_data": { "global": [{
        "type": "m.push_rules",
        "content": { "global": { "room": [{
            "rule_id": ROOM, "default": false, "enabled": true, "actions": ["notify"],
        }] } },
    }] } });

    let by_default = pushed_alone("notify-call-room-default", in_room_bob_may_not_notify()).await;
    let gone = signed_in_and_gone("notify-call-room-rule").await;
    let mut response = push_response(in_room_bob_may_not_notify());
    response["extensions"] = every_message;
    gone.server.state().push_room_responses.push_back(response);
    let every_message = gone.fetch().await;

    assert_status(&by_default, PushNotificationStatus::FilteredOut);
    assert_incoming_call(&every_message);
}

async fn pushed_in_session(test: &str, room: Value) -> PushNotificationData {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room })).await;
    let running = account.clone();
    fetch(
        scope_of_app(&app, &account),
        ROOM,
        EVENT,
        Resolving::default(),
        &|_| Some(running.clone()),
    )
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn the_running_session_shows_a_call_only_while_it_rings() {
    let ringing = call_room(vec![bobs_membership()], vec![bobs_ring(now())]);
    let ring = bobs_ring(now());
    let answered = call_room(
        vec![bobs_membership(), alice_left_elsewhere(&ring)],
        vec![ring],
    );

    let ringing = pushed_in_session("notify-session-call-rings", ringing).await;
    let answered = pushed_in_session("notify-session-call-answered", answered).await;

    assert_incoming_call(&ringing);
    assert_status(&answered, PushNotificationStatus::FilteredOut);
}
