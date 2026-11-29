//! Verification events the notification process took in before the app, at
//! the test server: the server has none of them left, so the app has them
//! from the store or not at all.

use super::{
    super::{
        Holder, Round, Security,
        driver_tests::{MovedClock, NEVER},
        pause,
        security_tests::{Account, machine_messages_of},
        take_in_waiting_keys,
        test_server::{ALICE, TestDevice, TestServer, owned_device, owned_user},
        verification::VERIFICATION_LIFETIME,
        verification_sas_tests::{Peer, first_and_second, flushed, until_ended, until_flow, user},
    },
    HANDED_OVER, SENT_TO_THE_APP, appended, joined, not_sent_to_the_app, senders_to_know,
    still_mattering, verification_events,
};
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use meteor_dto::VerificationFlowStateData;
use meteor_net::{
    AccountTasks,
    testing::{Route, scratch_dir},
};
use ruma::{
    MilliSecondsSinceUnixEpoch,
    events::{AnyToDeviceEvent, key::verification::VerificationMethod},
    serde::Raw,
};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    env,
    path::{Path, PathBuf},
    pin::pin,
    process::Command,
    sync::Arc,
    time::Duration,
};

const KEY_QUERY: &str = "/keys/query";
const TO_DEVICE: &str = "/sendToDevice/";
const DIR: &str = "METEOR_HANDOVER_CRASH_DIR";
const URL: &str = "METEOR_HANDOVER_CRASH_URL";
const NOW: u64 = 1_700_000_000_000;

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn event(json: Value) -> Raw<AnyToDeviceEvent> {
    Raw::from_json(must(serde_json::value::to_raw_value(&json)))
}

fn step(step: &str, flow_id: &str) -> Raw<AnyToDeviceEvent> {
    event(json!({
        "type": format!("m.key.verification.{step}"),
        "sender": ALICE,
        "content": { "transaction_id": flow_id },
    }))
}

fn as_json(events: &[Raw<AnyToDeviceEvent>]) -> Vec<&str> {
    events.iter().map(|event| event.json().get()).collect()
}

#[test]
fn events_wait_in_the_order_they_came() {
    let (request, start, other) = (
        step("request", "a"),
        step("start", "a"),
        step("request", "b"),
    );
    let first = must(appended(None, vec![request.clone(), start.clone()], NOW));

    let both = must(appended(first, vec![other.clone()], NOW + 1));

    let waiting = still_mattering(&both.unwrap_or_default(), NOW + 2);
    assert_eq!(as_json(&waiting), as_json(&[request, start, other]));
}

#[test]
fn an_event_that_came_twice_waits_once() {
    let request = step("request", "a");
    let first = must(appended(None, vec![request.clone()], NOW));

    let again = must(appended(
        first,
        vec![request.clone(), request.clone()],
        NOW + 1,
    ));

    let waiting = still_mattering(&again.unwrap_or_default(), NOW + 2);
    assert_eq!(as_json(&waiting), as_json(&[request]));
}

#[test]
fn an_event_older_than_a_verification_lasts_waits_no_more() {
    let lifetime = VERIFICATION_LIFETIME.as_millis() as u64;
    let (old, young) = (step("request", "old"), step("request", "young"));
    let first = must(appended(None, vec![old], NOW));
    let stored = first.clone().unwrap_or_default();
    assert_eq!(still_mattering(&stored, NOW + lifetime - 1).len(), 1);
    assert_eq!(still_mattering(&stored, NOW + lifetime).len(), 0);

    let later = must(appended(first, vec![young.clone()], NOW + lifetime));

    let waiting = still_mattering(&later.unwrap_or_default(), NOW + lifetime);
    assert_eq!(as_json(&waiting), as_json(&[young]));
}

#[test]
fn nothing_is_stored_when_nothing_waits() {
    let lifetime = VERIFICATION_LIFETIME.as_millis() as u64;
    let first = must(appended(None, vec![step("request", "a")], NOW));

    assert_eq!(must(appended(None, Vec::new(), NOW)), None);
    assert_eq!(must(appended(first, Vec::new(), NOW + lifetime)), None);
}

/// The machine reports a request of its own it let time out like an event
/// that came in the clear.
#[test]
fn only_verification_events_that_were_given_are_handed_over() {
    let (request, of_the_machine) = (step("request", "a"), step("cancel", "b"));
    let key = event(json!({ "type": "m.room_key", "sender": ALICE, "content": {} }));
    let given = [request.clone(), key.clone()];
    let processed = [
        ProcessedToDeviceEvent::PlainText(of_the_machine),
        ProcessedToDeviceEvent::PlainText(request.clone()),
        ProcessedToDeviceEvent::PlainText(key),
    ];

    let handed_over = verification_events(&given, &processed);

    assert_eq!(as_json(&handed_over), as_json(&[request]));
}

/// A server may write an event out anew each time it sends it.
#[test]
fn a_step_sent_again_with_its_fields_in_another_order_is_known() {
    let written = |json: &str| must(Raw::from_json_string(json.to_owned()));
    let sent = written(
        r#"{"type":"m.key.verification.request","sender":"@alice:localhost","content":{"transaction_id":"a"}}"#,
    );
    let again = written(
        r#"{ "content": { "transaction_id": "a" }, "sender": "@alice:localhost", "type": "m.key.verification.request" }"#,
    );
    let other = step("cancel", "a");
    let kept = must(serde_json::to_vec(&[sent]));

    let left = not_sent_to_the_app(vec![again, other.clone()], Some(&kept));

    assert_eq!(as_json(&left), as_json(&[other]));
}

fn step_from(device: &str, step: &str, flow_id: &str) -> Raw<AnyToDeviceEvent> {
    event(json!({
        "type": format!("m.key.verification.{step}"),
        "sender": ALICE,
        "content": { "transaction_id": flow_id, "from_device": device },
    }))
}

#[test]
fn the_devices_that_sent_a_request_a_ready_or_a_start_are_to_be_known() {
    let events = [
        step_from("SECOND", "request", "a"),
        step("key", "a"),
        step_from("THIRD", "ready", "b"),
        step_from("FOURTH", "start", "c"),
    ];

    let to_know = senders_to_know(&events);

    let devices = ["FOURTH", "SECOND", "THIRD"].map(|device| (user(ALICE), owned_device(device)));
    assert_eq!(to_know.into_iter().collect::<Vec<_>>(), devices);
}

#[test]
fn the_device_of_a_cancelled_flow_is_not_asked_about() {
    let events = [
        step_from("SECOND", "request", "over"),
        step_from("THIRD", "request", "open"),
        step("cancel", "over"),
    ];

    let to_know = senders_to_know(&events);

    let third = (user(ALICE), owned_device("THIRD"));
    assert_eq!(to_know.into_iter().collect::<Vec<_>>(), [third]);
}

#[test]
fn only_the_steps_of_a_flow_that_waits_join_it() {
    let request = step_from("THIRD", "request", "waiting");
    let (cancel, other) = (step("cancel", "waiting"), step("cancel", "other"));
    let stored = must(appended(None, vec![request.clone()], NOW));

    let both = must(joined(stored, vec![other, cancel.clone()], NOW + 1));

    let waiting = still_mattering(&both.unwrap_or_default(), NOW + 2);
    assert_eq!(as_json(&waiting), as_json(&[request, cancel]));
}

#[test]
fn nothing_joins_when_nothing_waits() {
    let cancel = step("cancel", "a");

    assert_eq!(must(joined(None, vec![cancel], NOW)), None);
}

/// The notification process of `app` takes in all the server holds for it.
async fn push_takes_in(app: &Account, server: &TestServer) {
    push_takes_in_at(&app.device.dir, server).await;
}

async fn push_takes_in_at(dir: &Path, server: &TestServer) {
    let push = TestDevice::at(dir, &server.url, ALICE, "FIRST", Holder::Push).await;
    must(take_in_waiting_keys(&push.driver, &push.net).await);
    push.close().await;
    assert_eq!(server.state().unacknowledged(ALICE, "FIRST"), 0);
}

fn requests_to(server: &TestServer, endpoint: &str) -> usize {
    let state = server.state();
    let requests = state.requests.iter();
    requests.filter(|(line, _)| line.contains(endpoint)).count()
}

fn bad_gateway() -> Route {
    Route::with_status("502 Bad Gateway", json!({}))
}

/// A third device of Alice signed in and asks the first one, which never
/// heard of it: the notification process follows no device lists.
async fn a_new_device_asks(server: &TestServer) -> (Peer, String) {
    let third = Peer::new(server, ALICE, "THIRD").await;
    third.0.queried(ALICE).await;
    let flow_id = third
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    (third, flow_id)
}

fn sender_of(app: &Account, flow_id: &str) -> Option<ruma::OwnedDeviceId> {
    let machine = app.device.driver.machine();
    let request = machine.get_verification_request(&user(ALICE), flow_id);
    request.and_then(|request| request.other_device_id())
}

async fn handed_over(app: &Account) -> Option<Vec<u8>> {
    let machine = app.device.driver.machine();
    must(machine.store().get_custom_value(HANDED_OVER).await)
}

async fn until_requested(app: &Account, flow_id: &str) {
    until_flow(app, flow_id, |flow| {
        flow.state == VerificationFlowStateData::Requested
    })
    .await;
}

/// The first device answers the request of the second one and both say the
/// emoji match, the second one first.
async fn emoji_go_through(server: &TestServer, first: &Account, second: &Peer, flow_id: &str) {
    emoji_go_through_with(first, second, flow_id).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
}

async fn emoji_go_through_with(first: &Account, second: &Peer, flow_id: &str) {
    must(
        first
            .security
            .accept_verification(ALICE, flow_id, false)
            .await,
    );
    second.synced().await;
    must(first.security.start_sas_comparison(ALICE, flow_id).await);
    second.compares_with(first, ALICE, flow_id).await;
    second.confirms(ALICE, flow_id).await;
    first.synced().await;
    must(first.security.confirm_sas(ALICE, flow_id).await);
    flushed(first).await;
    second.synced().await;
    assert!(second.sas(ALICE, flow_id).is_done());
    first.synced().await;
    let flow = until_ended(first, flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    flushed(first).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_the_notification_process_took_in_reaches_the_app_and_emoji_go_through() {
    let (server, first, second) = first_and_second().await;
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    push_takes_in(&first, &server).await;
    assert!(handed_over(&first).await.is_some());

    first.synced().await;

    until_requested(&first, &flow_id).await;
    emoji_go_through(&server, &first, &second, &flow_id).await;
}

/// The cancel comes with a later push than the request, and the app starts
/// after both.
#[tokio::test(crate = "crate::testing::scoped")]
async fn steps_of_several_pushes_reach_the_app_in_their_order() {
    let (server, first, second) = first_and_second().await;
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    push_takes_in(&first, &server).await;
    second.send(second.request(ALICE, &flow_id).cancel()).await;
    push_takes_in(&first, &server).await;

    first.synced().await;

    let flow = until_ended(&first, &flow_id).await;
    assert!(flow.cancellation.is_some_and(|by| !by.cancelled_by_us));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_the_app_took_over_is_not_given_to_it_again() {
    let (server, first, second) = first_and_second().await;
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    push_takes_in(&first, &server).await;
    first.synced().await;
    until_requested(&first, &flow_id).await;

    assert_eq!(handed_over(&first).await, None);
    let again = must(
        first
            .device
            .driver
            .receive_handed_over(&first.device.net)
            .await,
    );
    assert!(again.is_none());
    let mut sync = first.device.e2ee_sync().await;
    let Round::Applied(changes) = must(sync.round().await) else {
        panic!("the round was not applied");
    };
    assert!(changes.to_device_events.is_empty());
    assert_eq!(first.security.flows().len(), 1);
}

/// A push that finds nothing new leaves what waits as it is.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_waits_once_however_many_pushes_come() {
    let (server, first, second) = first_and_second().await;
    second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    push_takes_in(&first, &server).await;
    let waiting = handed_over(&first).await;

    push_takes_in(&first, &server).await;

    assert!(waiting.is_some());
    assert_eq!(handed_over(&first).await, waiting);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_too_old_to_answer_is_dropped_instead_of_shown() {
    let clock = MovedClock::set(NEVER);
    let (server, first, second) = first_and_second().await;
    second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    // The app is done with the lease only after the clock of the test moved
    // on, as the renewal task of its last guard may well be.
    clock.time_passes(Duration::from_secs(2));
    drop(must(first.device.driver.guard().await));
    push_takes_in(&first, &server).await;
    clock.time_passes(VERIFICATION_LIFETIME - Duration::from_secs(1));
    assert!(handed_over(&first).await.is_some());
    clock.time_passes(Duration::from_secs(1));

    first.synced().await;

    assert_eq!(handed_over(&first).await, None);
    assert!(first.security.flows().is_empty());
}

/// The Olm message the request came in is used up by the process that
/// decrypted it, so what the app gets is what it said.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_that_came_encrypted_reaches_the_app_as_what_it_said() {
    let (server, first, second) = first_and_second().await;
    let flow_id = "encrypted-request";
    let content = json!({
        "from_device": "SECOND",
        "methods": ["m.sas.v1"],
        "timestamp": MilliSecondsSinceUnixEpoch::now(),
        "transaction_id": flow_id,
    });
    let to = BTreeSet::from([(owned_user(ALICE), owned_device("FIRST"))]);
    let reached = second
        .0
        .security
        .send_encrypted_to_devices("m.key.verification.request", &content, &to)
        .await;
    assert_eq!(must(reached), to);
    push_takes_in(&first, &server).await;
    let waiting = handed_over(&first).await.unwrap_or_default();
    let waiting = String::from_utf8_lossy(&waiting);
    assert!(waiting.contains(flow_id), "{waiting}");

    first.synced().await;

    until_requested(&first, flow_id).await;
    let machine = first.device.driver.machine();
    let request = machine.get_verification_request(&user(ALICE), flow_id);
    assert!(
        request.is_some_and(|request| request.other_device_id() == Some(owned_device("SECOND")))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_of_a_device_the_app_never_heard_of_reaches_it() {
    let (server, first, _second) = first_and_second().await;
    let (third, flow_id) = a_new_device_asks(&server).await;
    push_takes_in(&first, &server).await;

    first.synced().await;

    until_requested(&first, &flow_id).await;
    assert_eq!(sender_of(&first, &flow_id), Some(owned_device("THIRD")));
    assert_eq!(handed_over(&first).await, None);
    emoji_go_through_with(&first, &third, &flow_id).await;
}

/// The lease is free while the server is asked: the notification process
/// gets it for a cancel, which the app then finds behind the request.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_waits_without_the_lease_while_its_device_is_asked_for() {
    let (server, first, _second) = first_and_second().await;
    let (third, flow_id) = a_new_device_asks(&server).await;
    push_takes_in(&first, &server).await;
    let asking = pause::arm("handover.devices.asking");
    let mut syncing = pin!(first.synced());
    tokio::select! {
        () = &mut syncing => panic!("the server was not asked for the device"),
        () = asking.until_arrived() => {}
    }
    assert!(first.security.flows().is_empty());
    third.send(third.request(ALICE, &flow_id).cancel()).await;
    push_takes_in(&first, &server).await;

    asking.release();
    syncing.await;

    let flow = until_ended(&first, &flow_id).await;
    assert!(flow.cancellation.is_some_and(|by| !by.cancelled_by_us));
    assert_eq!(handed_over(&first).await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_waits_on_when_the_server_fails_to_tell_of_its_device() {
    let (server, first, _second) = first_and_second().await;
    let (_third, flow_id) = a_new_device_asks(&server).await;
    push_takes_in(&first, &server).await;
    let waiting = handed_over(&first).await;
    server.state().failures.push((KEY_QUERY, bad_gateway()));

    first.synced().await;

    assert!(waiting.is_some());
    assert_eq!(handed_over(&first).await, waiting);
    assert!(first.security.flows().is_empty());
    first.synced().await;
    until_requested(&first, &flow_id).await;
    assert_eq!(handed_over(&first).await, None);
}

/// A server answers for the users of other servers, and says which of those
/// it could not reach.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_waits_on_when_the_server_of_its_sender_was_not_reached() {
    let (server, first, _second) = first_and_second().await;
    let (_third, flow_id) = a_new_device_asks(&server).await;
    push_takes_in(&first, &server).await;
    let unreached = json!({ "device_keys": {}, "failures": { "localhost": {} } });
    server
        .state()
        .failures
        .push((KEY_QUERY, Route::ok(unreached)));

    first.synced().await;

    assert!(handed_over(&first).await.is_some());
    assert!(first.security.flows().is_empty());
    first.synced().await;
    until_requested(&first, &flow_id).await;
}

/// The app is sent the cancel itself while the request still waits. Its
/// machine knows no request to cancel, so the cancel has to wait behind it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cancel_that_comes_while_its_request_waits_ends_it() {
    let (server, first, _second) = first_and_second().await;
    let (third, flow_id) = a_new_device_asks(&server).await;
    push_takes_in(&first, &server).await;
    server.state().failures.push((KEY_QUERY, bad_gateway()));
    first.synced().await;
    third.send(third.request(ALICE, &flow_id).cancel()).await;
    server.state().failures.push((KEY_QUERY, bad_gateway()));
    first.synced().await;
    let asked = requests_to(&server, KEY_QUERY);

    first.synced().await;

    assert_eq!(handed_over(&first).await, None);
    assert!(first.security.flows().is_empty());
    assert_eq!(requests_to(&server, KEY_QUERY), asked);
}

/// The server answered, and knows no such device either: it signed out.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_of_a_device_the_server_knows_nothing_of_is_dropped() {
    let (server, first, _second) = first_and_second().await;
    let content = json!({
        "from_device": "GONE",
        "methods": ["m.sas.v1"],
        "timestamp": MilliSecondsSinceUnixEpoch::now(),
        "transaction_id": "of-a-device-that-is-gone",
    });
    let request = "m.key.verification.request";
    server
        .state()
        .deliver((ALICE, "FIRST"), ALICE, request, content);
    push_takes_in(&first, &server).await;
    assert!(handed_over(&first).await.is_some());
    let asked = requests_to(&server, KEY_QUERY);

    first.synced().await;

    assert_eq!(requests_to(&server, KEY_QUERY), asked + 1);
    assert_eq!(handed_over(&first).await, None);
    assert!(first.security.flows().is_empty());
}

/// What the child process of the crash tests runs: one push.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "the workload of the crash tests, run by them in a child process"]
async fn push_workload() {
    let Some(dir) = env::var_os(DIR).map(PathBuf::from) else {
        return;
    };
    let url = must(env::var(URL));
    let push = TestDevice::at(&dir, &url, ALICE, "FIRST", Holder::Push).await;
    must(take_in_waiting_keys(&push.driver, &push.net).await);
}

async fn push_is_killed_at(point: &'static str, dir: &Path, url: &str) {
    killed_at(point, "push_workload", dir, url).await;
}

/// Runs `workload` in a child process that dies at `point`.
async fn killed_at(point: &'static str, workload: &str, dir: &Path, url: &str) {
    let mut child = Command::new(must(env::current_exe()));
    child
        .args([
            "--exact",
            &format!("crypto::handover::tests::{workload}"),
            "--ignored",
            "--nocapture",
        ])
        .env(DIR, dir)
        .env(URL, url)
        .env("METEOR_CRASH_AT", format!("{point}:1"));
    let mut child = must(crate::testing::spawn(
        child,
        crate::testing::Streams::quiet(),
    ));
    let status = must(must(
        tokio::task::spawn_blocking(move || child.wait()).await,
    ));
    assert!(
        crate::testing::died_at_crash_point(status),
        "{point}: {status}"
    );
}

/// A push is killed at `point`, and the app gets the request once, from
/// where the kill left it.
async fn a_push_killed_at(point: &'static str, token_moved: bool) {
    let (server, first, second) = first_and_second().await;
    let token = must(first.device.driver.to_device_token().await);
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;

    push_is_killed_at(point, &first.device.dir, &server.url).await;

    let left = must(first.device.driver.to_device_token().await);
    assert_eq!(left != token, token_moved, "{point}");
    assert_eq!(handed_over(&first).await.is_some(), token_moved, "{point}");
    first.synced().await;
    until_requested(&first, &flow_id).await;
    first.synced().await;
    assert_eq!(handed_over(&first).await, None);
    assert_eq!(first.security.flows().len(), 1);
    emoji_go_through(&server, &first, &second, &flow_id).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_push_killed_before_its_save_leaves_the_request_with_the_server() {
    a_push_killed_at("handover.commit.before", false).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_push_killed_after_its_save_leaves_the_request_with_the_app() {
    a_push_killed_at("handover.commit.after", true).await;
}

/// The app as a process that just started finds it in `dir`.
async fn app_at(dir: &Path, url: &str) -> Account {
    let device = TestDevice::at(dir, url, ALICE, "FIRST", Holder::MainApp).await;
    let tasks = AccountTasks::new();
    let security = Security::new(
        device.driver.clone(),
        device.net.clone(),
        Arc::new(device.state.clone()),
        tasks.clone(),
        machine_messages_of(&device),
    );
    Account {
        device,
        security,
        tasks,
    }
}

/// The app in `dir` and another device of Alice, which know of each other.
/// The app does not run.
async fn an_app_that_is_not_running(dir: &Path) -> (TestServer, Peer) {
    let server = TestServer::start().await;
    let app = app_at(dir, &server.url).await;
    must(app.device.driver.upload_device_keys(&app.device.net).await);
    let (net, outgoing) = (&app.device.net, &app.device.outgoing);
    let bootstrapping = app
        .device
        .driver
        .bootstrap_cross_signing_if_needed(net, outgoing, None);
    must(bootstrapping.await);
    let second = Peer::new(&server, ALICE, "SECOND").await;
    app.queried(ALICE).await;
    second.0.queried(ALICE).await;
    app.device.close().await;
    (server, second)
}

/// What the child process of the app's crash tests runs: the app starts and
/// takes in what was kept for it.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "the workload of the crash tests, run by them in a child process"]
async fn app_workload() {
    let Some(dir) = env::var_os(DIR).map(PathBuf::from) else {
        return;
    };
    let app = app_at(&dir, &must(env::var(URL))).await;
    app.synced().await;
}

/// The app dies with the events in its machine and still in the store.
async fn the_app_is_killed_before_it_lets_go(dir: &Path, url: &str) {
    killed_at("handover.replay.after", "app_workload", dir, url).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_request_the_app_died_with_is_shown_once_by_the_next_one() {
    let dir = scratch_dir("app");
    let (server, second) = an_app_that_is_not_running(&dir).await;
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    push_takes_in_at(&dir, &server).await;
    the_app_is_killed_before_it_lets_go(&dir, &server.url).await;
    let sent = requests_to(&server, TO_DEVICE);

    let app = app_at(&dir, &server.url).await;
    app.synced().await;

    until_requested(&app, &flow_id).await;
    app.synced().await;
    flushed(&app).await;
    assert_eq!(handed_over(&app).await, None);
    assert_eq!(app.security.flows().len(), 1);
    assert_eq!(requests_to(&server, TO_DEVICE), sent);
    emoji_go_through(&server, &app, &second, &flow_id).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_cancelled_request_the_app_died_with_ends_once_for_the_next_one() {
    let dir = scratch_dir("app");
    let (server, second) = an_app_that_is_not_running(&dir).await;
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    second.send(second.request(ALICE, &flow_id).cancel()).await;
    push_takes_in_at(&dir, &server).await;
    the_app_is_killed_before_it_lets_go(&dir, &server.url).await;
    let sent = requests_to(&server, TO_DEVICE);

    let app = app_at(&dir, &server.url).await;
    app.synced().await;

    let flow = until_ended(&app, &flow_id).await;
    assert!(flow.cancellation.is_some_and(|by| !by.cancelled_by_us));
    app.synced().await;
    flushed(&app).await;
    assert_eq!(handed_over(&app).await, None);
    assert_eq!(app.security.flows().len(), 1);
    assert_eq!(requests_to(&server, TO_DEVICE), sent);
}

/// The app that asked is gone, and with it the request the other device
/// accepted and then cancelled. No app that starts later knows that request,
/// so it has nothing to show and nothing to answer, however often it is
/// given the two steps.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn an_answer_to_a_request_of_an_app_that_is_gone_is_answered_by_no_later_one() {
    let dir = scratch_dir("app");
    let (server, second) = an_app_that_is_not_running(&dir).await;
    let asking = Peer(app_at(&dir, &server.url).await);
    let flow_id = asking
        .requests_with(ALICE, "SECOND", vec![VerificationMethod::SasV1])
        .await;
    asking.0.device.close().await;
    second
        .accepts(ALICE, &flow_id, vec![VerificationMethod::SasV1])
        .await;
    second.send(second.request(ALICE, &flow_id).cancel()).await;
    push_takes_in_at(&dir, &server).await;
    the_app_is_killed_before_it_lets_go(&dir, &server.url).await;
    let sent = requests_to(&server, TO_DEVICE);

    let app = app_at(&dir, &server.url).await;
    app.synced().await;

    flushed(&app).await;
    assert_eq!(handed_over(&app).await, None);
    assert!(app.security.flows().is_empty());
    assert_eq!(requests_to(&server, TO_DEVICE), sent);
}

/// The second device asks, the app takes the request in and the user turns
/// it down. The server goes by position, and the next request of the app has
/// not reached it yet, so it still holds the request.
async fn turned_down_with_the_request_still_on_the_server() -> (TestServer, Account, Peer, String) {
    let (server, first, second) = first_and_second().await;
    server.state().acknowledges_by_position = true;
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    first.synced().await;
    until_requested(&first, &flow_id).await;
    must(first.security.cancel_verification(ALICE, &flow_id).await);
    flushed(&first).await;
    until_ended(&first, &flow_id).await;
    assert_eq!(server.state().unacknowledged(ALICE, "FIRST"), 1);
    (server, first, second, flow_id)
}

/// An app that starts again knows nothing of the request any more, and would
/// show it once more if it were handed over.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_the_app_took_in_is_not_handed_over_by_a_server_that_goes_by_position() {
    let (server, first, _second, flow_id) =
        turned_down_with_the_request_still_on_the_server().await;

    push_takes_in(&first, &server).await;

    assert_eq!(handed_over(&first).await, None);
    first.device.driver.close().await;
    let again = app_at(&first.device.dir, &server.url).await;
    again.synced().await;
    assert!(again.security.flows().is_empty());
    let machine = again.device.driver.machine();
    assert!(
        machine
            .get_verification_request(&user(ALICE), &flow_id)
            .is_none()
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_came_after_a_request_the_app_took_in_is_handed_over_all_the_same() {
    let (server, first, second, flow_id) = turned_down_with_the_request_still_on_the_server().await;
    second.send(second.request(ALICE, &flow_id).cancel()).await;

    push_takes_in(&first, &server).await;

    let waiting = handed_over(&first).await.unwrap_or_default();
    let waiting: Vec<Value> = must(serde_json::from_slice(&waiting));
    let types: Vec<_> = waiting
        .iter()
        .map(|waiting| waiting["event"]["type"].as_str())
        .collect();
    assert_eq!(types, [Some("m.key.verification.cancel")]);
}

/// Continuwuity forgot the connection of the app, which starts over and is
/// sent what it took in last once more.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_the_app_took_in_is_not_taken_in_again_once_its_position_is_reset() {
    let (server, first, _second, flow_id) =
        turned_down_with_the_request_still_on_the_server().await;
    server.state().forget_positions();
    let mut sync = first.device.e2ee_sync().await;
    assert!(matches!(must(sync.round().await), Round::Failed(_)));

    let Round::Applied(changes) = must(sync.round().await) else {
        panic!("the round was not applied");
    };

    first
        .security
        .on_to_device_events(&changes.to_device_events)
        .await;
    assert!(changes.to_device_events.is_empty());
    let machine = first.device.driver.machine();
    assert!(
        machine
            .get_verification_request(&user(ALICE), &flow_id)
            .is_none()
    );
}

/// The app dies once the round that brought the request is in the crypto
/// store and before its position is, so the next one asks from where the
/// one before left off. A server that goes by `since` does not send the
/// request again, and neither does the app take it in again from one that
/// goes by position.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_request_the_app_died_with_before_its_position_was_saved_is_taken_in_once() {
    let dir = scratch_dir("app");
    let (server, second) = an_app_that_is_not_running(&dir).await;
    server.state().acknowledges_by_position = true;
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    killed_at("crypto.sync.pos.before", "app_workload", &dir, &server.url).await;

    let app = app_at(&dir, &server.url).await;
    app.synced().await;

    assert_eq!(server.state().unacknowledged(ALICE, "FIRST"), 1);
    assert!(app.security.flows().is_empty());
    let machine = app.device.driver.machine();
    assert!(
        machine
            .get_verification_request(&user(ALICE), &flow_id)
            .is_none()
    );
}

async fn kept_as_sent_to(app: &Account) -> Option<Vec<Option<String>>> {
    let machine = app.device.driver.machine();
    let kept = must(machine.store().get_custom_value(SENT_TO_THE_APP).await)?;
    let kept: Vec<Value> = must(serde_json::from_slice(&kept));
    let types = kept
        .iter()
        .map(|event| event["type"].as_str().map(str::to_owned));
    Some(types.collect())
}

/// What the app keeps is of the last batch the server sent it with to-device
/// messages: not of what was handed over, nor of a batch without any.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_app_keeps_the_steps_of_the_last_batch_with_to_device_messages() {
    let (server, first, second) = first_and_second().await;
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    first.synced().await;
    until_requested(&first, &flow_id).await;
    let request = Some(vec![Some("m.key.verification.request".to_owned())]);
    assert_eq!(kept_as_sent_to(&first).await, request);
    must(first.security.cancel_verification(ALICE, &flow_id).await);
    flushed(&first).await;
    second.send(second.request(ALICE, &flow_id).cancel()).await;
    push_takes_in(&first, &server).await;

    first.synced().await;
    first.synced().await;

    assert_eq!(handed_over(&first).await, None);
    assert_eq!(kept_as_sent_to(&first).await, request);
    let to = BTreeSet::from([(owned_user(ALICE), owned_device("FIRST"))]);
    let reached = second
        .0
        .security
        .send_encrypted_to_devices("m.dummy", &json!({}), &to)
        .await;
    assert_eq!(must(reached), to);
    first.synced().await;
    assert_eq!(kept_as_sent_to(&first).await, None);
}
