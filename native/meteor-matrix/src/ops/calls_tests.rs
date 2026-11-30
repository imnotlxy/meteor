//! An account joining and leaving calls against the test server, which
//! answers the MatrixRTC endpoints as each test scripts.

use super::*;
use crate::crypto::test_server::{ALICE, TestDevice};
use crate::ops::calls_handover;
use crate::ops::calls_ringing::publish_incoming_calls;
use crate::ops::support::session_of;
use crate::ops::{answer_call, decline_call, incoming_calls};
use crate::rtc::RTC_SLOT;
use crate::runtime::testing::{App, Heard as Told, member, new_room, state_event};
use meteor_dto::{IncomingCallData, IncomingCallKindData, OutgoingRingStateData};
use meteor_net::testing::{HeldAnswers, Route};
use ruma::serde::Raw;
use serde_json::{Value, json};
use std::sync::atomic::AtomicUsize;
use tokio::sync::mpsc::UnboundedReceiver;

const ROOM: &str = "!call:localhost";
const BOB: &str = "@bob:localhost";
const SERVICE: &str = "https://jwt.localhost";
const SFU: &str = "wss://sfu.localhost";

/// What the scripted homeserver offers calls.
#[derive(Clone, Copy)]
struct Offered {
    sticky: bool,
    /// Whether a sticky event comes back as one.
    honours_sticky: bool,
    delayed: bool,
    max_delay_ms: Option<u64>,
    /// Whether the homeserver hands out the tokens of its SFU, and takes the
    /// delayed leave over, rather than a JWT service.
    homeserver_sfu: bool,
}

const STATE_ONLY: Offered = Offered {
    sticky: false,
    honours_sticky: false,
    delayed: true,
    max_delay_ms: None,
    homeserver_sfu: false,
};

const STICKY: Offered = Offered {
    sticky: true,
    honours_sticky: true,
    ..STATE_ONLY
};

/// The requests of a call, as the server sees them arrive.
struct Heard(UnboundedReceiver<String>);

impl Heard {
    /// The next request whose line contains `fragment`, skipping others.
    async fn next(&mut self, fragment: &str) -> String {
        loop {
            match self.0.recv().await {
                Some(line) if line.contains(fragment) => return line,
                Some(_) => {}
                None => panic!("the server went away before {fragment}"),
            }
        }
    }
}

fn is_call_request(line: &str) -> bool {
    line.contains("/delayed_event")
        || line.contains("/state/org.matrix.msc3401.call.member/")
        || line.contains("/send/org.matrix.msc4143.rtc.member/")
        || line.contains("/logout")
        || line.contains("/send/org.matrix.msc4075.rtc.notification/")
        || line.contains("/send/org.matrix.msc4310.rtc.decline/")
        || line.contains("/delegate_delayed_leave")
}

/// Scripts the homeserver to offer calls as `offered` says. `not_found`
/// answers that many restarts of a delayed leave with `M_NOT_FOUND`.
fn serve(app: &App, offered: Offered, not_found: usize) -> Heard {
    let (heard, hearing) = tokio::sync::mpsc::unbounded_channel();
    let scheduled = AtomicUsize::new(0);
    let sent = AtomicUsize::new(0);
    let mut not_found = not_found;
    let api = move |line: &str, _body: &Value| -> Option<Route> {
        if is_call_request(line) {
            let _ = heard.send(line.to_owned());
        }
        if line.contains("/versions") {
            let mut features = json!({ "org.matrix.simplified_msc3575": true });
            if offered.sticky {
                features["org.matrix.msc4354"] = json!(true);
            }
            if offered.delayed {
                features["org.matrix.msc4140"] = json!(true);
            }
            return Some(Route::ok(
                json!({ "versions": ["v1.11"], "unstable_features": features }),
            ));
        }
        if line.contains("/capabilities") {
            let capability = match offered.max_delay_ms {
                Some(max_delay_ms) => json!({ "max_delay_ms": max_delay_ms }),
                None => json!({}),
            };
            return Some(Route::ok(json!({
                "capabilities": { "org.matrix.msc4140.delayed_events": capability },
            })));
        }
        if line.contains("/rtc/transports") && offered.homeserver_sfu {
            return Some(Route::ok(json!({
                "rtc_transports": [{ "type": "livekit", "url": SFU }],
            })));
        }
        if line.contains("/delegate_delayed_leave") {
            return Some(Route::ok(json!({})));
        }
        if line.contains("/get_token") && offered.homeserver_sfu {
            return Some(Route::ok(json!({ "jwt": sfu_jwt() })));
        }
        if line.contains("/rtc/transports") {
            return Some(Route::ok(json!({
                "rtc_transports": [{ "type": "livekit", "livekit_service_url": SERVICE }],
            })));
        }
        if line.contains("/delayed_event/") {
            let id = scheduled.fetch_add(1, Ordering::Relaxed);
            return Some(Route::ok(json!({ "delay_id": format!("d{id}") })));
        }
        if line.contains("/delayed_events/") {
            if line.contains("/restart") && not_found > 0 {
                not_found -= 1;
                return Some(Route::with_status(
                    "404 Not Found",
                    json!({ "errcode": "M_NOT_FOUND", "error": "no such delayed event" }),
                ));
            }
            return Some(Route::ok(json!({})));
        }
        if line.contains("/send/org.matrix.msc4143.rtc.member/") {
            let id = sent.fetch_add(1, Ordering::Relaxed);
            return Some(Route::ok(json!({ "event_id": format!("$sticky{id}") })));
        }
        if let Some(event_id) = looked_up_event(line) {
            let mut event = json!({
                "type": "org.matrix.msc4143.rtc.member",
                "event_id": event_id,
                "sender": ALICE,
                "room_id": ROOM,
                "origin_server_ts": 1,
                "content": { "msc4354_sticky_key": "key" },
            });
            if offered.honours_sticky {
                event["msc4354_sticky"] = json!({ "duration_ms": 3_600_000 });
            }
            return Some(Route::ok(event));
        }
        None
    };
    app.server.state().rooms_api = Some(Box::new(api));
    Heard(hearing)
}

/// A LiveKit token of the homeserver's SFU, which only gets read.
fn sfu_jwt() -> String {
    use ruma::serde::{Base64, base64::UrlSafe};
    let encode = |value: Value| Base64::<UrlSafe>::new(value.to_string().into_bytes()).encode();
    let claims = json!({ "sub": "alice", "video": { "room": "call", "roomJoin": true } });
    format!(
        "{}.{}.c2lnbmF0dXJl",
        encode(json!({ "alg": "HS256", "typ": "JWT" })),
        encode(claims)
    )
}

fn power_levels(users: Value) -> Value {
    state_event(
        "m.room.power_levels",
        "",
        json!({ "users": users, "state_default": 50 }),
    )
}

/// An open room with the power levels of a room created by Alice, where
/// Bob may send call memberships as Element Call rooms allow.
fn open_slot() -> Vec<Value> {
    vec![
        state_event(RTC_SLOT, "m.call#ROOM", open_slot_content(false)),
        power_levels(json!({ ALICE: 100 })),
    ]
}

/// Alice in a room with Bob and `state`, on a server that offers calls as
/// `offered` says from the login on, which is when it is first asked.
async fn in_room(
    test: &str,
    state: Vec<Value>,
    offered: Offered,
    not_found: usize,
) -> (App, Arc<Account>, Heard) {
    in_a_room(test, state, offered, not_found, false).await
}

async fn in_a_room(
    test: &str,
    state: Vec<Value>,
    offered: Offered,
    not_found: usize,
    encrypted: bool,
) -> (App, Arc<Account>, Heard) {
    let app = App::start(test).await;
    let heard = serve(&app, offered, not_found);
    let account = app.login("alice").await;
    let mut required = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    required.extend(state);
    app.sync_rooms(json!({ ROOM: new_room(required, encrypted) }))
        .await;
    (app, account, heard)
}

/// Brings the room's `call.member` state of Alice's device as sync would.
async fn sync_own_membership(app: &App, account: &Account, content: Value) {
    let state_key = format!("_{ALICE}_{}_m.call", device_of(account));
    let mut event = state_event(CALL_MEMBER_TYPE, &state_key, content);
    event["sender"] = json!(ALICE);
    app.sync_rooms(json!({ ROOM: { "required_state": [event], "timeline": [] } }))
        .await;
}

/// Brings the membership Alice's device published back as sync would.
async fn sync_published_membership(app: &App, account: &Account) {
    let published = requests(app, "/state/org.matrix.msc3401.call.member/");
    let Some((_, content)) = published.last() else {
        panic!("nothing was published");
    };
    sync_own_membership(app, account, content.clone()).await;
}

async fn until_own_state(app: &App, state: &str) {
    app.heard
        .until(|heard| {
            heard
                .iter()
                .any(|heard| heard.name == "call_session" && heard.data["own"]["state"] == state)
        })
        .await;
}

fn room() -> OwnedRoomId {
    match RoomId::parse(ROOM) {
        Ok(room) => room,
        Err(error) => panic!("{error}"),
    }
}

fn device_of(account: &Account) -> String {
    let Some(session) = account.session() else {
        panic!("signed out");
    };
    let Some(meta) = session.net.meta() else {
        panic!("no session");
    };
    meta.device_id.to_string()
}

fn requests(app: &App, fragment: &str) -> Vec<(String, Value)> {
    let state = app.server.state();
    state
        .requests
        .iter()
        .filter(|(line, _)| line.contains(fragment))
        .cloned()
        .collect()
}

async fn session(account: &Arc<Account>) -> CallSessionData {
    match call_session(account, ROOM).await {
        Ok(data) => data,
        Err(error) => panic!("{}", error.message),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn where_events_are_not_sticky_the_membership_is_a_state_event_with_a_delayed_leave() {
    let (app, account, mut heard) = in_room("calls-state", open_slot(), STATE_ONLY, 0).await;
    let device = device_of(&account);

    let joined = join_call(&account, ROOM, CallIntentData::Video).await;

    assert!(joined.is_ok(), "{joined:?}");
    let schedule = heard.next("/delayed_event/").await;
    assert!(
        schedule.contains("org.matrix.msc3401.call.member"),
        "{schedule}"
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    let state_key = format!("_{ALICE}_{device}_m.call");
    let (_, body) = &requests(&app, "/delayed_event/")[0];
    assert_eq!(body["state_key"], state_key);
    assert_eq!(body["content"], json!({}));
    let (line, membership) = &requests(&app, "/state/org.matrix.msc3401.call.member/")[0];
    assert!(line.contains(&state_key), "{line}");
    assert_eq!(membership["membershipID"], format!("{ALICE}:{device}"));
    assert_eq!(
        membership["foci_preferred"][0]["livekit_service_url"],
        SERVICE
    );
    assert_eq!(membership["m.call.intent"], "video");
    let data = session(&account).await;
    assert_eq!(data.own.state, OwnCallStateData::Joined);
    assert!(
        data.participants
            .iter()
            .any(|participant| participant.is_own_device)
    );
    assert_eq!(
        data.capabilities
            .map(|capabilities| capabilities.sticky_membership),
        Some(false)
    );

    let left = leave_call(&account, ROOM).await;

    assert!(left.is_ok());
    let sent = heard.next("/delayed_events/").await;
    assert!(sent.contains("/d0/send"), "{sent}");
    let data = session(&account).await;
    assert_eq!(data.own.state, OwnCallStateData::Idle);
}

/// A sticky membership of Alice's device under `member_id`, as sync brings
/// one that a process before this one published.
fn alices_sticky_membership(account: &Account, member_id: &str, event_id: &str) -> Value {
    let device = device_of(account);
    let Ok(user_id) = ruma::UserId::parse(ALICE) else {
        panic!("not a user id");
    };
    let own = crate::rtc::OwnDevice {
        user_id: &user_id,
        device_id: &device,
    };
    let transport = match json!({ "type": "livekit", "livekit_service_url": SERVICE }) {
        Value::Object(transport) => transport,
        _ => unreachable!(),
    };
    let content =
        crate::rtc::sticky_join(own, member_id, crate::rtc::CallIntent::Video, &transport);
    json!({
        "type": "org.matrix.msc4143.rtc.member",
        "event_id": event_id,
        "sender": ALICE,
        "origin_server_ts": MilliSecondsSinceUnixEpoch::now(),
        "content": content,
        "msc4354_sticky": { "duration_ms": 3_600_000 },
        "unsigned": { "msc4354_sticky_duration_ttl_ms": 3_600_000 },
    })
}

/// A killed process leaves its membership in the call until its delayed
/// leave fires. Joining again takes that member over, so that peers which
/// key the media of a device by its oldest membership key the new media,
/// and calls off the leaves that would end it; another membership the device
/// left behind is ended.
#[tokio::test(crate = "crate::testing::scoped")]
async fn joining_again_takes_over_the_membership_a_killed_process_left() {
    let (app, account, mut heard) = in_room("calls-take-over", open_slot(), STICKY, 0).await;
    let Some(session) = account.session() else {
        panic!("signed out");
    };
    let kept = calls_handover::Handover {
        member_id: "killed".to_owned(),
        delay_ids: vec!["killed-leave".to_owned(), "handed-leave".to_owned()],
    };
    calls_handover::keep(&session, &room(), Some(kept)).await;
    let timeline = vec![
        alices_sticky_membership(&account, "older", "$older"),
        alices_sticky_membership(&account, "killed", "$killed"),
    ];
    app.sync_rooms(json!({ ROOM: { "timeline": timeline } }))
        .await;

    let joined = join_call(&account, ROOM, CallIntentData::Video).await;

    assert!(joined.is_ok(), "{joined:?}");
    let restarted = heard.next("/delayed_events/").await;
    assert!(restarted.contains("/killed-leave/restart"), "{restarted}");
    let restarted = heard.next("/delayed_events/").await;
    assert!(restarted.contains("/handed-leave/restart"), "{restarted}");
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    let cancelled = heard.next("/delayed_events/").await;
    assert!(cancelled.contains("/killed-leave/cancel"), "{cancelled}");
    let cancelled = heard.next("/delayed_events/").await;
    assert!(cancelled.contains("/handed-leave/cancel"), "{cancelled}");
    let (_, join) = &requests(&app, "/send/org.matrix.msc4143.rtc.member/")[0];
    assert_eq!(join["member"]["id"], "killed");
    assert_eq!(join["msc4354_sticky_key"], "killed");
    let kept = calls_handover::left_behind(&session, &room()).await;
    assert_eq!(
        kept,
        Some(calls_handover::Handover {
            member_id: "killed".to_owned(),
            delay_ids: vec!["d0".to_owned()],
        })
    );

    app.sync_rooms(json!({ ROOM: { "timeline": [{
        "type": "org.matrix.msc4143.rtc.member",
        "event_id": "$sticky0",
        "sender": ALICE,
        "origin_server_ts": MilliSecondsSinceUnixEpoch::now(),
        "content": join,
        "msc4354_sticky": { "duration_ms": 3_600_000 },
        "unsigned": { "msc4354_sticky_duration_ttl_ms": 3_600_000 },
    }] } }))
    .await;

    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    let sent = requests(&app, "/send/org.matrix.msc4143.rtc.member/");
    assert_eq!(sent.len(), 2);
    assert_eq!(
        sent[1].1["member"],
        json!({ "id": "older", "membership": "leave" })
    );
    assert_eq!(sent[1].1["msc4354_sticky_key"], "older");
}

/// A membership kept for a member no longer in the call is no member to
/// take over: its leave has ended it already.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_kept_membership_no_longer_in_the_call_is_not_taken_over() {
    let (app, account, mut heard) = in_room("calls-take-over-gone", open_slot(), STICKY, 0).await;
    let Some(session) = account.session() else {
        panic!("signed out");
    };
    let kept = calls_handover::Handover {
        member_id: "killed".to_owned(),
        delay_ids: vec!["killed-leave".to_owned()],
    };
    calls_handover::keep(&session, &room(), Some(kept)).await;

    let joined = join_call(&account, ROOM, CallIntentData::Video).await;

    assert!(joined.is_ok(), "{joined:?}");
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    let (_, join) = &requests(&app, "/send/org.matrix.msc4143.rtc.member/")[0];
    assert_ne!(join["member"]["id"], "killed");
    assert!(requests(&app, "/killed-leave/").is_empty());
}

/// Answers the requests `answer` picks as it says instead, after the
/// scripted server heard them.
fn answering(app: &App, mut answer: impl FnMut(&str, &Value) -> Option<Route> + Send + 'static) {
    let mut state = app.server.state();
    let Some(mut scripted) = state.rooms_api.take() else {
        panic!("no scripted server");
    };
    state.rooms_api = Some(Box::new(move |line: &str, body: &Value| {
        let scripted = scripted(line, body);
        answer(line, body).or(scripted)
    }));
}

fn refused() -> Option<Route> {
    Some(Route::with_status(
        "400 Bad Request",
        json!({ "errcode": "M_UNKNOWN", "error": "refused" }),
    ))
}

fn not_found() -> Option<Route> {
    Some(Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_NOT_FOUND", "error": "no such delayed event" }),
    ))
}

/// Alice's own sticky membership event `event_id` with `content`.
fn alices_sticky_event(content: &Value, event_id: &str) -> Value {
    json!({
        "type": "org.matrix.msc4143.rtc.member",
        "event_id": event_id,
        "sender": ALICE,
        "origin_server_ts": MilliSecondsSinceUnixEpoch::now(),
        "content": content,
        "msc4354_sticky": { "duration_ms": 3_600_000 },
        "unsigned": { "msc4354_sticky_duration_ttl_ms": 3_600_000 },
    })
}

/// Alice in the call with the member `killed` a killed process left
/// behind, kept with `leaves`.
async fn left_behind_by_a_killed_process(
    test: &str,
    leaves: &[&str],
) -> (App, Arc<Account>, Heard) {
    let (app, account, heard) = in_room(test, open_slot(), STICKY, 0).await;
    let Some(session) = account.session() else {
        panic!("signed out");
    };
    let kept = calls_handover::Handover {
        member_id: "killed".to_owned(),
        delay_ids: leaves.iter().map(|leave| (*leave).to_owned()).collect(),
    };
    calls_handover::keep(&session, &room(), Some(kept)).await;
    let killed = alices_sticky_membership(&account, "killed", "$killed");
    app.sync_rooms(json!({ ROOM: { "timeline": [killed] } }))
        .await;
    (app, account, heard)
}

async fn kept_for_the_next_process(account: &Arc<Account>) -> Option<calls_handover::Handover> {
    let Some(session) = account.session() else {
        panic!("signed out");
    };
    calls_handover::left_behind(&session, &room()).await
}

/// A leave of the member taken over that the server wouldn't call off may
/// still end the membership: it is kept for the next process, and it ending
/// the membership is the device's own leave, which it joins again after.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_taken_over_leave_that_could_not_be_called_off_counts_as_the_devices_own() {
    let (app, account, mut heard) =
        left_behind_by_a_killed_process("calls-take-over-uncancelled", &["killed-leave"]).await;
    let restarts = AtomicUsize::new(0);
    let cancels = AtomicUsize::new(0);
    answering(&app, move |line, _| {
        if line.contains("/killed-leave/restart") && restarts.fetch_add(1, Ordering::Relaxed) > 0 {
            return not_found();
        }
        if line.contains("/killed-leave/cancel") {
            return match cancels.fetch_add(1, Ordering::Relaxed) {
                0 => refused(),
                _ => not_found(),
            };
        }
        None
    });

    let joined = join_call(&account, ROOM, CallIntentData::Video).await;

    assert!(joined.is_ok(), "{joined:?}");
    heard.next("/killed-leave/restart").await;
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    assert_eq!(
        kept_for_the_next_process(&account).await,
        Some(calls_handover::Handover {
            member_id: "killed".to_owned(),
            delay_ids: vec!["d0".to_owned(), "killed-leave".to_owned()],
        })
    );
    let (_, join) = requests(&app, "/send/org.matrix.msc4143.rtc.member/").remove(0);
    app.sync_rooms(json!({ ROOM: { "timeline": [alices_sticky_event(&join, "$sticky0")] } }))
        .await;
    app.heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "call_session" && heard.data["participants"][0]["isOwnDevice"] == true
            })
        })
        .await;
    let leave = json!({
        "member": { "id": "killed", "membership": "leave" },
        "msc4354_sticky_key": "killed",
    });

    app.sync_rooms(json!({ ROOM: { "timeline": [alices_sticky_event(&leave, "$left")] } }))
        .await;

    heard.next("/killed-leave/restart").await;
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    let (_, again) = &requests(&app, "/send/org.matrix.msc4143.rtc.member/")[1];
    assert_eq!(again["member"]["id"], "killed");
    assert_ne!(again["member"]["membership"], "leave");
}

/// A leave of the member taken over that is gone by the time it would be
/// called off may have been sent after the membership went out, ending it:
/// the membership goes out once more.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_taken_over_leave_gone_when_called_off_has_the_membership_sent_again() {
    let (app, account, mut heard) =
        left_behind_by_a_killed_process("calls-take-over-gone-leave", &["handed-leave"]).await;
    answering(&app, |line, _| {
        line.contains("/handed-leave/cancel")
            .then(not_found)
            .flatten()
    });

    let joined = join_call(&account, ROOM, CallIntentData::Video).await;

    assert!(joined.is_ok(), "{joined:?}");
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    let sent = requests(&app, "/send/org.matrix.msc4143.rtc.member/");
    assert_eq!(sent[0].1["member"]["id"], "killed");
    assert_eq!(sent[1].1["member"]["id"], "killed");
    assert_ne!(sent[1].1["member"]["membership"], "leave");
}

/// A member left behind that can't be taken over is no reason to join as
/// another beside it, which would get the media keys of the device: the
/// join fails, and the next one tries again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_left_behind_that_cannot_be_taken_over_fails_the_join() {
    let (app, account, _heard) =
        left_behind_by_a_killed_process("calls-take-over-refused", &["killed-leave"]).await;
    answering(&app, |line, _| {
        line.contains("/killed-leave/restart")
            .then(refused)
            .flatten()
    });

    let joined = join_call(&account, ROOM, CallIntentData::Video).await;

    assert!(joined.is_err(), "{joined:?}");
    assert!(requests(&app, "/send/org.matrix.msc4143.rtc.member/").is_empty());
    assert!(requests(&app, "/delayed_event/").is_empty());
    assert_eq!(
        kept_for_the_next_process(&account).await,
        Some(calls_handover::Handover {
            member_id: "killed".to_owned(),
            delay_ids: vec!["killed-leave".to_owned()],
        })
    );
}

/// A leave that didn't go out leaves the membership in the call: the next
/// process needs it to take the member over.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_membership_that_could_not_leave_is_kept_for_the_next_process() {
    let (app, account, mut heard) = in_room("calls-leave-failed", open_slot(), STICKY, 0).await;
    answering(&app, |line, body| {
        let leaving = line.contains("/send/org.matrix.msc4143.rtc.member/")
            && body["member"]["membership"] == "leave";
        (leaving || line.contains("/d0/send"))
            .then(refused)
            .flatten()
    });
    let joined = join_call(&account, ROOM, CallIntentData::Video).await;
    assert!(joined.is_ok(), "{joined:?}");
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    let (_, join) = requests(&app, "/send/org.matrix.msc4143.rtc.member/").remove(0);
    let member_id = join["member"]["id"].as_str().unwrap_or_default().to_owned();

    let left = leave_call(&account, ROOM).await;

    assert!(left.is_ok(), "{left:?}");
    assert!(!requests(&app, "/d0/send").is_empty());
    assert_eq!(
        kept_for_the_next_process(&account).await,
        Some(calls_handover::Handover {
            member_id,
            delay_ids: vec!["d0".to_owned()],
        })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn where_events_are_sticky_the_membership_is_one_and_leaving_says_so() {
    let (app, account, mut heard) = in_room("calls-sticky", open_slot(), STICKY, 0).await;
    let device = device_of(&account);

    let joined = join_call(&account, ROOM, CallIntentData::Audio).await;

    assert!(joined.is_ok(), "{joined:?}");
    heard
        .next("/delayed_event/org.matrix.msc4143.rtc.member")
        .await;
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    let (_, join) = &requests(&app, "/send/org.matrix.msc4143.rtc.member/")[0];
    let member_id = join["member"]["id"].as_str().unwrap_or_default().to_owned();
    assert!(!member_id.is_empty());
    assert_eq!(join["member"]["device_id"], device);
    assert_eq!(join["msc4354_sticky_key"], member_id);
    assert_eq!(join["application"]["m.call.intent"], "audio");
    assert!(requests(&app, "/state/org.matrix.msc3401.call.member/").is_empty());

    let left = leave_call(&account, ROOM).await;

    assert!(left.is_ok());
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    let cancelled = heard.next("/delayed_events/").await;
    assert!(cancelled.contains("/d0/cancel"), "{cancelled}");
    let (_, leave) = &requests(&app, "/send/org.matrix.msc4143.rtc.member/")[1];
    assert_eq!(
        leave["member"],
        json!({ "id": member_id, "membership": "leave" })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_does_not_make_the_membership_sticky_gets_a_state_one_from_then_on() {
    let refusing = Offered {
        honours_sticky: false,
        ..STICKY
    };
    let (app, account, mut heard) = in_room("calls-not-sticky", open_slot(), refusing, 0).await;

    let joined = join_call(&account, ROOM, CallIntentData::Video).await;

    assert!(joined.is_ok(), "{joined:?}");
    heard.next("/send/org.matrix.msc4143.rtc.member/").await;
    let cancelled = heard.next("/delayed_events/").await;
    assert!(cancelled.contains("/d0/cancel"), "{cancelled}");
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    let data = session(&account).await;
    assert_eq!(
        data.capabilities
            .map(|capabilities| capabilities.sticky_membership),
        Some(false)
    );
    assert!(leave_call(&account, ROOM).await.is_ok());
    heard.next("/d1/send").await;

    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );

    heard.next("/state/org.matrix.msc3401.call.member/").await;
    assert_eq!(
        requests(&app, "/send/org.matrix.msc4143.rtc.member/").len(),
        1
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn without_delayed_events_a_call_still_works_and_leaving_empties_the_membership() {
    let no_delays = Offered {
        delayed: false,
        ..STATE_ONLY
    };
    let (app, account, mut heard) = in_room("calls-no-delay", open_slot(), no_delays, 0).await;

    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    assert!(requests(&app, "/delayed_event").is_empty());
    let data = session(&account).await;
    assert_eq!(
        data.capabilities
            .map(|capabilities| capabilities.delayed_leave),
        Some(false)
    );

    assert!(leave_call(&account, ROOM).await.is_ok());

    heard.next("/state/org.matrix.msc3401.call.member/").await;
    let memberships = requests(&app, "/state/org.matrix.msc3401.call.member/");
    assert_eq!(memberships[1].1, json!({}));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_leave_the_server_sent_in_the_meantime_has_the_device_join_again() {
    let quick = Offered {
        max_delay_ms: Some(200),
        ..STATE_ONLY
    };
    let (_app, account, mut heard) = in_room("calls-lost", open_slot(), quick, 1).await;

    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;

    let restart = heard.next("/delayed_events/").await;
    assert!(restart.contains("/d0/restart"), "{restart}");
    let cancelled = heard.next("/delayed_events/").await;
    assert!(cancelled.contains("/d0/cancel"), "{cancelled}");
    heard.next("/delayed_event/").await;
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    let restarted = heard.next("/delayed_events/").await;
    assert!(restarted.contains("/d1/restart"), "{restarted}");
    assert_eq!(session(&account).await.own.state, OwnCallStateData::Joined);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn logging_out_leaves_the_call_before_the_session_ends() {
    let (app, account, mut heard) = in_room("calls-logout", open_slot(), STATE_ONLY, 0).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;

    app.manager.logout(&app.issued()).await;

    let left = heard.next("/delayed_events/").await;
    assert!(left.contains("/d0/send"), "{left}");
    heard.next("/logout").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn quitting_leaves_the_calls_of_every_account() {
    let (app, account, mut heard) = in_room("calls-quit", open_slot(), STATE_ONLY, 0).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;

    app.manager.leave_all_calls().await;

    let left = heard.next("/delayed_events/").await;
    assert!(left.contains("/d0/send"), "{left}");
    assert_eq!(session(&account).await.own.state, OwnCallStateData::Idle);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn ending_the_account_leaves_its_calls() {
    let (app, account, mut heard) = in_room("calls-end", open_slot(), STATE_ONLY, 0).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;

    app.manager.shutdown().await;

    let left = heard.next("/delayed_events/").await;
    assert!(left.contains("/d0/send"), "{left}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_without_a_slot_takes_no_new_call_but_one_going_on() {
    let (app, account, _heard) = in_room(
        "calls-no-slot",
        vec![power_levels(json!({ ALICE: 100 }))],
        STATE_ONLY,
        0,
    )
    .await;

    let started = join_call(&account, ROOM, CallIntentData::Video).await;

    assert_eq!(
        started.err().map(|error| error.code),
        Some(ErrorCode::Forbidden)
    );
    let bobs = json!({
        "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "BOBDEV",
        "membershipID": format!("{BOB}:BOBDEV"), "expires": 14_400_000,
        "created_ts": MilliSecondsSinceUnixEpoch::now(),
        "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
        "foci_preferred": [{ "type": "livekit", "livekit_service_url": SERVICE }],
    });
    let mut bobs = state_event(CALL_MEMBER_TYPE, &format!("_{BOB}_BOBDEV_m.call"), bobs);
    bobs["sender"] = json!(BOB);
    app.sync_rooms(json!({ ROOM: { "required_state": [bobs], "timeline": [] } }))
        .await;
    let data = session(&account).await;
    assert_eq!(data.participants.len(), 1);
    assert!(data.can_join);

    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
}

const CALL_MEMBER_TYPE: &str = "org.matrix.msc3401.call.member";

#[tokio::test(crate = "crate::testing::scoped")]
async fn moderators_open_the_slot_and_members_may_not() {
    let (app, account, _heard) = in_room(
        "calls-open-slot",
        vec![power_levels(json!({ ALICE: 50, BOB: 0 }))],
        STATE_ONLY,
        0,
    )
    .await;
    let data = session(&account).await;
    assert_eq!(data.slot.status, meteor_dto::CallSlotStatusData::Absent);
    assert!(data.slot.can_open);

    assert!(open_call_slot(&account, ROOM).await.is_ok());

    let (line, slot) = &requests(&app, "/state/org.matrix.msc4143.rtc.slot/")[0];
    assert!(line.contains("m.call%23ROOM"), "{line}");
    assert_eq!(slot, &open_slot_content(false));
    let data = session(&account).await;
    assert_eq!(data.slot.status, meteor_dto::CallSlotStatusData::Open);
    assert!(!data.slot.can_open);
    assert!(data.can_join);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_below_the_state_level_sees_the_slot_closed_to_them() {
    let (app, account, _heard) = in_room(
        "calls-member-slot",
        vec![power_levels(json!({ BOB: 100 }))],
        STATE_ONLY,
        0,
    )
    .await;

    let data = session(&account).await;

    assert!(!data.slot.can_open);
    assert!(!data.can_join);
    let opened = open_call_slot(&account, ROOM).await;
    assert_eq!(
        opened.err().map(|error| error.code),
        Some(ErrorCode::Forbidden)
    );
    assert!(requests(&app, "/state/org.matrix.msc4143.rtc.slot/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_watched_call_is_told_of_as_the_device_joins() {
    let (app, account, mut heard) = in_room("calls-told", open_slot(), STATE_ONLY, 0).await;
    assert_eq!(session(&account).await.own.state, OwnCallStateData::Idle);

    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;

    app.heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "call_session"
                    && heard.data["own"]["state"] == "joined"
                    && heard.data["participants"][0]["isOwnDevice"] == true
            })
        })
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_room_takes_no_call_in_a_slot_without_encryption_until_reopened() {
    let (app, account, _heard) =
        in_a_room("calls-unencrypted-slot", open_slot(), STATE_ONLY, 0, true).await;
    let bobs = json!({
        "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "BOBDEV",
        "membershipID": format!("{BOB}:BOBDEV"), "expires": 14_400_000,
        "created_ts": MilliSecondsSinceUnixEpoch::now(),
        "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
        "foci_preferred": [{ "type": "livekit", "livekit_service_url": SERVICE }],
    });
    let mut bobs = state_event(CALL_MEMBER_TYPE, &format!("_{BOB}_BOBDEV_m.call"), bobs);
    bobs["sender"] = json!(BOB);
    app.sync_rooms(json!({ ROOM: { "required_state": [bobs], "timeline": [] } }))
        .await;

    let data = session(&account).await;

    assert_eq!(
        data.slot.status,
        meteor_dto::CallSlotStatusData::EncryptionMissing
    );
    assert!(data.participants.is_empty());
    assert!(!data.can_join);
    assert!(
        data.slot.can_open,
        "Alice may open it again with encryption"
    );
    let joined = join_call(&account, ROOM, CallIntentData::Video).await;
    assert_eq!(
        joined.err().map(|error| error.code),
        Some(ErrorCode::Forbidden)
    );
    assert!(requests(&app, "/state/org.matrix.msc3401.call.member/").is_empty());

    assert!(open_call_slot(&account, ROOM).await.is_ok());

    let (_, slot) = &requests(&app, "/state/org.matrix.msc4143.rtc.slot/")[0];
    assert_eq!(slot, &open_slot_content(true));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_slot_of_an_unknown_encryption_takes_no_call_in_any_room() {
    let unknown = state_event(
        RTC_SLOT,
        "m.call#ROOM",
        json!({
            "status": "open",
            "application": { "type": "m.call" },
            "encryption": { "type": "org.example.other" },
        }),
    );
    let (app, account, _heard) = in_room(
        "calls-unknown-encryption",
        vec![unknown, power_levels(json!({ ALICE: 100 }))],
        STATE_ONLY,
        0,
    )
    .await;

    let data = session(&account).await;

    assert_eq!(
        data.slot.status,
        meteor_dto::CallSlotStatusData::UnknownEncryption
    );
    assert!(!data.can_join);
    assert!(!data.slot.can_open);
    assert!(data.media_encrypted);
    let joined = join_call(&account, ROOM, CallIntentData::Video).await;
    assert_eq!(
        joined.err().map(|error| error.code),
        Some(ErrorCode::Forbidden)
    );
    assert!(requests(&app, "/state/org.matrix.msc3401.call.member/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn hanging_up_while_the_join_asks_the_server_publishes_nothing() {
    let (app, account, _heard) = in_room("calls-early-leave", open_slot(), STATE_ONLY, 0).await;
    let asking = app.server.requests.hold("/rtc/transports");
    let joining = {
        let account = account.clone();
        tokio::spawn(async move { join_call(&account, ROOM, CallIntentData::Video).await })
    };
    asking.until_arrived().await;
    let Some(calls) = account.session() else {
        panic!("signed out");
    };
    assert_eq!(
        calls.calls.own_status(&room()).map(|status| status.state),
        Some(OwnCallStateData::Joining)
    );

    assert!(leave_call(&account, ROOM).await.is_ok());
    asking.release();

    let joined = match joining.await {
        Ok(joined) => joined,
        Err(error) => panic!("{error}"),
    };
    assert_eq!(
        joined.err().map(|error| error.code),
        Some(ErrorCode::Cancelled)
    );
    assert!(requests(&app, "/delayed_event").is_empty());
    assert!(requests(&app, "/state/org.matrix.msc3401.call.member/").is_empty());
    assert_eq!(session(&account).await.own.state, OwnCallStateData::Idle);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn switching_away_while_the_join_asks_the_server_publishes_nothing() {
    let (app, account, _heard) = in_room("calls-early-quit", open_slot(), STATE_ONLY, 0).await;
    let asking = app.server.requests.hold("/rtc/transports");
    let joining = {
        let account = account.clone();
        tokio::spawn(async move { join_call(&account, ROOM, CallIntentData::Video).await })
    };
    asking.until_arrived().await;

    app.manager.leave_all_calls().await;
    asking.release();

    let joined = match joining.await {
        Ok(joined) => joined,
        Err(error) => panic!("{error}"),
    };
    assert_eq!(
        joined.err().map(|error| error.code),
        Some(ErrorCode::Cancelled)
    );
    assert!(requests(&app, "/delayed_event").is_empty());
    assert!(requests(&app, "/state/org.matrix.msc3401.call.member/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_leave_is_restarted_while_the_membership_is_still_on_its_way() {
    let quick = Offered {
        max_delay_ms: Some(200),
        ..STATE_ONLY
    };
    let (app, account, mut heard) = in_room("calls-slow-join", open_slot(), quick, 0).await;
    let publishing = app
        .server
        .requests
        .hold("/state/org.matrix.msc3401.call.member/");
    let joining = {
        let account = account.clone();
        tokio::spawn(async move { join_call(&account, ROOM, CallIntentData::Video).await })
    };
    publishing.until_arrived().await;

    let restart = heard.next("/delayed_events/").await;

    assert!(restart.contains("/d0/restart"), "{restart}");
    publishing.release();
    assert!(matches!(joining.await, Ok(Ok(()))));
}

/// The app connects to the SFU URL that was checked, as it was parsed, not
/// to the text the server sent, which Dart could read another host out of.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_app_is_handed_the_sfu_url_as_it_was_checked() {
    let homeserver_sfu = Offered {
        homeserver_sfu: true,
        ..STATE_ONLY
    };
    let (_app, account, mut heard) =
        in_room("calls-token-url", open_slot(), homeserver_sfu, 0).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;

    let token = call_livekit_token(&account, ROOM).await;

    let answer = token.map(|token| serde_json::to_value(token).ok());
    let url = answer.map(|answer| answer.map(|answer| answer["url"].clone()));
    assert_eq!(url.ok().flatten(), Some(json!(format!("{SFU}/"))));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_leave_is_restarted_while_the_sfu_takes_its_time_to_take_it_over() {
    let quick = Offered {
        max_delay_ms: Some(200),
        homeserver_sfu: true,
        ..STATE_ONLY
    };
    let (app, account, mut heard) = in_room("calls-slow-delegate", open_slot(), quick, 0).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    let delegating = app.server.requests.hold("/delegate_delayed_leave");
    let connected = {
        let account = account.clone();
        tokio::spawn(async move { call_media_connected(&account, ROOM).await })
    };
    delegating.until_arrived().await;
    let restarts_before = requests(&app, "/d0/restart").len();

    loop {
        let restart = heard.next("/delayed_events/").await;
        if restart.contains("/d0/restart") && requests(&app, "/d0/restart").len() > restarts_before
        {
            break;
        }
    }

    delegating.release();
    assert!(matches!(connected.await, Ok(Ok(()))));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_sfu_takes_over_a_leave_of_the_delay_msc4195_asks_for() {
    let homeserver_sfu = Offered {
        homeserver_sfu: true,
        ..STATE_ONLY
    };
    let (app, account, mut heard) = in_room("calls-delegate", open_slot(), homeserver_sfu, 0).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;

    let connected = call_media_connected(&account, ROOM).await;

    assert!(connected.is_ok(), "{connected:?}");
    heard.next("/delayed_event/").await;
    heard.next("/delegate_delayed_leave").await;
    let scheduled = requests(&app, "/delayed_event/");
    assert_eq!(scheduled[0].1["delay_ms"], 20_000);
    assert_eq!(scheduled[1].1["delay_ms"], 3_600_000);
    assert_eq!(scheduled[1].1["state_key"], scheduled[0].1["state_key"]);
    let (_, delegation) = &requests(&app, "/delegate_delayed_leave")[0];
    assert_eq!(delegation["delay_id"], "d1");
    let cancelled = heard.next("/delayed_events/").await;
    assert!(cancelled.contains("/d0/cancel"), "{cancelled}");

    assert!(leave_call(&account, ROOM).await.is_ok());

    let sent = heard.next("/delayed_events/").await;
    assert!(sent.contains("/d1/send"), "{sent}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_closing_slot_ends_the_call() {
    let (app, account, mut heard) = in_room("calls-slot-closes", open_slot(), STATE_ONLY, 0).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    sync_published_membership(&app, &account).await;

    let closed = state_event(
        RTC_SLOT,
        "m.call#ROOM",
        json!({ "status": "closed", "application": { "type": "m.call" } }),
    );
    app.sync_rooms(json!({ ROOM: { "required_state": [closed], "timeline": [] } }))
        .await;

    let left = heard.next("/delayed_events/").await;
    assert!(left.contains("/d0/send"), "{left}");
    app.heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "call_session"
                    && heard.data["own"]["state"] == "ended"
                    && heard.data["own"]["endReason"] == "slotClosed"
                    && heard.data["slot"]["status"] == "closed"
            })
        })
        .await;
    let data = session(&account).await;
    assert_eq!(data.own.state, OwnCallStateData::Ended);
    assert_eq!(
        data.own.end_reason,
        Some(meteor_dto::CallEndReasonData::SlotClosed)
    );
    assert!(data.participants.is_empty());
    let token = call_livekit_token(&account, ROOM).await;
    assert_eq!(
        token.err().map(|error| error.code),
        Some(ErrorCode::NotFound)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_membership_ended_elsewhere_stays_ended() {
    let (app, account, mut heard) =
        in_room("calls-ended-elsewhere", open_slot(), STATE_ONLY, 0).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    sync_published_membership(&app, &account).await;
    app.heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "call_session" && heard.data["participants"][0]["isOwnDevice"] == true
            })
        })
        .await;

    sync_own_membership(&app, &account, json!({})).await;

    let asked = heard.next("/delayed_events/").await;
    assert!(asked.contains("/d0/restart"), "{asked}");
    let cancelled = heard.next("/delayed_events/").await;
    assert!(cancelled.contains("/d0/cancel"), "{cancelled}");
    until_own_state(&app, "ended").await;
    let data = session(&account).await;
    assert_eq!(
        data.own.end_reason,
        Some(meteor_dto::CallEndReasonData::RemovedElsewhere)
    );
    assert!(data.can_join);
    assert_eq!(requests(&app, "/delayed_event/").len(), 1);
    assert_eq!(
        requests(&app, "/state/org.matrix.msc3401.call.member/").len(),
        1
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_membership_its_own_leave_ended_is_published_again() {
    let (app, account, mut heard) =
        in_room("calls-own-leave-sent", open_slot(), STATE_ONLY, 1).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    sync_published_membership(&app, &account).await;
    app.heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "call_session" && heard.data["participants"][0]["isOwnDevice"] == true
            })
        })
        .await;

    sync_own_membership(&app, &account, json!({})).await;

    let asked = heard.next("/delayed_events/").await;
    assert!(asked.contains("/d0/restart"), "{asked}");
    heard.next("/delayed_event/").await;
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    assert_eq!(session(&account).await.own.state, OwnCallStateData::Joined);
}

/// The media leaving the SFU first sends the leave the JWT service holds, so
/// the membership can go missing while the device is leaving: it must not
/// come back before the leave.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_membership_gone_while_leaving_is_not_published_again() {
    let (app, account, mut heard) = in_room("calls-gone-leaving", open_slot(), STATE_ONLY, 1).await;
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    sync_published_membership(&app, &account).await;
    app.heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "call_session" && heard.data["participants"][0]["isOwnDevice"] == true
            })
        })
        .await;
    let asking = app.server.requests.hold("/d0/restart");

    sync_own_membership(&app, &account, json!({})).await;
    asking.until_arrived().await;
    let Some(session) = account.session() else {
        panic!("signed out");
    };
    let Some(control) = session.calls.keeper_of(&room()) else {
        panic!("no keeper");
    };
    let (left, left_rx) = oneshot::channel();
    assert!(control.send(Control::Leave(left)).is_ok());
    asking.release();
    assert!(left_rx.await.is_ok());

    assert_eq!(requests(&app, "/delayed_event/").len(), 1);
    assert_eq!(
        requests(&app, "/state/org.matrix.msc3401.call.member/").len(),
        1
    );
    assert_eq!(requests(&app, "/d0/send").len(), 1);
    assert_eq!(
        session.calls.own_status(&room()).map(|status| status.state),
        None
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_hot_restart_tells_the_calls_again() {
    let (app, account, _heard) = in_room("calls-hot-restart", open_slot(), STATE_ONLY, 0).await;
    let told = session(&account).await;
    let before = app.heard.named("call_session").len();

    app.manager.configure(app.dir.to_path_buf()).await;

    app.heard
        .until(|heard| {
            heard
                .iter()
                .filter(|heard| heard.name == "call_session")
                .count()
                > before
        })
        .await;
    let again = app.heard.named("call_session");
    let told = match serde_json::to_value(&told) {
        Ok(told) => told,
        Err(error) => panic!("{error}"),
    };
    assert_eq!(again.last(), Some(&told));
}

fn bobs_membership() -> Value {
    let content = json!({
        "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "BOBDEV",
        "membershipID": format!("{BOB}:BOBDEV"), "expires": 14_400_000,
        "created_ts": MilliSecondsSinceUnixEpoch::now(),
        "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
        "foci_preferred": [{ "type": "livekit", "livekit_service_url": SERVICE }],
    });
    let mut event = state_event(CALL_MEMBER_TYPE, &format!("_{BOB}_BOBDEV_m.call"), content);
    event["sender"] = json!(BOB);
    event["event_id"] = json!("$bobs-membership");
    event
}

/// Bob in the call again after he hung up, with a membership `event_id`
/// that a new join makes, created later.
fn bobs_membership_again(event_id: &str) -> Value {
    let mut event = bobs_membership();
    event["event_id"] = json!(event_id);
    let created = u64::from(MilliSecondsSinceUnixEpoch::now().get()) + 1;
    event["content"]["created_ts"] = json!(created);
    event
}

fn bob_left() -> Value {
    let mut event = state_event(
        CALL_MEMBER_TYPE,
        &format!("_{BOB}_BOBDEV_m.call"),
        json!({}),
    );
    event["sender"] = json!(BOB);
    event
}

/// Bob's notification of the call he just started, as Element Call sends it.
fn bobs_notification(event_id: &str, notification_type: &str) -> Value {
    let now = MilliSecondsSinceUnixEpoch::now();
    json!({
        "type": "org.matrix.msc4075.rtc.notification",
        "event_id": event_id,
        "sender": BOB,
        "origin_server_ts": now,
        "content": {
            "slot_id": "m.call#ROOM",
            "msc4354_sticky_key": "m.call#ROOM",
            "m.mentions": { "user_ids": [ALICE], "room": true },
            "notification_type": notification_type,
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$bobs-membership" },
            "sender_ts": now,
            "lifetime": 90_000,
            "m.call.intent": "audio",
        },
    })
}

/// Bob's notification that mentions the room alone.
fn bobs_room_notification() -> Value {
    let mut notification = bobs_notification("$ring", "notification");
    notification["content"]["m.mentions"] = json!({ "user_ids": [], "room": true });
    notification
}

/// Alice's device `device` joining or leaving the call with `content` at
/// `at`.
fn alices_membership(device: &str, content: Value, at: &Value) -> Value {
    let mut event = state_event(
        CALL_MEMBER_TYPE,
        &format!("_{ALICE}_{device}_m.call"),
        content,
    );
    event["origin_server_ts"] = at.clone();
    event
}

/// The calls ringing as worked out right now.
async fn ringing_now(account: &Account) -> Vec<IncomingCallData> {
    let session = match session_of(account) {
        Ok(session) => session,
        Err(error) => panic!("{}", error.message),
    };
    match publish_incoming_calls(account, &session, None).await {
        Ok(calls) => calls,
        Err(error) => panic!("{}", error.message),
    }
}

fn direct_with_bob() -> Value {
    json!({ "account_data": { "global": [{
        "type": "m.direct",
        "content": { BOB: [ROOM] },
    }] } })
}

async fn ringing(app: &App, ringing: bool) -> Value {
    let last_told = |heard: &[Told]| {
        heard
            .iter()
            .rev()
            .find(|heard| heard.name == "incoming_calls")
            .map(|heard| heard.data.clone())
    };
    app.heard
        .until(|heard| {
            last_told(heard).is_some_and(|calls| {
                calls
                    .as_array()
                    .is_some_and(|calls| calls.is_empty() != ringing)
            })
        })
        .await;
    let Some(last) = last_told(&app.heard.all()) else {
        panic!("never told of incoming calls");
    };
    last
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn starting_a_call_in_a_direct_chat_rings_the_other() {
    let (app, account, mut heard) = in_room("calls-ring-dm", open_slot(), STATE_ONLY, 0).await;
    app.sync_response(json!({}), direct_with_bob()).await;

    let joined = join_call(&account, ROOM, CallIntentData::Video).await;

    assert!(joined.is_ok(), "{joined:?}");
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    heard
        .next("/send/org.matrix.msc4075.rtc.notification/")
        .await;
    let (line, content) = &requests(&app, "/send/org.matrix.msc4075.rtc.notification/")[0];
    assert!(!line.contains("sticky_duration"), "{line}");
    let sender_ts = content["sender_ts"].as_u64().unwrap_or_default();
    assert!(sender_ts > 0);
    assert_eq!(
        content,
        &json!({
            "slot_id": "m.call#ROOM",
            "msc4354_sticky_key": "m.call#ROOM",
            "notification_type": "ring",
            "m.mentions": { "user_ids": [BOB], "room": true },
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$state" },
            "sender_ts": sender_ts,
            "lifetime": 90_000,
            "m.call.intent": "video",
        })
    );
}

/// The last ring of Alice's own call the session told of, once one
/// `in_state`.
async fn own_ring(app: &App, in_state: &str) -> Value {
    let last_ring = |heard: &[Told]| {
        heard
            .iter()
            .rev()
            .find(|heard| heard.name == "call_session")
            .map(|heard| heard.data["ring"].clone())
    };
    app.heard
        .until(|heard| last_ring(heard).is_some_and(|ring| ring["state"] == in_state))
        .await;
    let Some(ring) = last_ring(&app.heard.all()) else {
        panic!("never told of the call");
    };
    ring
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_ring_of_a_direct_chat_is_declined_once_the_other_declines_it() {
    let (app, account, mut heard) =
        in_room("calls-ring-declined", open_slot(), STATE_ONLY, 0).await;
    app.sync_response(json!({}), direct_with_bob()).await;

    let joined = join_call(&account, ROOM, CallIntentData::Audio).await;

    assert!(joined.is_ok(), "{joined:?}");
    heard
        .next("/send/org.matrix.msc4075.rtc.notification/")
        .await;
    let ring = own_ring(&app, "ringing").await;
    let sent_ts = requests(&app, "/send/org.matrix.msc4075.rtc.notification/")[0].1["sender_ts"]
        .as_u64()
        .unwrap_or_default();
    assert_eq!(ring["expiresAtMillis"].as_u64(), Some(sent_ts + 90_000));
    let decline = |event_id: &str, notification: &Value| {
        json!({
            "type": "org.matrix.msc4310.rtc.decline",
            "event_id": event_id,
            "sender": BOB,
            "origin_server_ts": MilliSecondsSinceUnixEpoch::now(),
            "msc4354_sticky": { "duration_ms": 120_000 },
            "unsigned": { "msc4354_sticky_duration_ttl_ms": 120_000 },
            "content": {
                "m.relates_to": { "rel_type": "m.reference", "event_id": notification },
                "msc4354_sticky_key": notification,
            },
        })
    };
    app.sync_rooms(json!({ ROOM: { "timeline": [decline("$other", &json!("$elsewhere"))] } }))
        .await;
    assert_eq!(
        session(&account).await.ring.map(|ring| ring.state),
        Some(OutgoingRingStateData::Ringing)
    );

    app.sync_rooms(json!({ ROOM: { "timeline": [decline("$declined", &ring["eventId"])] } }))
        .await;

    let declined = own_ring(&app, "declined").await;
    assert_eq!(declined["eventId"], ring["eventId"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_calls_this_device_is_in_are_told_for_a_user_interface_coming_back() {
    let (app, account, mut heard) = in_room("calls-own", open_slot(), STATE_ONLY, 0).await;
    assert_eq!(own_calls(&account).await.ok(), Some(Vec::new()));

    let joined = join_call(&account, ROOM, CallIntentData::Audio).await;
    assert!(joined.is_ok(), "{joined:?}");
    heard.next("/state/org.matrix.msc3401.call.member/").await;

    let own = own_calls(&account).await.unwrap_or_default();
    assert_eq!(
        own.iter()
            .map(|call| call.room_id.as_str())
            .collect::<Vec<_>>(),
        [ROOM]
    );
    assert!(matches!(
        own[0].own.state,
        OwnCallStateData::Joining | OwnCallStateData::Joined
    ));

    assert!(leave_call(&account, ROOM).await.is_ok());
    assert_eq!(own_calls(&account).await.ok(), Some(Vec::new()));
    drop(app);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answered_ring_does_not_end_a_call_that_outlasts_it() {
    let (app, account, mut heard) =
        in_room("calls-ring-answered", open_slot(), STATE_ONLY, 0).await;
    app.sync_response(json!({}), direct_with_bob()).await;
    let joined = join_call(&account, ROOM, CallIntentData::Audio).await;
    assert!(joined.is_ok(), "{joined:?}");
    heard
        .next("/send/org.matrix.msc4075.rtc.notification/")
        .await;
    own_ring(&app, "ringing").await;

    app.sync_rooms(json!({ ROOM: { "required_state": [bobs_membership()], "timeline": [] } }))
        .await;
    assert!(session(&account).await.ring.is_none());
    match session_of(&account) {
        Ok(session) => session.calls.outlive_own_ring(&room()),
        Err(error) => panic!("{}", error.message),
    }
    app.sync_rooms(json!({ ROOM: { "required_state": [bob_left()], "timeline": [] } }))
        .await;

    let after = session(&account).await;
    assert!(after.participants.iter().all(|p| p.user_id != BOB));
    assert!(matches!(
        after.own.state,
        OwnCallStateData::Joining | OwnCallStateData::Joined
    ));
    assert!(after.ring.is_none(), "{:?}", after.ring);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn starting_a_call_in_a_group_room_notifies_the_others_stickily() {
    let (app, account, mut heard) = in_room("calls-ring-group", open_slot(), STICKY, 0).await;

    let joined = join_call(&account, ROOM, CallIntentData::Audio).await;

    assert!(joined.is_ok(), "{joined:?}");
    heard
        .next("/send/org.matrix.msc4075.rtc.notification/")
        .await;
    let (line, content) = &requests(&app, "/send/org.matrix.msc4075.rtc.notification/")[0];
    assert!(line.contains("sticky_duration_ms=110000"), "{line}");
    assert_eq!(content["notification_type"], "notification");
    assert_eq!(
        content["m.mentions"],
        json!({ "user_ids": [], "room": true })
    );
    assert_eq!(content["m.relates_to"]["event_id"], "$sticky0");
    assert_eq!(content["m.call.intent"], "audio");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn joining_a_call_going_on_rings_nobody() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, mut heard) = in_room("calls-ring-ongoing", state, STATE_ONLY, 0).await;
    app.sync_response(json!({}), direct_with_bob()).await;

    let joined = join_call(&account, ROOM, CallIntentData::Video).await;

    assert!(joined.is_ok(), "{joined:?}");
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    assert!(leave_call(&account, ROOM).await.is_ok());
    heard.next("/delayed_events/").await;
    assert!(requests(&app, "/send/org.matrix.msc4075.rtc.notification/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_rings_until_declined_and_the_decline_references_it() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, _heard) = in_room("calls-ring-decline", state, STATE_ONLY, 0).await;
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;

    let calls = ringing(&app, true).await;

    assert_eq!(calls[0]["roomId"], ROOM);
    assert_eq!(calls[0]["eventId"], "$ring");
    assert_eq!(calls[0]["caller"], BOB);
    assert_eq!(calls[0]["kind"], "ring");
    assert_eq!(calls[0]["intent"], "audio");
    assert!(
        calls[0]["expiresAtMillis"]
            .as_u64()
            .is_some_and(|at| at > 90_000)
    );
    let listed = incoming_calls(&account).await.map(|calls| calls.len());
    assert_eq!(listed.ok(), Some(1));

    let declined = decline_call(&account, ROOM, "$ring").await;

    assert!(declined.is_ok(), "{declined:?}");
    ringing(&app, false).await;
    let (_, content) = &requests(&app, "/send/org.matrix.msc4310.rtc.decline/")[0];
    assert_eq!(
        content,
        &json!({
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$ring" },
            "msc4354_sticky_key": "$ring",
        })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_stops_ringing_once_its_caller_hangs_up() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, _account, _heard) = in_room("calls-ring-hangup", state, STATE_ONLY, 0).await;
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "notification")] } }))
        .await;
    assert_eq!(ringing(&app, true).await[0]["kind"], "notification");

    app.sync_rooms(json!({ ROOM: { "required_state": [bob_left()], "timeline": [] } }))
        .await;

    ringing(&app, false).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_ring_stays_silent_when_its_caller_calls_anew_and_the_new_one_is_declined() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, _heard) = in_room("calls-ring-anew", state, STATE_ONLY, 0).await;
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    assert_eq!(ringing(&app, true).await[0]["eventId"], "$ring");
    app.sync_rooms(json!({ ROOM: { "required_state": [bob_left()], "timeline": [] } }))
        .await;
    ringing(&app, false).await;
    let hung_up = app.heard.all().len();

    app.sync_rooms(json!({ ROOM: {
        "required_state": [bobs_membership_again("$bobs-membership-again")],
        "timeline": [],
    } }))
    .await;

    assert_eq!(ringing_now(&account).await, Vec::new());
    let mut again = bobs_notification("$ring-again", "ring");
    again["content"]["m.relates_to"]["event_id"] = json!("$bobs-membership-again");
    app.sync_rooms(json!({ ROOM: { "timeline": [again] } }))
        .await;
    assert_eq!(ringing(&app, true).await[0]["eventId"], "$ring-again");
    let declined = decline_call(&account, ROOM, "$ring-again").await;
    assert!(declined.is_ok(), "{declined:?}");
    ringing(&app, false).await;
    assert_eq!(ringing_now(&account).await, Vec::new());
    let rang_again: Vec<Value> = app.heard.all()[hung_up..]
        .iter()
        .filter(|heard| heard.name == "incoming_calls")
        .flat_map(|heard| heard.data.as_array().cloned().unwrap_or_default())
        .filter(|call| call["eventId"] == "$ring")
        .collect();
    assert_eq!(rang_again, Vec::<Value>::new());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_ring_goes_on_when_its_caller_renews_the_membership_it_rang_for() {
    let (app, account, _heard) = in_room("calls-ring-renewed", open_slot(), STATE_ONLY, 0).await;
    let mut joined = bobs_membership();
    joined["origin_server_ts"] = json!(MilliSecondsSinceUnixEpoch::now());
    let mut renewed = joined.clone();
    renewed["event_id"] = json!("$bobs-membership-renewed");
    app.sync_rooms(json!({ ROOM: {
        "required_state": [joined.clone()],
        "timeline": [joined, bobs_notification("$ring", "ring")],
    } }))
    .await;
    assert_eq!(ringing(&app, true).await[0]["eventId"], "$ring");

    app.sync_rooms(json!({ ROOM: { "required_state": [renewed.clone()], "timeline": [renewed] } }))
        .await;

    let ringing = ringing_now(&account).await;
    assert_eq!(ringing.len(), 1);
    assert_eq!(ringing[0].event_id, "$ring");
}

/// Bob's membership the ring rang for, which the room holds no more, and the
/// one that renewed it in the call.
fn bobs_renewed_membership() -> (Value, Value) {
    let joined = bobs_membership();
    let mut renewed = joined.clone();
    renewed["event_id"] = json!("$bobs-membership-renewed");
    (joined, renewed)
}

/// The event a request line looks up by its ID.
fn looked_up_event(line: &str) -> Option<String> {
    line.split("/event/")
        .nth(1)
        .and_then(|rest| rest.split([' ', '?']).next())
        .map(|id| id.replace("%24", "$"))
}

fn looks_up_bobs_membership(line: &str) -> bool {
    looked_up_event(line).is_some_and(|event_id| event_id == "$bobs-membership")
}

/// Answers the lookups of `$bobs-membership` with `answer`.
fn answering_lookups(app: &App, mut answer: impl FnMut() -> Route + Send + 'static) {
    answering(app, move |line, _| {
        looks_up_bobs_membership(line).then(&mut answer)
    });
}

/// Returns once no membership is being looked up. A lookup not started yet
/// is not waited for, so callers first see it start: its request arrive, or
/// the ring it is started for.
async fn until_looked_up(account: &Account) {
    let session = match session_of(account) {
        Ok(session) => session,
        Err(error) => panic!("{}", error.message),
    };
    session.calls.ringing.memberships.until_idle().await;
}

fn bobs_message(event_id: &str) -> Value {
    json!({
        "type": "m.room.message",
        "event_id": event_id,
        "sender": BOB,
        "origin_server_ts": MilliSecondsSinceUnixEpoch::now(),
        "content": { "msgtype": "m.text", "body": "Pick up" },
    })
}

fn lookups(app: &App) -> usize {
    app.server
        .requests
        .lines()
        .iter()
        .filter(|line| looks_up_bobs_membership(line))
        .count()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_ring_rings_while_the_membership_it_rang_for_is_looked_up_once() {
    let (joined, renewed) = bobs_renewed_membership();
    let (app, account, _heard) = in_room("calls-ring-lookup", vec![renewed], STATE_ONLY, 0).await;
    answering_lookups(&app, move || Route::ok(joined.clone()));
    let held = app.server.requests.hold("/event/");
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;

    assert_eq!(ringing(&app, true).await[0]["eventId"], "$ring");
    held.until_arrived().await;
    held.release();
    until_looked_up(&account).await;
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_message("$message")] } }))
        .await;

    let ringing = ringing_now(&account).await;
    assert_eq!(ringing.len(), 1);
    assert_eq!(ringing[0].event_id, "$ring");
    assert_eq!(lookups(&app), 1);
}

/// Bob rang before he joined the call he is in, from an earlier join.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_ring_stops_once_the_membership_it_rang_for_turns_out_to_be_of_another_join() {
    let mut ring = bobs_notification("$ring", "ring");
    let (mut joined, mut renewed) = bobs_renewed_membership();
    joined["content"]["created_ts"] = json!(1);
    let sent = u64::from(MilliSecondsSinceUnixEpoch::now().get());
    ring["origin_server_ts"] = json!(sent);
    ring["content"]["sender_ts"] = json!(sent);
    renewed["content"]["created_ts"] = json!(sent + 1);
    let (app, account, _heard) =
        in_room("calls-ring-lookup-other", vec![renewed], STATE_ONLY, 0).await;
    answering_lookups(&app, move || Route::ok(joined.clone()));
    app.sync_rooms(json!({ ROOM: { "timeline": [ring] } }))
        .await;

    ringing(&app, false).await;
    assert_eq!(ringing_now(&account).await, Vec::new());
    assert_eq!(lookups(&app), 1);
}

/// Element Call opened on Bob's device right after his last call there
/// ended rang for that call's membership, after Bob had joined anew.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_ring_sent_after_its_caller_joined_anew_rings_for_that_join() {
    let (mut joined, renewed) = bobs_renewed_membership();
    joined["content"]["created_ts"] = json!(1);
    let (app, account, _heard) =
        in_room("calls-ring-lookup-earlier", vec![renewed], STATE_ONLY, 0).await;
    answering_lookups(&app, move || Route::ok(joined.clone()));
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    assert_eq!(ringing(&app, true).await[0]["eventId"], "$ring");

    until_looked_up(&account).await;
    let ringing = ringing_now(&account).await;
    assert_eq!(ringing.len(), 1);
    assert_eq!(ringing[0].event_id, "$ring");
    assert_eq!(lookups(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_ring_stops_once_the_server_does_not_know_the_membership_it_rang_for() {
    let (_, renewed) = bobs_renewed_membership();
    let (app, account, _heard) =
        in_room("calls-ring-lookup-gone", vec![renewed], STATE_ONLY, 0).await;
    answering_lookups(&app, || {
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_NOT_FOUND", "error": "Event not found." }),
        )
    });
    let held = app.server.requests.hold("/event/");
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    assert_eq!(ringing(&app, true).await[0]["eventId"], "$ring");

    held.release();

    ringing(&app, false).await;
    assert_eq!(ringing_now(&account).await, Vec::new());
    assert_eq!(lookups(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_ring_coming_while_its_membership_is_looked_up_does_not_look_it_up_again() {
    let (joined, renewed) = bobs_renewed_membership();
    let (app, account, _heard) =
        in_room("calls-ring-lookup-again", vec![renewed], STATE_ONLY, 0).await;
    answering_lookups(&app, move || Route::ok(joined.clone()));
    let held = app.server.requests.hold("/event/");
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    held.until_arrived().await;

    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring-again", "ring")] } }))
        .await;

    let rings = ringing_now(&account).await;
    assert_eq!(rings.len(), 1);
    assert_eq!(rings[0].event_id, "$ring-again");
    held.release();
    until_looked_up(&account).await;
    let rings = ringing_now(&account).await;
    assert_eq!(rings.len(), 1);
    assert_eq!(rings[0].event_id, "$ring-again");
    assert_eq!(lookups(&app), 1);
}

fn event_not_found() -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_NOT_FOUND", "error": "Event not found." }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_the_connection_broke_off_is_asked_again_while_its_ring_rings() {
    let (_, renewed) = bobs_renewed_membership();
    let (app, _account, _heard) =
        in_room("calls-ring-lookup-broken", vec![renewed], STATE_ONLY, 0).await;
    let second = HeldAnswers::default();
    let answered = Arc::new(AtomicUsize::new(0));
    answering_lookups(&app, {
        let (answered, second) = (answered.clone(), second.clone());
        move || match answered.fetch_add(1, Ordering::SeqCst) {
            0 => Route::hang_up(),
            _ => event_not_found().held_by(&second),
        }
    });
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    assert_eq!(ringing(&app, true).await[0]["eventId"], "$ring");

    second.until_arrived().await;
    assert_eq!(ringing(&app, true).await[0]["eventId"], "$ring");
    second.release();

    ringing(&app, false).await;
    assert_eq!(lookups(&app), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_is_called_off_once_its_ring_is_declined() {
    let (_, renewed) = bobs_renewed_membership();
    let (app, account, _heard) =
        in_room("calls-ring-lookup-declined", vec![renewed], STATE_ONLY, 0).await;
    answering_lookups(&app, event_not_found);
    let held = app.server.requests.hold("/event/");
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    held.until_arrived().await;

    let declined = decline_call(&account, ROOM, "$ring").await;
    assert!(declined.is_ok(), "{declined:?}");

    held.until_hung_up().await;
    until_looked_up(&account).await;
    ringing(&app, false).await;
    assert_eq!(lookups(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_is_called_off_once_a_new_call_rings_instead() {
    let (_, renewed) = bobs_renewed_membership();
    let (app, account, _heard) =
        in_room("calls-ring-lookup-superseded", vec![renewed], STATE_ONLY, 0).await;
    answering_lookups(&app, event_not_found);
    let held = app.server.requests.hold("/event/");
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    held.until_arrived().await;

    let mut again = bobs_notification("$ring-again", "ring");
    again["content"]["m.relates_to"]["event_id"] = json!("$bobs-membership-renewed");
    app.sync_rooms(json!({ ROOM: { "timeline": [again] } }))
        .await;

    held.until_hung_up().await;
    let rings = ringing_now(&account).await;
    assert_eq!(rings.len(), 1);
    assert_eq!(rings[0].event_id, "$ring-again");
    assert_eq!(lookups(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_waiting_out_a_rate_limit_is_called_off_once_the_room_is_left() {
    let (_, renewed) = bobs_renewed_membership();
    let (app, account, _heard) =
        in_room("calls-ring-lookup-limited", vec![renewed], STATE_ONLY, 0).await;
    let limited = HeldAnswers::default();
    answering_lookups(&app, {
        let limited = limited.clone();
        move || {
            Route::with_status(
                "429 Too Many Requests",
                json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "Too many requests", "retry_after_ms": 3_600_000 }),
            )
            .held_by(&limited)
        }
    });
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    limited.until_arrived().await;
    limited.release();

    app.sync_rooms(json!({ ROOM: {
        "required_state": [member(ALICE, "leave", None)],
        "timeline": [],
    } }))
    .await;

    until_looked_up(&account).await;
    ringing(&app, false).await;
    assert_eq!(lookups(&app), 1);
}

/// Bob's membership the ring rang for, sent before Bob's device shares its
/// key with Alice: the only event of its Megolm session.
async fn bobs_encrypted_membership(bob: &TestDevice) -> Value {
    let content = json!({
        "slot_id": "m.call#ROOM",
        "msc4354_sticky_key": "bobs-first-join",
        "application": { "type": "m.call" },
        "member": { "id": "bobs-first-join", "user_id": BOB, "device_id": "BOBDEVICE" },
        "transports": { "published": [] },
    });
    let room = match RoomId::parse(ROOM) {
        Ok(room) => room,
        Err(error) => panic!("{error}"),
    };
    let guard = match bob.driver.guard().await {
        Ok(guard) => guard,
        Err(error) => panic!("{error}"),
    };
    let content = match Raw::new(&content) {
        Ok(content) => content.cast_unchecked(),
        Err(error) => panic!("{error}"),
    };
    let encrypted = match guard
        .encrypt_room_event_raw(&room, "org.matrix.msc4143.rtc.member", &content)
        .await
    {
        Ok(encrypted) => encrypted,
        Err(error) => panic!("{error}"),
    };
    let content: Value = match serde_json::from_str(encrypted.content.json().get()) {
        Ok(content) => content,
        Err(error) => panic!("{error}"),
    };
    json!({
        "type": "m.room.encrypted",
        "event_id": "$bobs-membership",
        "sender": BOB,
        "room_id": ROOM,
        "origin_server_ts": MilliSecondsSinceUnixEpoch::now(),
        "content": content,
    })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_ring_stops_once_the_key_of_the_membership_it_rang_for_shows_another_join() {
    let mut state = open_slot();
    state.push(bobs_membership_again("$bobs-membership-again"));
    let (app, account, _heard) = in_room("calls-ring-lookup-key", state, STATE_ONLY, 0).await;
    let bob = TestDevice::new(&app.server, BOB, "BOBDEVICE").await;
    app.server.state().to_device_limit = Some(0);
    let room = match RoomId::parse(ROOM) {
        Ok(room) => room,
        Err(error) => panic!("{error}"),
    };
    bob.send_room_key(ALICE, &room).await;
    let membership = bobs_encrypted_membership(&bob).await;
    answering_lookups(&app, move || Route::ok(membership.clone()));
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    assert_eq!(ringing(&app, true).await[0]["eventId"], "$ring");
    until_looked_up(&account).await;
    let rings = ringing_now(&account).await;
    assert_eq!(rings.len(), 1);
    assert_eq!(rings[0].event_id, "$ring");

    app.server.state().to_device_limit = None;

    ringing(&app, false).await;
    assert_eq!(lookups(&app), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_notification_stops_ringing() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, _account, _heard) = in_room("calls-ring-redacted", state, STATE_ONLY, 0).await;
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    ringing(&app, true).await;

    let redaction = json!({
        "type": "m.room.redaction",
        "event_id": "$redaction",
        "sender": BOB,
        "origin_server_ts": MilliSecondsSinceUnixEpoch::now(),
        "redacts": "$ring",
        "content": { "redacts": "$ring" },
    });
    app.sync_rooms(json!({ ROOM: { "timeline": [redaction] } }))
        .await;

    ringing(&app, false).await;
}

/// The room's latest message once it is `event_id`, as the room list shows it.
fn latest_of(heard: &[Told]) -> Option<Value> {
    heard.iter().rev().find_map(|heard| {
        let rows = match heard.name {
            "room_list" => heard.data.as_array().cloned().unwrap_or_default(),
            "room_summary" => vec![heard.data.clone()],
            _ => return None,
        };
        rows.into_iter()
            .find(|row| row["id"] == ROOM)
            .map(|row| row["lastMessage"].clone())
    })
}

async fn latest_message(app: &App, event_id: &str) -> Value {
    app.heard
        .until(|heard| latest_of(heard).is_some_and(|message| message["eventId"] == event_id))
        .await;
    latest_of(&app.heard.all()).unwrap_or_default()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_ringing_call_is_the_latest_message_with_how_it_rings() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, _account, _heard) = in_room("calls-ring-preview", state, STATE_ONLY, 0).await;

    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;

    let message = latest_message(&app, "$ring").await;
    assert_eq!(message["preview"]["type"], "call");
    assert_eq!(message["ringing"], "ring");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_telling_of_itself_is_the_latest_message_with_how_it_rings() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, _account, _heard) = in_room("calls-notify-preview", state, STATE_ONLY, 0).await;

    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "notification")] } }))
        .await;

    assert_eq!(
        latest_message(&app, "$ring").await["ringing"],
        "notification"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_that_does_not_ring_is_the_latest_message_as_any_other() {
    let (app, _account, _heard) =
        in_room("calls-hung-up-preview", open_slot(), STATE_ONLY, 0).await;

    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;

    let message = latest_message(&app, "$ring").await;
    assert_eq!(message["preview"]["type"], "call");
    assert!(message.get("ringing").is_none(), "{message}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_rings_in_the_latest_message_once_its_caller_comes_into_it() {
    let (app, _account, _heard) =
        in_room("calls-late-caller-preview", open_slot(), STATE_ONLY, 0).await;
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    assert!(latest_message(&app, "$ring").await.get("ringing").is_none());

    app.sync_rooms(json!({ ROOM: { "required_state": [bobs_membership()], "timeline": [] } }))
        .await;

    app.heard
        .until(|heard| latest_of(heard).is_some_and(|message| message["ringing"] == "ring"))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn answering_stops_the_ringing_for_good() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, mut heard) = in_room("calls-ring-answer", state, STATE_ONLY, 0).await;
    let ring = bobs_notification("$ring", "ring");
    let sent = ring["origin_server_ts"].clone();
    app.sync_rooms(json!({ ROOM: { "timeline": [ring] } }))
        .await;
    ringing(&app, true).await;

    assert!(
        join_call(&account, ROOM, CallIntentData::Audio)
            .await
            .is_ok()
    );
    ringing(&app, false).await;
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    sync_published_membership(&app, &account).await;
    assert!(leave_call(&account, ROOM).await.is_ok());
    let device = device_of(&account);
    let left = alices_membership(&device, json!({}), &sent);
    app.sync_rooms(json!({ ROOM: { "required_state": [left], "timeline": [] } }))
        .await;

    assert!(ringing_now(&account).await.is_empty());
    assert!(requests(&app, "/send/org.matrix.msc4075.rtc.notification/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_answered_on_another_device_before_this_one_came_does_not_ring() {
    let ring = bobs_notification("$ring", "ring");
    let sent = ring["origin_server_ts"].clone();
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, _heard) = in_room("calls-ring-elsewhere", state, STATE_ONLY, 0).await;
    let earlier = alices_membership("PHONE", json!({}), &json!(1));
    app.sync_rooms(json!({ ROOM: { "required_state": [earlier], "timeline": [ring] } }))
        .await;
    assert_eq!(ringing_now(&account).await.len(), 1);

    let left = alices_membership("PHONE", json!({}), &sent);
    app.sync_rooms(json!({ ROOM: { "required_state": [left], "timeline": [] } }))
        .await;

    assert!(ringing_now(&account).await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_mention_rings_only_from_whoever_may_notify_the_room() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, _heard) = in_room("calls-ring-room", state, STATE_ONLY, 0).await;
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_room_notification()] } }))
        .await;
    assert!(ringing_now(&account).await.is_empty());

    let may_notify = power_levels(json!({ ALICE: 100, BOB: 50 }));
    app.sync_rooms(json!({ ROOM: { "required_state": [may_notify], "timeline": [] } }))
        .await;

    let calls = ringing_now(&account).await;
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].kind, IncomingCallKindData::Notification);
}

/// Element Call mentions the room for every call, so in a room Bob may not
/// notify only the push rules can tell Alice of it, as the server does.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_nobody_may_ring_alice_for_tells_of_itself_when_her_push_rules_notify() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, _heard) = in_room("calls-ring-push", state, STATE_ONLY, 0).await;
    let mut ring = bobs_room_notification();
    ring["content"]["notification_type"] = json!("ring");
    app.sync_rooms(json!({ ROOM: { "timeline": [ring] } }))
        .await;
    assert!(ringing_now(&account).await.is_empty());

    let every_message = json!({ "account_data": { "global": [{
        "type": "m.push_rules",
        "content": { "global": { "room": [{
            "rule_id": ROOM, "default": false, "enabled": true, "actions": ["notify"],
        }] } },
    }] } });
    app.sync_response(json!({}), every_message).await;

    let calls = ringing_now(&account).await;
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].kind, IncomingCallKindData::Notification);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_admin_opening_a_room_for_calls_lets_every_member_write_memberships() {
    let (app, account, _heard) = in_room(
        "calls-open-to-members",
        vec![power_levels(json!({ ALICE: 100, BOB: 0 }))],
        STATE_ONLY,
        0,
    )
    .await;
    let data = session(&account).await;
    assert_eq!(
        data.membership,
        meteor_dto::CallMembershipData {
            may_publish: true,
            members_may_publish: false,
            can_open_to_members: true,
        }
    );

    let opened = open_call_slot(&account, ROOM).await;

    assert_eq!(
        opened.ok().map(|opened| opened.members_may_publish),
        Some(true)
    );
    assert_eq!(
        requests(&app, "/state/org.matrix.msc4143.rtc.slot/").len(),
        1
    );
    let levels = requests(&app, "/state/m.room.power_levels/");
    assert_eq!(levels.len(), 1);
    assert_eq!(
        levels[0].1,
        json!({
            "users": { ALICE: 100, BOB: 0 },
            "state_default": 50,
            "events": { "m.call.member": 0, CALL_MEMBER_TYPE: 0 },
        })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_moderator_opens_the_slot_and_is_told_members_stay_out() {
    let mut levels = power_levels(json!({ ALICE: 50, BOB: 0 }));
    levels["content"]["events"] = json!({ "m.room.power_levels": 100 });
    let (app, account, _heard) = in_room("calls-open-moderator", vec![levels], STATE_ONLY, 0).await;
    assert!(!session(&account).await.membership.can_open_to_members);

    let opened = open_call_slot(&account, ROOM).await;

    assert_eq!(
        opened.ok().map(|opened| opened.members_may_publish),
        Some(false)
    );
    assert_eq!(
        requests(&app, "/state/org.matrix.msc4143.rtc.slot/").len(),
        1
    );
    assert!(requests(&app, "/state/m.room.power_levels/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_open_room_whose_members_are_already_let_in_is_left_as_it_is() {
    let mut levels = power_levels(json!({ ALICE: 100 }));
    levels["content"]["events"] = json!({ CALL_MEMBER_TYPE: 0, "m.call.member": 0 });
    let (app, account, _heard) = in_room(
        "calls-open-already",
        vec![
            state_event(RTC_SLOT, "m.call#ROOM", open_slot_content(false)),
            levels,
        ],
        STATE_ONLY,
        0,
    )
    .await;
    let data = session(&account).await;
    assert!(data.membership.members_may_publish);
    assert!(!data.membership.can_open_to_members);

    let opened = open_call_slot(&account, ROOM).await;

    assert_eq!(
        opened.ok().map(|opened| opened.members_may_publish),
        Some(true)
    );
    assert!(requests(&app, "/state/org.matrix.msc4143.rtc.slot/").is_empty());
    assert!(requests(&app, "/state/m.room.power_levels/").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn where_memberships_are_state_an_ordinary_member_joins_once_members_are_let_in() {
    let restricted = power_levels(json!({ BOB: 100 }));
    let (app, account, mut heard) = in_room(
        "calls-member-joins",
        vec![
            state_event(RTC_SLOT, "m.call#ROOM", open_slot_content(false)),
            restricted.clone(),
        ],
        STATE_ONLY,
        0,
    )
    .await;
    let data = session(&account).await;
    assert!(!data.can_join);
    assert_eq!(
        data.membership,
        meteor_dto::CallMembershipData {
            may_publish: false,
            members_may_publish: false,
            can_open_to_members: false,
        }
    );

    let Some(content) = restricted["content"].as_object() else {
        panic!("no content");
    };
    let Some(opened) = crate::rtc::opened_to_members(content) else {
        panic!("nothing was opened");
    };
    let let_in = state_event("m.room.power_levels", "", Value::Object(opened));
    app.sync_rooms(json!({ ROOM: { "required_state": [let_in], "timeline": [] } }))
        .await;

    let data = session(&account).await;
    assert!(data.can_join);
    assert!(data.membership.may_publish && data.membership.members_may_publish);
    assert!(
        join_call(&account, ROOM, CallIntentData::Video)
            .await
            .is_ok()
    );
    heard.next("/state/org.matrix.msc3401.call.member/").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_level_of_the_type_memberships_are_sent_as_decides() {
    let mut levels = power_levels(json!({ BOB: 100 }));
    levels["content"]["events"] = json!({ "m.call.member": 0 });
    let (_app, account, _heard) = in_room(
        "calls-member-alias",
        vec![
            state_event(RTC_SLOT, "m.call#ROOM", open_slot_content(false)),
            levels,
        ],
        STATE_ONLY,
        0,
    )
    .await;

    let data = session(&account).await;

    assert!(!data.can_join, "the stable name is not the one sent");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_answered_here_does_not_ring_again_when_joining_fails() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, _heard) = in_room("calls-ring-answer-fails", state, STATE_ONLY, 0).await;
    answering(&app, |line, _| {
        line.contains("/state/org.matrix.msc3401.call.member/")
            .then(refused)
            .flatten()
    });
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    ringing(&app, true).await;

    let joined = join_call(&account, ROOM, CallIntentData::Audio).await;

    assert!(joined.is_err(), "{joined:?}");
    until_own_state(&app, "failed").await;
    assert!(ringing_now(&account).await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_answered_here_does_not_ring_again_when_the_server_names_no_sfu() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, _heard) = in_room("calls-ring-answer-no-sfu", state, STATE_ONLY, 0).await;
    answering(&app, |line, _| {
        if line.contains("/rtc/transports") {
            Some(Route::with_status(
                "200 OK",
                json!({ "rtc_transports": [] }),
            ))
        } else if line.contains("/.well-known/") {
            Some(Route::page("404 Not Found", ""))
        } else {
            None
        }
    });
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    ringing(&app, true).await;

    let joined = join_call(&account, ROOM, CallIntentData::Audio).await;

    assert!(
        joined
            .as_ref()
            .is_err_and(|error| error.code == ErrorCode::Unsupported),
        "{joined:?}"
    );
    assert!(ringing_now(&account).await.is_empty());
}

/// The push rings ahead of a sync that is held up, as for an app in the
/// background: answered at once, the call is joined, and not taken for one
/// its caller left because sync has yet to tell of him.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_call_a_push_rang_ahead_of_sync_is_answered_and_joined() {
    let (app, account, mut heard) =
        in_room("calls-ring-answer-ahead", open_slot(), STATE_ONLY, 0).await;
    let ring = bobs_notification("$ring", "ring");
    let mut state = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    state.extend(open_slot());
    state.push(bobs_membership());
    let mut room = new_room(state, false);
    room["timeline"] = json!([ring]);
    {
        let mut server = app.server.state();
        for _ in 0..2 {
            let looked_at = json!({ "rooms": { ROOM: room } });
            server.push_room_responses.push_back(looked_at);
        }
    }
    answering(&app, move |line, _| {
        looked_up_event(line)
            .is_some_and(|event_id| event_id == "$ring")
            .then(|| Route::ok(ring.clone()))
    });
    let scope = crate::notify::NotificationScope {
        app_dir: app.dir.to_path_buf(),
        account_id: account.dir().id().map(str::to_owned),
    };
    let running = account.clone();
    let resolving = crate::notify::Resolving::default();
    let pushed =
        crate::notify::fetch(scope, ROOM, "$ring", resolving, &|_| Some(running.clone())).await;
    assert!(pushed.ringing.is_some(), "{:?}", pushed.error);

    let goes_on = answer_call(&account, ROOM, "$ring").await;
    let joined = join_call(&account, ROOM, CallIntentData::Audio).await;

    assert_eq!(goes_on.ok(), Some(true));
    assert!(joined.is_ok(), "{:?}", joined.err());
    heard.next("/state/org.matrix.msc3401.call.member/").await;
    assert!(ringing_now(&account).await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_a_push_rang_ahead_of_sync_is_joined_in_a_room_without_a_slot() {
    let (app, account, mut heard) =
        in_room("calls-ring-answer-no-slot", Vec::new(), STATE_ONLY, 0).await;
    let ring = bobs_notification("$ring", "ring");
    let state = vec![
        member(ALICE, "join", None),
        member(BOB, "join", None),
        bobs_membership(),
    ];
    let mut room = new_room(state, false);
    room["timeline"] = json!([ring]);
    {
        let mut server = app.server.state();
        for _ in 0..2 {
            let looked_at = json!({ "rooms": { ROOM: room } });
            server.push_room_responses.push_back(looked_at);
        }
    }
    answering(&app, move |line, _| {
        looked_up_event(line)
            .is_some_and(|event_id| event_id == "$ring")
            .then(|| Route::ok(ring.clone()))
    });
    let scope = crate::notify::NotificationScope {
        app_dir: app.dir.to_path_buf(),
        account_id: account.dir().id().map(str::to_owned),
    };
    let running = account.clone();
    let resolving = crate::notify::Resolving::default();
    let pushed =
        crate::notify::fetch(scope, ROOM, "$ring", resolving, &|_| Some(running.clone())).await;
    assert!(pushed.ringing.is_some(), "{:?}", pushed.error);

    let goes_on = answer_call(&account, ROOM, "$ring").await;
    let joined = join_call(&account, ROOM, CallIntentData::Audio).await;

    assert_eq!(goes_on.ok(), Some(true));
    assert!(joined.is_ok(), "{:?}", joined.err());
    heard.next("/state/org.matrix.msc3401.call.member/").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_answered_here_does_not_ring_again_when_hung_up_before_joining() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, _heard) = in_room("calls-ring-answer-early", state, STATE_ONLY, 0).await;
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    ringing(&app, true).await;

    let goes_on = answer_call(&account, ROOM, "$ring").await;

    assert_eq!(goes_on.ok(), Some(true));
    assert!(ringing_now(&account).await.is_empty());
    assert!(leave_call(&account, ROOM).await.is_ok());
    assert!(ringing_now(&account).await.is_empty());
    assert_eq!(answer_call(&account, ROOM, "$ring").await.ok(), Some(true));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_call_answered_after_its_caller_hung_up_does_not_go_on() {
    let mut state = open_slot();
    state.push(bobs_membership());
    let (app, account, _heard) = in_room("calls-ring-answer-late", state, STATE_ONLY, 0).await;
    app.sync_rooms(json!({ ROOM: { "timeline": [bobs_notification("$ring", "ring")] } }))
        .await;
    ringing(&app, true).await;
    assert_eq!(answer_call(&account, ROOM, "$ring").await.ok(), Some(true));

    app.sync_rooms(json!({ ROOM: { "required_state": [bob_left()], "timeline": [] } }))
        .await;

    assert_eq!(answer_call(&account, ROOM, "$ring").await.ok(), Some(false));
}

/// Failing to read the `.well-known` of the server name says nothing of
/// whether the server names an SFU: what it offers stays unknown and is
/// asked again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_sfu_lookup_that_failed_is_asked_again() {
    let (app, account, _heard) =
        in_room("calls-sfu-lookup-fails", open_slot(), STATE_ONLY, 0).await;
    let mut lookups = 0;
    answering(&app, move |line, _| {
        if line.contains("/rtc/transports") {
            Some(Route::with_status(
                "200 OK",
                json!({ "rtc_transports": [] }),
            ))
        } else if line.contains("/name/.well-known/") {
            lookups += 1;
            Some(if lookups == 1 {
                Route::page("502 Bad Gateway", "")
            } else {
                Route::page("404 Not Found", "")
            })
        } else if line.contains("/.well-known/") {
            Some(Route::page("404 Not Found", ""))
        } else {
            None
        }
    });

    assert_eq!(session(&account).await.capabilities, None);
    assert_eq!(
        session(&account)
            .await
            .capabilities
            .map(|capabilities| capabilities.sfu),
        Some(false)
    );
}
