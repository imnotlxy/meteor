//! A call's notification shows only while it rings, by the same rules as the
//! ringing state: in a process of its own as in the running session.

use super::*;
use crate::crypto::pause;
use meteor_dto::{CallIntentData, IncomingCallKindData};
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
    event["event_id"] = json!("$bobs-membership");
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
    let ringing = data
        .ringing
        .as_ref()
        .map(|call| (call.event_id.as_str(), call.caller.as_str()));
    assert_eq!(ringing, Some((EVENT, BOB)));
}

#[tokio::test]
async fn a_call_ringing_shows_in_a_process_of_its_own() {
    let room = call_room(vec![bobs_membership()], vec![bobs_ring(now())]);

    let data = pushed_alone("notify-call-rings", room).await;

    assert_incoming_call(&data);
    let kind = data.ringing.map(|call| (call.kind, call.intent));
    assert_eq!(
        kind,
        Some((IncomingCallKindData::Ring, Some(CallIntentData::Audio)))
    );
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

/// The app sits in the background with its sync behind: the push comes
/// first, and what the session has stored knows nothing of the call yet.
#[tokio::test(flavor = "multi_thread")]
async fn a_call_rings_in_a_running_session_whose_sync_is_behind() {
    let app = App::start("notify-session-call-behind").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_with(Vec::new()) })).await;
    let ring = bobs_ring(now());
    {
        let mut server = app.server.state();
        let room = call_room(vec![bobs_membership()], vec![ring.clone()]);
        server.push_room_responses.push_back(push_response(room));
        server.rooms_api = Some(Box::new(move |line, _| {
            line.contains("/event/").then(|| Route::ok(ring.clone()))
        }));
    }
    let running = account.clone();

    let data = fetch(
        scope_of_app(&app, &account),
        ROOM,
        EVENT,
        Resolving::default(),
        &|_| Some(running.clone()),
    )
    .await;

    assert_incoming_call(&data);
    assert!(!account.dir().path().join(VIEW_DATABASE).exists());
}

/// Nothing the session stored tells of such a ring, which then is left to
/// ring for as long as it says itself.
#[tokio::test(flavor = "multi_thread")]
async fn a_ring_the_session_has_not_synced_is_watched_until_it_rings_out() {
    let app = App::start("notify-watch-session-behind").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: room_with(Vec::new()) })).await;
    let ring = bobs_ring(now() - 90_000);
    app.server.state().rooms_api = Some(Box::new(move |line, _| {
        line.contains("/event/").then(|| Route::ok(ring.clone()))
    }));
    let running = account.clone();

    let silence = watch_ring(
        scope_of_app(&app, &account),
        ROOM,
        EVENT,
        CancellationToken::new(),
        &|_| Some(running.clone()),
    )
    .await;

    assert_eq!(silence, Some(Silence::RangOut));
}

fn bob_left() -> Value {
    let mut event = state_event(CALL_MEMBER, &format!("_{BOB}_BOBDEV_m.call"), json!({}));
    event["sender"] = json!(BOB);
    event["event_id"] = json!("$bob-left");
    event
}

#[tokio::test]
async fn a_process_of_its_own_watches_a_ring_until_the_caller_hangs_up() {
    let gone = signed_in_and_gone("notify-watch-caller-left").await;
    let ring = bobs_ring(now());
    let ringing = call_room(vec![bobs_membership()], vec![ring.clone()]);
    let hung_up = call_room(vec![bob_left()], Vec::new());
    {
        let mut server = gone.server.state();
        server
            .ring_watch_responses
            .push_back(push_response(ringing));
        server
            .ring_watch_responses
            .push_back(push_response(hung_up));
        server.rooms_api = Some(Box::new(move |line, _| {
            line.contains("/event/").then(|| Route::ok(ring.clone()))
        }));
    }

    let silence = watch_ring(gone.scope(), ROOM, EVENT, CancellationToken::new(), &|_| {
        None
    })
    .await;

    assert_eq!(silence, Some(Silence::CallerLeft));
    assert!(!gone.account.path().join("ring-watch-0.sqlite3").exists());
}

/// Two calls ring for the account at once: each is followed on its own,
/// and the second stops ringing while the first still rings.
#[tokio::test(flavor = "multi_thread")]
async fn a_second_call_is_watched_while_the_first_still_rings() {
    const OTHER_ROOM: &str = "!other:localhost";
    const OTHER_EVENT: &str = "$other-ring";
    let gone = signed_in_and_gone("notify-watch-two-calls").await;
    let ring = bobs_ring(now());
    let mut other_ring = bobs_ring(now());
    other_ring["event_id"] = json!(OTHER_EVENT);
    let ringing = call_room(vec![bobs_membership()], vec![other_ring.clone()]);
    let hung_up = call_room(vec![bob_left()], Vec::new());
    {
        let mut server = gone.server.state();
        for room in [ringing, hung_up] {
            server
                .ring_watch_responses
                .push_back(json!({ "rooms": { OTHER_ROOM: room } }));
        }
        server.rooms_api = Some(Box::new(move |line, _| {
            let event = if line.contains("other") {
                &other_ring
            } else {
                &ring
            };
            line.contains("/event/").then(|| Route::ok(event.clone()))
        }));
    }
    let first_started = pause::arm("notify.ring_watch.started");
    let first_cancel = CancellationToken::new();
    let first = tokio::spawn({
        let (scope, cancel) = (gone.scope(), first_cancel.clone());
        async move { watch_ring(scope, ROOM, EVENT, cancel, &|_| None).await }
    });
    first_started.until_arrived().await;

    let second = watch_ring(
        gone.scope(),
        OTHER_ROOM,
        OTHER_EVENT,
        CancellationToken::new(),
        &|_| None,
    )
    .await;

    assert_eq!(second, Some(Silence::CallerLeft));
    assert!(!first.is_finished());
    first_cancel.cancel();
    first_started.release();
    assert_eq!(first.await.ok().flatten(), None);
    for instance in 0..2 {
        let database = format!("ring-watch-{instance}.sqlite3");
        assert!(!gone.account.path().join(database).exists());
    }
}

#[tokio::test]
async fn a_ring_watch_ends_when_the_platform_calls_it_off() {
    let gone = signed_in_and_gone("notify-watch-called-off").await;
    let ring = bobs_ring(now());
    let ringing = call_room(vec![bobs_membership()], vec![ring.clone()]);
    gone.server
        .state()
        .ring_watch_responses
        .push_back(push_response(ringing));
    gone.server.state().rooms_api = Some(Box::new(move |line, _| {
        line.contains("/event/").then(|| Route::ok(ring.clone()))
    }));
    let cancel = CancellationToken::new();
    cancel.cancel();

    let silence = watch_ring(gone.scope(), ROOM, EVENT, cancel, &|_| None).await;

    assert_eq!(silence, None);
}

#[tokio::test(flavor = "multi_thread")]
async fn the_running_session_watches_a_ring_until_another_device_declines_it() {
    let app = App::start("notify-watch-session-declined").await;
    let account = app.login("alice").await;
    app.sync_rooms(json!({ ROOM: call_room(vec![bobs_membership()], vec![bobs_ring(now())]) }))
        .await;
    let scope = scope_of_app(&app, &account);
    let running = account.clone();
    let watching = tokio::spawn(async move {
        watch_ring(scope, ROOM, EVENT, CancellationToken::new(), &|_| {
            Some(running.clone())
        })
        .await
    });

    app.sync_rooms(json!({ ROOM: { "timeline": [alices_decline()] } }))
        .await;

    let silence = watching.await.ok().flatten();
    assert_eq!(silence, Some(Silence::Declined));
}
