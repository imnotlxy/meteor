use super::{
    CryptoError, Holder, OwnVerification, Round,
    outgoing::{InFlight, Kind, MAX_CONCURRENT_REQUESTS},
    pause,
    test_server::{ALICE, BOB, TestDevice, TestServer, owned_device},
};
use crate::testing::scratch_dir;
use matrix_sdk_crypto::{
    store::types::Changes,
    types::requests::AnyOutgoingRequest,
    vodozemac::olm::{Account, OlmMessage, SessionConfig},
};
use meteor_net::testing::{HeldAnswers, Route};
use ruma::{OwnedUserId, SecondsSinceUnixEpoch, TransactionId, UserId, room_id, uint, user_id};
use serde_json::{Value, json};
use std::{path::Path, sync::Arc};
use tokio::sync::Semaphore;

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_first_pass_puts_device_and_one_time_keys_on_the_server() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;

    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    let upload = server.requests.json_body("/keys/upload");
    assert!(upload.is_some_and(|upload| upload["device_keys"].is_object()));
    assert!(server.state().one_time_key_count(ALICE, "ALICE") > 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_keys_of_a_new_device_go_up_once() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;

    let uploaded = alice.driver.upload_device_keys(&alice.net).await;
    let sent = alice.outgoing.send_pending().await;

    assert!(uploaded.is_ok(), "{uploaded:?}");
    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(
        server
            .requests
            .json_bodies("/keys/upload")
            .iter()
            .filter(|upload| upload["device_keys"].is_object())
            .count(),
        1
    );
    assert!(server.requests.has("/keys/query"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_an_answer_brings_up_goes_out_in_the_same_pass() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    let sent = bob.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let tracked = alice
        .driver
        .machine()
        .update_tracked_users([user_id!("@bob:localhost")])
        .await;
    assert!(tracked.is_ok(), "{tracked:?}");

    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    let pending = alice.driver.machine().outgoing_requests().await;
    assert!(
        matches!(&pending, Ok(pending) if pending.is_empty()),
        "{pending:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_request_stays_for_the_next_pass() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    server.state().failures = vec![(
        "/keys/upload",
        Route::with_status(
            "400 Bad Request",
            json!({ "errcode": "M_BAD_JSON", "error": "no" }),
        ),
    )];

    let failed = alice.outgoing.send_pending().await;
    assert!(failed.is_err());
    assert_eq!(server.state().one_time_key_count(ALICE, "ALICE"), 0);
    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert!(server.state().one_time_key_count(ALICE, "ALICE") > 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn rate_limits_are_waited_out_within_a_pass() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let throttled = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow down" }),
    )
    .with_header("retry-after", "0");
    server.state().failures = vec![
        ("/keys/upload", throttled.clone()),
        ("/keys/upload", throttled),
    ];

    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count("/keys/upload"), 3);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_loop_sends_when_woken() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let first_upload = server.requests.hold("/keys/upload");
    let outgoing = alice.outgoing.clone();
    let running = tokio::spawn(async move { outgoing.run().await });
    first_upload.until_arrived().await;
    first_upload.release();

    let query = server.requests.hold("/keys/query");
    let tracked = alice
        .driver
        .machine()
        .update_tracked_users([user_id!("@bob:localhost")])
        .await;
    assert!(tracked.is_ok(), "{tracked:?}");
    alice.driver.wake_outgoing();

    query.until_arrived().await;
    query.release();
    running.abort();
}

/// The machine drops every device of a user that an answer leaves out, and
/// an answer from before a device signed in can come in after one from after.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_that_comes_in_late_leaves_newer_devices_known() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let _bob = signed_in_bob(&server, "BOB").await;
    let before_the_login = HeldAnswers::default();
    let answer = answer_about_bob(&server).held_by(&before_the_login);
    server.state().failures.push(("/keys/query", answer));
    let late = query_in_background(&alice, BOB);
    before_the_login.until_arrived().await;

    let _new_login = signed_in_bob(&server, "BOB2").await;
    let queried = alice
        .outgoing
        .query_users([user_id!("@bob:localhost")].into_iter())
        .await;
    assert!(queried.is_ok(), "{queried:?}");
    assert!(knows_device(&alice, "BOB2").await);
    before_the_login.release();
    let queried = late.await;

    assert!(matches!(queried, Ok(Ok(()))), "{queried:?}");
    assert!(knows_device(&alice, "BOB2").await);
    assert!(knows_device(&alice, "BOB").await);
}

/// A query the server turned away is asked anew when sent again, so its
/// answer is as new as the attempt that got it, not as the first.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_to_a_query_sent_again_is_as_new_as_the_attempt() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let _bob = signed_in_bob(&server, "BOB").await;
    let first_attempt = HeldAnswers::default();
    let before_the_login = HeldAnswers::default();
    let throttled = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow down" }),
    )
    .with_header("retry-after", "0");
    let answer = answer_about_bob(&server);
    server.state().failures.extend([
        ("/keys/query", throttled.held_by(&first_attempt)),
        ("/keys/query", answer.held_by(&before_the_login)),
    ]);
    let sent_again = query_in_background(&alice, BOB);
    first_attempt.until_arrived().await;
    let late = query_in_background(&alice, BOB);
    before_the_login.until_arrived().await;

    let _new_login = signed_in_bob(&server, "BOB2").await;
    first_attempt.release();
    let queried = sent_again.await;
    assert!(matches!(queried, Ok(Ok(()))), "{queried:?}");
    assert!(knows_device(&alice, "BOB2").await);
    before_the_login.release();
    let queried = late.await;

    assert!(matches!(queried, Ok(Ok(()))), "{queried:?}");
    assert!(knows_device(&alice, "BOB2").await);
}

/// The machine leaves a server an answer names as unreachable out of queries
/// for a while, which an answer from before it was reached must not bring
/// back.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_unreachable_in_an_answer_that_comes_in_late_is_still_asked() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let carol = user_id!("@carol:remote");
    let unreachable = HeldAnswers::default();
    let answer = Route::ok(json!({ "device_keys": {}, "failures": { "remote": {} } }));
    server
        .state()
        .failures
        .push(("/keys/query", answer.held_by(&unreachable)));
    let late = query_in_background(&alice, carol.as_str());
    unreachable.until_arrived().await;

    let queried = alice.outgoing.query_users([carol].into_iter()).await;
    assert!(queried.is_ok(), "{queried:?}");
    unreachable.release();
    let queried = late.await;
    assert!(matches!(queried, Ok(Ok(()))), "{queried:?}");
    let machine = alice.driver.machine();
    let tracked = machine.update_tracked_users([carol]).await;
    assert!(tracked.is_ok(), "{tracked:?}");
    let requests = machine.outgoing_requests().await;

    let requests = requests.unwrap_or_else(|error| panic!("no requests: {error}"));
    let asks_about_carol = requests.iter().any(|request| {
        matches!(
            request.request(),
            AnyOutgoingRequest::KeysQuery(query) if query.device_keys.contains_key(carol)
        )
    });
    assert!(asks_about_carol);
}

/// A process beside the app asks for the devices of those it sends to on its
/// own, and takes the answer in under the lease, maybe after the main app
/// took in a newer one and saw Bob up to date. An answer from before a
/// device signed in then leaves the device known, and Bob asked about again,
/// as that process can't tell which of the two answers is the newer one.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn an_answer_another_process_takes_in_late_leaves_newer_devices_known() {
    let server = TestServer::start().await;
    let dir = scratch_dir("late-elsewhere");
    let main = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let _bob = signed_in_bob(&server, "BOB").await;
    let bob = user_id!("@bob:localhost");
    let guard = main.driver.guard().await;
    let guard = guard.unwrap_or_else(|error| panic!("no lease: {error}"));
    let tracked = guard.update_tracked_users([bob]).await;
    assert!(tracked.is_ok(), "{tracked:?}");
    drop(guard);
    let beside = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::Push).await;
    let before_the_login = HeldAnswers::default();
    let answer = answer_about_bob(&server).held_by(&before_the_login);
    server.state().failures.push(("/keys/query", answer));
    let outgoing = beside.outgoing.clone();
    let late = tokio::spawn(async move {
        let users = [bob.to_owned()].into_iter().collect();
        outgoing.query_unknown_devices(&users).await
    });
    before_the_login.until_arrived().await;

    let _new_login = signed_in_bob(&server, "BOB2").await;
    let sent = main.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    assert!(knows_device(&main, "BOB2").await);
    assert!(!is_dirty(&main, bob).await);
    before_the_login.release();
    let queried = late.await;

    assert!(matches!(queried, Ok(Ok(()))), "{queried:?}");
    assert!(knows_device(&beside, "BOB2").await);
    assert!(is_dirty(&beside, bob).await);
    let queries = server.requests.count("/keys/query");
    let sent = main.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count("/keys/query"), queries + 1);
    assert!(knows_device(&main, "BOB2").await);
}

/// The record of an answer covers what another process took in before the
/// machine has the answer. Should the machine fail to take it in, an answer
/// asked earlier still finds it took in a newer one, and the users of the
/// failed one are asked about again.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn an_answer_the_machine_failed_to_take_in_still_outdates_earlier_ones() {
    let server = TestServer::start().await;
    let dir = scratch_dir("failed-over-elsewhere");
    let main = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let _bob = signed_in_bob(&server, "BOB").await;
    let bob = user_id!("@bob:localhost");
    let guard = main.driver.guard().await;
    let guard = guard.unwrap_or_else(|error| panic!("no lease: {error}"));
    let tracked = guard.update_tracked_users([bob]).await;
    assert!(tracked.is_ok(), "{tracked:?}");
    drop(guard);
    let sent = main.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let beside = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::Push).await;
    let before_the_login = HeldAnswers::default();
    let answer = answer_about_bob(&server).held_by(&before_the_login);
    server.state().failures.push(("/keys/query", answer));
    let late = query_in_background(&main, BOB);
    before_the_login.until_arrived().await;

    let _new_login = signed_in_bob(&server, "BOB2").await;
    let queried = beside.outgoing.query_users([bob].into_iter()).await;
    assert!(queried.is_ok(), "{queried:?}");
    assert!(knows_device(&beside, "BOB2").await);
    let saving = pause::arm("crypto.save.changes");
    let failing = query_in_background(&main, BOB);
    saving.until_arrived().await;
    pause::fail_next("crypto.save.changes");
    saving.release();
    let failed = failing.await;
    assert!(matches!(failed, Ok(Err(_))), "{failed:?}");
    assert!(!pause::fails("crypto.save.changes"));
    before_the_login.release();
    let queried = late.await;

    assert!(matches!(queried, Ok(Ok(()))), "{queried:?}");
    let guard = beside.driver.guard().await;
    let guard = guard.unwrap_or_else(|error| panic!("no lease: {error}"));
    drop(guard);
    assert!(knows_device(&beside, "BOB2").await);
    assert!(is_dirty(&beside, bob).await);
}

async fn is_dirty(alice: &TestDevice, user: &UserId) -> bool {
    let tracked = alice.driver.machine().store().load_tracked_users().await;
    let tracked = tracked.unwrap_or_else(|error| panic!("no tracked users: {error}"));
    tracked
        .iter()
        .any(|tracked| tracked.user_id == user && tracked.dirty)
}

async fn signed_in_bob(server: &TestServer, device: &str) -> TestDevice {
    let bob = TestDevice::new(server, BOB, device).await;
    let sent = bob.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    bob
}

/// What the server answers about Bob now.
fn answer_about_bob(server: &TestServer) -> Route {
    server
        .state()
        .query_keys(&json!({ "device_keys": { BOB: [] } }))
}

fn query_in_background(
    alice: &TestDevice,
    user: &str,
) -> tokio::task::JoinHandle<Result<(), CryptoError>> {
    let outgoing = alice.outgoing.clone();
    let user = UserId::parse(user);
    tokio::spawn(async move {
        let user = user.map_err(|_| CryptoError::ShuttingDown)?;
        outgoing.query_users([&*user].into_iter()).await
    })
}

async fn knows_device(alice: &TestDevice, device: &str) -> bool {
    let device = owned_device(device);
    let known = alice
        .driver
        .machine()
        .get_device(user_id!("@bob:localhost"), &device, None)
        .await;
    matches!(known, Ok(Some(_)))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_login_starts_out_unverified_once_its_device_is_known() {
    let server = TestServer::start().await;
    let dir = scratch_dir("own-verification");
    let alice = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let verification = alice.driver.own_verification();
    assert_eq!(*verification.borrow(), OwnVerification::Unknown);

    let uploaded = alice.driver.upload_device_keys(&alice.net).await;

    assert!(uploaded.is_ok(), "{uploaded:?}");
    assert_eq!(*verification.borrow(), OwnVerification::Unverified);
}

/// More users than the machine puts in one keys query.
#[tokio::test(crate = "crate::testing::scoped")]
async fn every_part_of_a_large_keys_query_goes_out() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let users: Vec<OwnedUserId> = (0..500)
        .filter_map(|user| UserId::parse(format!("@user{user}:localhost")).ok())
        .collect();
    let tracked = alice
        .driver
        .machine()
        .update_tracked_users(users.iter().map(AsRef::as_ref))
        .await;
    assert!(tracked.is_ok(), "{tracked:?}");
    let queries = server.requests.count("/keys/query");

    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count("/keys/query"), queries + 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_so_many_requests_are_on_their_way_at_once() {
    let mut in_flight = InFlight::default();
    let started = Arc::new(Semaphore::new(0));
    let answered = Arc::new(Semaphore::new(0));
    for _ in 0..=MAX_CONCURRENT_REQUESTS {
        let started = started.clone();
        let answered = answered.clone();
        in_flight.start(TransactionId::new(), Kind::Other, async move {
            started.add_permits(1);
            let answer = answered.acquire().await;
            assert!(answer.is_ok());
            answer.map(drop).map_err(|_| CryptoError::ShuttingDown)
        });
    }

    let first = started.acquire_many(MAX_CONCURRENT_REQUESTS as u32).await;
    assert!(first.is_ok());
    tokio::task::yield_now().await;
    assert_eq!(started.available_permits(), 0);

    answered.add_permits(MAX_CONCURRENT_REQUESTS + 1);
    let last = started.acquire().await;
    assert!(last.is_ok());
}

const KEY_CLAIM: &str = "/keys/claim";
const SECRET_REQUEST: &str = "/sendToDevice/m.secret.request";

/// An Olm message that no session of the receiver decrypts, in the form that
/// can't start a new one either.
fn undecryptable_message() -> Value {
    let sender = Account::new();
    let mut receiver = Account::new();
    receiver.generate_one_time_keys(1);
    let Some(one_time_key) = receiver.one_time_keys().into_values().next() else {
        panic!("no one-time key");
    };
    let outbound = sender.create_outbound_session(
        SessionConfig::version_1(),
        receiver.curve25519_key(),
        one_time_key,
    );
    let Ok(mut outbound) = outbound else {
        panic!("no session");
    };
    let Ok(OlmMessage::PreKey(pre_key)) = outbound.encrypt("hello") else {
        panic!("not a pre-key message");
    };
    let Ok(mut inbound) = receiver.create_inbound_session(
        SessionConfig::version_1(),
        sender.curve25519_key(),
        &pre_key,
    ) else {
        panic!("no session");
    };
    let Ok(answer @ OlmMessage::Normal(_)) = inbound.session.encrypt("hello") else {
        panic!("not a normal message");
    };
    match serde_json::to_value(&answer) {
        Ok(message) => message,
        Err(error) => panic!("{error}"),
    }
}

/// Takes a turn as another process, so that Alice's next guard reads the
/// sessions from the store again.
async fn make_olm_sessions_old(server: &TestServer, dir: &Path, sender_key: &str) {
    let push = TestDevice::at(dir, &server.url, ALICE, "ALICE", Holder::Push).await;
    let turn = push.driver.guard().await;
    assert!(turn.is_ok());
    let store = &push.driver.inner.store;
    let Ok(Some(mut sessions)) = store.get_sessions(sender_key).await else {
        panic!("no sessions");
    };
    for session in &mut sessions {
        session.creation_time = SecondsSinceUnixEpoch(uint!(0));
    }
    let changes = Changes {
        sessions,
        ..Default::default()
    };
    let saved = store.save_changes(changes).await;
    assert!(saved.is_ok(), "{saved:?}");
}

async fn round(alice: &TestDevice) {
    let mut sync = alice.e2ee_sync().await;
    let round = sync.round().await;
    assert!(matches!(round, Ok(Round::Applied(_))));
}

/// Alice, whose hour-old session with Bob just broke, right after the round
/// that showed it. That round also leaves a key upload and a keys query to
/// do, and she has a to-device message waiting.
async fn with_a_broken_session(server: &TestServer, dir: &Path, bob: &TestDevice) -> TestDevice {
    let alice = TestDevice::at(dir, &server.url, ALICE, "ALICE", Holder::MainApp).await;
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let tracked = alice
        .driver
        .machine()
        .update_tracked_users([user_id!("@bob:localhost")])
        .await;
    assert!(tracked.is_ok(), "{tracked:?}");
    let sent = alice.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    bob.send_room_key(ALICE, room_id!("!room:localhost")).await;
    round(&alice).await;

    let bob_key = bob.driver.machine().identity_keys().curve25519.to_base64();
    make_olm_sessions_old(server, dir, &bob_key).await;
    let alice_key = alice
        .driver
        .machine()
        .identity_keys()
        .curve25519
        .to_base64();

    let asked = match alice.driver.guard().await {
        Ok(guard) => guard.query_missing_secrets_from_other_sessions().await,
        Err(error) => panic!("{error}"),
    };
    assert!(matches!(asked, Ok(true)), "{asked:?}");

    let content: Value = json!({
        "algorithm": "m.olm.v1.curve25519-aes-sha2",
        "sender_key": bob_key,
        "ciphertext": { alice_key: undecryptable_message() },
    });
    {
        let mut state = server.state();
        state.deliver((ALICE, "ALICE"), BOB, "m.room.encrypted", content);
        state.take_one_time_keys(ALICE, "ALICE", 0);
        state.announce_device_change(BOB);
    }
    round(&alice).await;
    alice
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_broken_session_is_replaced_with_one_claim() {
    let server = TestServer::start().await;
    let dir = scratch_dir("broken-session");
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    let sent = bob.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let alice = with_a_broken_session(&server, &dir, &bob).await;
    let bob_key = bob.driver.machine().identity_keys().curve25519.to_base64();
    let claims = server.requests.count(KEY_CLAIM);

    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count(KEY_CLAIM), claims + 1);
    let sessions = alice.driver.inner.store.get_sessions(&bob_key).await;
    assert!(
        matches!(&sessions, Ok(Some(sessions)) if sessions.len() == 2),
        "{sessions:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_key_claim_holds_up_nothing_else() {
    let server = TestServer::start().await;
    let dir = scratch_dir("refused-claim");
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    let sent = bob.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let alice = with_a_broken_session(&server, &dir, &bob).await;
    let queries = server.requests.count("/keys/query");
    let claims = server.requests.count(KEY_CLAIM);
    server.state().failures = vec![(
        KEY_CLAIM,
        Route::with_status(
            "400 Bad Request",
            json!({ "errcode": "M_BAD_JSON", "error": "no" }),
        ),
    )];

    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_err(), "{sent:?}");
    assert!(server.state().one_time_key_count(ALICE, "ALICE") > 0);
    assert!(server.requests.count("/keys/query") > queries);
    assert!(server.requests.has(SECRET_REQUEST));

    let sent = alice.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count(KEY_CLAIM), claims + 2);
}

/// A server that keeps saying later must cost neither the other requests nor
/// the store: while the claim waits, the app's push process can have its turn.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_throttled_key_claim_holds_up_nothing_and_nobody() {
    let server = TestServer::start().await;
    let dir = scratch_dir("throttled-claim");
    let bob = TestDevice::new(&server, BOB, "BOB").await;
    let sent = bob.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let alice = with_a_broken_session(&server, &dir, &bob).await;
    server.state().failures = vec![(
        KEY_CLAIM,
        Route::with_status(
            "429 Too Many Requests",
            json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow down" }),
        )
        .with_header("retry-after", "3600"),
    )];
    let claim = server.requests.hold(KEY_CLAIM);
    let upload = server.requests.hold("/keys/upload");
    let query = server.requests.hold("/keys/query");
    let to_device = server.requests.hold(SECRET_REQUEST);

    let outgoing = alice.outgoing.clone();
    let running = tokio::spawn(async move { outgoing.run().await });
    claim.until_arrived().await;
    claim.release();
    upload.until_arrived().await;
    upload.release();
    query.until_arrived().await;
    query.release();
    to_device.until_arrived().await;

    let push = TestDevice::at(&dir, &server.url, ALICE, "ALICE", Holder::Push).await;
    let guard = push.driver.guard().await;
    assert!(guard.is_ok());
    drop(guard);

    to_device.release();
    running.abort();
    assert!(running.await.is_err_and(|error| error.is_cancelled()));
    drop(alice.driver.inner.key_claim.lock().await);
}
