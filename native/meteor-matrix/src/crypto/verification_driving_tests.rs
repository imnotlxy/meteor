//! What runs a flow, with real `VerificationRequest` and `Sas` objects of the
//! machine and a test server that answers when told.
//!
//! The SDK's clock is the real one, and the shortest of its timeouts takes
//! longer than a test may, so [`stand_in`] answers for `timed_out` and does
//! what the machine does on a timeout. The tests name which clock runs: the
//! checks of a comparison run on Tokio's real clock and take a second, and the
//! one of a request is ten minutes off and runs on Tokio's paused clock.

use super::{
    security_tests::{
        Account, REQUEST_ID, asked_to_verify, cancel_from_alice, room_events, start_from_alice,
        verification_room,
    },
    test_server::{ALICE, TestServer},
    verification::RoomTimeline,
    verification_timeout::stand_in,
};
use crate::crypto::pause;
use futures_util::FutureExt;
use matrix_sdk_crypto::EncryptionSyncChanges;
use meteor_dto::{VerificationCancelCodeData, VerificationFlowData, VerificationFlowStateData};
use meteor_net::testing::{HeldAnswers, Route};
use ruma::{
    api::client::sync::sync_events::DeviceLists, events::key::verification::cancel::CancelCode,
    user_id,
};
use serde_json::json;
use std::{
    collections::BTreeMap,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

const ACCEPT: &str = "/send/m.key.verification.accept";
const CANCEL: &str = "/send/m.key.verification.cancel";
const ENCRYPTION_STATE: &str = "/state/m.room.encryption";

fn answer_room_sends(server: &TestServer, step: &'static str) {
    let mut state = server.state();
    state.failures.push((
        ENCRYPTION_STATE,
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_NOT_FOUND", "error": "Event not found." }),
        ),
    ));
    let sent = Route::ok(json!({ "event_id": format!("$sent{step}") }));
    state.failures.push((step, sent));
}

/// Alice's start is in, which has Bob's flow send its accept.
async fn alice_started(server: &TestServer, bob: &Account) {
    answer_room_sends(server, "/send/m.key.verification.ready");
    let accepted = bob
        .security
        .accept_verification(ALICE, REQUEST_ID, false)
        .await;
    assert!(accepted.is_ok(), "{accepted:?}");
    answer_room_sends(server, ACCEPT);
    let driver = &bob.device.driver;
    let Ok(guard) = driver.guard().await else {
        panic!("no guard");
    };
    let flow_steps = driver.inner.flow_steps.lock().await;
    let taken_in = guard.receive_verification_event(&start_from_alice()).await;
    assert!(taken_in.is_ok());
    drop(flow_steps);
    drop(guard);
}

async fn until_flow(bob: &Account, wanted: impl Fn(&VerificationFlowData) -> bool) {
    let mut changes = bob.security.status_changes();
    while !bob.security.flows().iter().any(&wanted) {
        assert!(changes.changed().await.is_ok());
    }
}

fn cancelled(flow: &VerificationFlowData) -> bool {
    flow.state == VerificationFlowStateData::Cancelled
}

/// Every task of the flow is done: the one following it and those sending
/// for it, a cancel excepted, which goes out by itself.
async fn until_flow_and_sends_stopped(bob: &Account, tasks_of_others: usize) {
    let mut running = bob.security.verification.running_flows.subscribe();
    assert!(running.wait_for(|running| *running == 0).await.is_ok());
    while bob.tasks.running_tasks() > tasks_of_others {
        tokio::task::yield_now().await;
    }
}

/// What runs besides the flow, which has already started.
fn tasks_of_others(bob: &Account) -> usize {
    bob.tasks.running_tasks() - 1
}

/// Times out what is compared as the machine does, once `over` is set.
fn comparison_times_out_on(over: Arc<AtomicBool>) {
    stand_in::set(move |_, sas| {
        let timed_out = over.load(Ordering::SeqCst);
        if timed_out && let Some(sas) = sas {
            drop(sas.cancel_with_code(CancelCode::Timeout));
        }
        timed_out
    });
}

fn hold_accept(server: &TestServer) -> HeldAnswers {
    server.requests.hold(ACCEPT)
}

/// Tokio's real clock: the comparison is checked on once a second.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_comparison_ends_on_time_with_no_sync_coming() {
    let over = Arc::new(AtomicBool::new(false));
    comparison_times_out_on(over.clone());
    let (server, bob) = asked_to_verify().await;
    alice_started(&server, &bob).await;

    over.store(true, Ordering::SeqCst);

    until_flow(&bob, cancelled).await;
    let flows = bob.security.flows();
    let cancellation = flows.first().and_then(|flow| flow.cancellation.as_ref());
    assert!(cancellation.is_some_and(|cancellation| {
        matches!(cancellation.code, VerificationCancelCodeData::Timeout)
            && cancellation.cancelled_by_us
    }));
}

/// Tokio's paused clock, as the request only gets looked at when its ten
/// minutes are up. Those are what the real object says is left of them.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_is_looked_at_when_its_time_is_up_with_no_sync_coming() {
    let (_server, bob) = asked_to_verify().await;
    let request = bob
        .device
        .driver
        .machine()
        .get_verification_request(user_id!("@alice:localhost"), REQUEST_ID);
    let Some(left) = request.map(|request| request.time_remaining()) else {
        panic!("no request");
    };
    stand_in::set(|request, _| {
        drop(request.cancel());
        true
    });
    tokio::time::pause();
    let start = tokio::time::Instant::now();

    until_flow(&bob, cancelled).await;

    assert!(start.elapsed() + std::time::Duration::from_secs(1) >= left);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_comparison_ends_on_time_with_its_accept_hanging() {
    let over = Arc::new(AtomicBool::new(false));
    comparison_times_out_on(over.clone());
    let (server, bob) = asked_to_verify().await;
    let accept = hold_accept(&server);
    alice_started(&server, &bob).await;
    accept.until_arrived().await;

    over.store(true, Ordering::SeqCst);

    until_flow(&bob, cancelled).await;
    accept.until_hung_up().await;
}

/// The outgoing loop is not running here: each pass is one of its rounds,
/// the first offline and the next once the network is back.
#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_goes_past_a_hanging_accept_and_out_once_the_network_is_back() {
    stand_in::set(|_, _| false);
    let (server, bob) = asked_to_verify().await;
    let tasks_before = tasks_of_others(&bob);
    let accept = hold_accept(&server);
    alice_started(&server, &bob).await;
    accept.until_arrived().await;
    server.state().failures.push((CANCEL, Route::hang_up()));

    let cancelled_here = bob.security.cancel_verification(ALICE, REQUEST_ID).await;
    assert!(cancelled_here.is_ok(), "{cancelled_here:?}");

    until_flow(&bob, cancelled).await;
    let cancelled_here = bob.security.cancel_verification(ALICE, REQUEST_ID).await;
    assert!(cancelled_here.is_ok(), "{cancelled_here:?}");
    accept.until_hung_up().await;
    until_flow_and_sends_stopped(&bob, tasks_before).await;
    let offline = bob.security.outgoing.send_pending().await;
    assert!(offline.is_err());
    answer_room_sends(&server, CANCEL);
    let online = bob.security.outgoing.send_pending().await;
    assert!(online.is_ok(), "{online:?}");
    let sent_again = bob.security.outgoing.send_pending().await;
    assert!(sent_again.is_ok(), "{sent_again:?}");
    assert_eq!(server.requests.count(CANCEL), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_other_side_cancelling_ends_a_flow_and_its_hanging_accept() {
    stand_in::set(|_, _| false);
    let (server, bob) = asked_to_verify().await;
    let tasks_before = tasks_of_others(&bob);
    let accept = hold_accept(&server);
    alice_started(&server, &bob).await;
    accept.until_arrived().await;

    bob.security
        .on_room_timeline(RoomTimeline {
            room_id: verification_room(),
            events: &room_events(&[cancel_from_alice()]),
            gap_before: None,
        })
        .await;

    until_flow(&bob, cancelled).await;
    accept.until_hung_up().await;
    until_flow_and_sends_stopped(&bob, tasks_before).await;
}

/// The machine is what has flows done, which takes the other side's keys; the
/// flow finds out at its next check, on Tokio's real clock.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_done_flow_stops_being_looked_at() {
    stand_in::set(|_, _| false);
    let (server, bob) = asked_to_verify().await;
    let tasks_before = tasks_of_others(&bob);
    alice_started(&server, &bob).await;
    stand_in::set(|_, _| true);

    bob.security.finish_flow_for_test(ALICE, REQUEST_ID);

    until_flow_and_sends_stopped(&bob, tasks_before).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_ending_account_takes_a_flow_and_its_hanging_accept_along() {
    stand_in::set(|_, _| false);
    let (server, bob) = asked_to_verify().await;
    let accept = hold_accept(&server);
    alice_started(&server, &bob).await;
    accept.until_arrived().await;

    bob.tasks.end().await;

    accept.until_hung_up().await;
    assert_eq!(bob.tasks.running_tasks(), 0);
}

/// The sync the flow's timeout has the machine take in waits for one that is
/// going on, or both would write what the machine holds at once.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_empty_sync_waits_for_a_real_one() {
    let (_server, bob) = asked_to_verify().await;
    let driver = &bob.device.driver;
    let Ok(guard) = driver.guard().await else {
        panic!("no guard");
    };
    let real_sync = pause::arm("crypto.sync.taking_in");
    let device_lists = DeviceLists::new();
    let one_time_keys = BTreeMap::new();
    let mut taking_in = Box::pin(driver.receive_sync(
        &guard,
        EncryptionSyncChanges {
            to_device_events: Vec::new(),
            changed_devices: &device_lists,
            one_time_keys_counts: &one_time_keys,
            unused_fallback_keys: None,
            next_batch_token: Some("next".to_owned()),
        },
    ));
    tokio::select! {
        _ = &mut taking_in => panic!("the sync went past its pause"),
        () = real_sync.until_arrived() => {}
    }
    let empty_sync = pause::arm("crypto.sync.taking_in");
    let mut going_over = Box::pin(driver.go_over_verifications());
    for _ in 0..100 {
        assert!((&mut going_over).now_or_never().is_none());
        tokio::task::yield_now().await;
    }
    assert!(empty_sync.until_arrived().now_or_never().is_none());

    real_sync.release();
    empty_sync.release();

    let (taken_in, gone_over) = tokio::join!(taking_in, going_over);
    assert!(taken_in.is_ok());
    assert!(gone_over.is_ok(), "{gone_over:?}");
}
