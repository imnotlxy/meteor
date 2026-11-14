//! Verifications with another process after the crypto store at every step.
//! What a verification is at lives in the memory of the machine that took its
//! steps in, so the other process has to wait for it to end, and has to get
//! what it came for afterwards.

use super::{
    CryptoStoreAccess, Holder,
    driver::{LEASE_GIVEN_UP, LEASE_TAKEN},
    driver_tests::{ALL_THE_TIME, MovedClock, NEVER, hold_written_again},
    pause::{self, Pause},
    security_tests::{Account, verification_room},
    take_in_waiting_keys,
    test_server::{ALICE, BOB, TestDevice, TestServer, owned_device, owned_user},
    verification_sas_tests::{
        InRoom, Peer, both_confirmed, first_and_second, first_asks, first_compares_with_second,
        flushed, trusts, until_ended, until_flow, user,
    },
    verification_timeout::stand_in,
};
use matrix_sdk_crypto::UserIdentity;
use meteor_crypto_store::LeaseHold;
use meteor_dto::{VerificationFlowData, VerificationFlowStateData};
use ruma::{
    events::key::verification::{VerificationMethod, cancel::CancelCode},
    room_id,
};
use std::{sync::Arc, time::Duration};
use tokio::{task::JoinHandle, time::timeout};

/// Longer than a lease lasts without its holder renewing it.
const PAST_A_LEASE: Duration = Duration::from_millis(1200);

/// A notification process after the key of a message, which takes the lease
/// of the store the moment it is free.
struct KeySeeker {
    waiting: JoinHandle<TestDevice>,
}

impl KeySeeker {
    /// Starts after a key `sender` sends right now, and is still without the
    /// store when the lease of the app's last guard ran out.
    async fn kept_out_of(app: &Account, server: &TestServer, sender: &TestDevice) -> Self {
        let machine = app.device.driver.machine();
        let (user, device) = (
            machine.user_id().to_string(),
            machine.device_id().to_string(),
        );
        drop(machine);
        sender
            .send_room_key(&user, room_id!("!elsewhere:localhost"))
            .await;
        let (dir, url) = (app.device.dir.clone(), server.url.clone());
        let mut waiting = tokio::spawn(async move {
            let push = TestDevice::at(&dir, &url, &user, &device, Holder::Push).await;
            let taken = take_in_waiting_keys(&push.driver, &push.net).await;
            assert!(taken.is_ok(), "{taken:?}");
            push
        });
        let got_in = timeout(PAST_A_LEASE, &mut waiting).await;
        assert!(got_in.is_err(), "the other process got the store");
        Self { waiting }
    }

    async fn is_still_kept_out(&mut self) {
        let got_in = timeout(PAST_A_LEASE, &mut self.waiting).await;
        assert!(got_in.is_err(), "the other process got the store");
    }

    async fn has_the_key(self) {
        let Ok(push) = self.waiting.await else {
            panic!("the other process failed");
        };
        assert_eq!(push.room_key_count().await, 1);
    }
}

fn never_replaced(app: &Account) -> bool {
    *app.device.driver.rebuilds().borrow() == 0
}

#[derive(Clone, Copy, PartialEq)]
enum Emoji {
    Asked,
    Ready,
    Comparing,
    Confirmed,
    Done,
}

/// The first device of Alice verifies her second one by emoji, with another
/// process after its store from `step` on.
async fn emoji_with_another_process_waiting_from(step: Emoji) {
    let (server, first, second) = first_and_second().await;
    let mut seeker = None;
    let mut arrive_at = async |arrived: Emoji| {
        if arrived == step {
            let sender = &second.0.device;
            seeker = Some(KeySeeker::kept_out_of(&first, &server, sender).await);
        }
    };

    let flow_id = first_asks(&first).await;
    arrive_at(Emoji::Asked).await;
    second
        .accepts(ALICE, &flow_id, vec![VerificationMethod::SasV1])
        .await;
    first.synced().await;
    flushed(&first).await;
    arrive_at(Emoji::Ready).await;
    second.compares_with(&first, ALICE, &flow_id).await;
    arrive_at(Emoji::Comparing).await;
    let confirmed = first.security.confirm_sas(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    until_flow(&first, &flow_id, |flow| {
        flow.state == VerificationFlowStateData::Confirmed
    })
    .await;
    arrive_at(Emoji::Confirmed).await;
    second.synced().await;
    second.confirms(ALICE, &flow_id).await;
    first.synced().await;
    let flow = until_ended(&first, &flow_id).await;
    arrive_at(Emoji::Done).await;

    let state = flow.state;
    let reason = flow.cancellation.map(|cancellation| cancellation.reason);
    assert_eq!(reason, None);
    assert_eq!(state, VerificationFlowStateData::Done);
    assert!(never_replaced(&first));
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
    let Some(seeker) = seeker else {
        panic!("no other process came");
    };
    seeker.has_the_key().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn emoji_go_through_with_another_process_waiting_since_the_request_went_out() {
    emoji_with_another_process_waiting_from(Emoji::Asked).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn emoji_go_through_with_another_process_waiting_since_the_request_was_ready() {
    emoji_with_another_process_waiting_from(Emoji::Ready).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn emoji_go_through_with_another_process_waiting_since_they_were_shown() {
    emoji_with_another_process_waiting_from(Emoji::Comparing).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn emoji_go_through_with_another_process_waiting_since_the_user_confirmed() {
    emoji_with_another_process_waiting_from(Emoji::Confirmed).await;
}

/// The done of this side and the signature it made are still in the machine.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_last_steps_of_a_done_flow_go_out_before_another_process_gets_the_store() {
    emoji_with_another_process_waiting_from(Emoji::Done).await;
}

#[derive(Clone, Copy, PartialEq)]
enum Code {
    Requested,
    Shown,
    Scanned,
    Confirmed,
}

/// Bob shows Alice, who asked him, a code she scans, with another process
/// after his store from `step` on.
async fn a_code_with_another_process_waiting_from(step: Code) {
    use super::verification_qr_tests::{alice_scanned, until_state};
    let server = TestServer::start().await;
    let alice = Peer::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    alice.0.queried(BOB).await;
    bob.queried(ALICE).await;
    let mut seeker = None;
    let mut arrive_at = async |arrived: Code| {
        if arrived == step {
            let sender = &alice.0.device;
            seeker = Some(KeySeeker::kept_out_of(&bob, &server, sender).await);
        }
    };

    let flow_id = alice.requests(BOB, "BOB").await;
    bob.synced().await;
    until_state(&bob, &flow_id, VerificationFlowStateData::Requested).await;
    arrive_at(Code::Requested).await;
    let accepted = bob
        .security
        .accept_verification(ALICE, &flow_id, false)
        .await;
    assert!(accepted.is_ok(), "{accepted:?}");
    until_state(&bob, &flow_id, VerificationFlowStateData::ShowingQrCode).await;
    alice.synced().await;
    arrive_at(Code::Shown).await;
    alice_scanned(&bob, &alice, &flow_id).await;
    arrive_at(Code::Scanned).await;
    let confirmed = bob.security.confirm_qr_scanned(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    arrive_at(Code::Confirmed).await;
    alice.synced().await;
    bob.synced().await;
    let flow = until_ended(&bob, &flow_id).await;

    let state = flow.state;
    let reason = flow.cancellation.map(|cancellation| cancellation.reason);
    assert_eq!(reason, None);
    assert_eq!(state, VerificationFlowStateData::Done);
    assert!(never_replaced(&bob));
    flushed(&bob).await;
    assert!(alice.qr(BOB, &flow_id).is_done());
    let Some(seeker) = seeker else {
        panic!("no other process came");
    };
    seeker.has_the_key().await;
    bob.queried(ALICE).await;
    assert!(trusts(&bob, ALICE).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_code_goes_through_with_another_process_waiting_since_the_request_came() {
    a_code_with_another_process_waiting_from(Code::Requested).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_code_goes_through_with_another_process_waiting_since_it_was_shown() {
    a_code_with_another_process_waiting_from(Code::Shown).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_code_goes_through_with_another_process_waiting_since_it_was_scanned() {
    a_code_with_another_process_waiting_from(Code::Scanned).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_code_goes_through_with_another_process_waiting_since_the_user_confirmed() {
    a_code_with_another_process_waiting_from(Code::Confirmed).await;
}

/// A request in a room comes with the timeline rather than with the
/// to-device messages, and the machine that took it in is kept all the same.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_in_a_room_keeps_other_processes_out() {
    let server = TestServer::start().await;
    let alice = Peer::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    alice.0.queried(BOB).await;
    bob.queried(ALICE).await;
    let mut room = InRoom {
        server: &server,
        alice: &alice,
        bob: &bob,
        seen_by_alice: 0,
        seen_by_bob: 0,
    };
    let machine = alice.0.device.driver.machine();
    let identity = machine.get_identity(&user(BOB), None).await;
    let Ok(Some(UserIdentity::Other(identity))) = identity else {
        panic!("no identity of Bob: {identity:?}");
    };
    drop(machine);
    let methods = Some(vec![VerificationMethod::SasV1]);
    let content = identity.verification_request_content(methods.clone());
    let security = &alice.0.security;
    let sent = security
        .room_events
        .send_verification_request(&security.outgoing, verification_room(), content)
        .await;
    let Ok(flow_id) = sent else {
        panic!("{sent:?}");
    };
    identity.request_verification(verification_room(), &flow_id, methods);

    room.deliver_to_bob().await;

    until_flow(&bob, flow_id.as_str(), |flow| {
        flow.state == VerificationFlowStateData::Requested
    })
    .await;
    let seeker = KeySeeker::kept_out_of(&bob, &server, &alice.0.device).await;
    assert!(never_replaced(&bob));
    let cancelled = bob
        .security
        .cancel_verification(ALICE, flow_id.as_str())
        .await;
    assert!(cancelled.is_ok(), "{cancelled:?}");
    flushed(&bob).await;
    seeker.has_the_key().await;
}

/// A process with no flow to follow has nothing to keep the store for, and
/// one that is killed over its push would keep the app out of it.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_request_a_notification_process_takes_in_places_no_hold() {
    let server = TestServer::start().await;
    let alice = Peer::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    alice.0.queried(BOB).await;
    bob.queried(ALICE).await;
    let dir = bob.device.dir.clone();
    let push = TestDevice::at(&dir, &server.url, BOB, "BOB", Holder::Push).await;
    alice.requests(BOB, "BOB").await;
    let taking_in = pause::arm("crypto.sync.taking_in");

    let taken = tokio::spawn(async move { take_in_waiting_keys(&push.driver, &push.net).await });
    taking_in.until_arrived().await;
    let holds = holds_in(&dir);
    taking_in.release();

    assert_eq!(holds, 0);
    assert!(matches!(taken.await, Ok(Ok(()))));
}

/// The app does, which is what the count above is told from.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_request_the_app_takes_in_places_a_hold() {
    let server = TestServer::start().await;
    let alice = Peer::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    alice.0.queried(BOB).await;
    bob.queried(ALICE).await;
    alice.requests(BOB, "BOB").await;
    let taking_in = pause::arm("crypto.sync.taking_in");

    let (holds, ()) = tokio::join!(
        async {
            taking_in.until_arrived().await;
            let holds = holds_in(&bob.device.dir);
            taking_in.release();
            holds
        },
        bob.synced()
    );

    assert_eq!(holds, 1);
}

/// The first enumeration of what the machine has left to send fails, as a
/// store that is busy for a moment has it fail.
#[tokio::test(crate = "crate::testing::scoped")]
async fn last_steps_that_could_not_be_looked_for_are_kept_until_they_are_out() {
    let (server, first, second, flow_id) = both_confirmed().await;
    pause::fail_next("crypto.verification.steps_left");
    first.synced().await;
    let flow = until_ended(&first, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);

    let seeker = KeySeeker::kept_out_of(&first, &server, &second.0.device).await;

    assert!(!pause::fails("crypto.verification.steps_left"));
    assert!(never_replaced(&first));
    assert!(!server.state().is_cross_signed(ALICE, "SECOND"));
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
    seeker.has_the_key().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_flow_that_timed_out_gives_the_store_to_who_waits() {
    let (server, first, second, flow_id) = first_compares_with_second().await;
    let seeker = KeySeeker::kept_out_of(&first, &server, &second.0.device).await;

    stand_in::set(|_, sas| {
        if let Some(sas) = sas {
            drop(sas.cancel_with_code(CancelCode::Timeout));
        }
        true
    });

    let flow = until_ended(&first, &flow_id).await;
    assert!(flow.cancellation.is_some());
    assert!(never_replaced(&first));
    flushed(&first).await;
    seeker.has_the_key().await;
}

const CAROL: &str = "@carol:localhost";

/// Alice and Carol ask Bob at once, and the machine both flows are in is
/// kept until the last of them is over.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_store_is_kept_until_the_last_of_several_flows_is_over() {
    let server = TestServer::start().await;
    let alice = Peer::new(&server, ALICE, "ALICE").await;
    let carol = Peer::new(&server, CAROL, "CAROL").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    alice.0.queried(BOB).await;
    carol.0.queried(BOB).await;
    bob.queried(ALICE).await;
    bob.queried(CAROL).await;
    let of_alice = alice.requests(BOB, "BOB").await;
    let of_carol = carol.requests(BOB, "BOB").await;
    bob.synced().await;
    let requested =
        |flow: &VerificationFlowData| flow.state == VerificationFlowStateData::Requested;
    until_flow(&bob, &of_alice, requested).await;
    until_flow(&bob, &of_carol, requested).await;
    let mut seeker = KeySeeker::kept_out_of(&bob, &server, &alice.0.device).await;

    let cancelled = bob.security.cancel_verification(ALICE, &of_alice).await;
    assert!(cancelled.is_ok(), "{cancelled:?}");
    flushed(&bob).await;
    seeker.is_still_kept_out().await;
    assert!(never_replaced(&bob));

    let cancelled = bob.security.cancel_verification(CAROL, &of_carol).await;
    assert!(cancelled.is_ok(), "{cancelled:?}");
    flushed(&bob).await;
    seeker.has_the_key().await;
}

const ALMOST_A_LIFETIME: Duration = LeaseHold::LIFETIME.saturating_sub(Duration::from_secs(1));

/// Another process looking at the store of `app`, by the clocks of the test.
async fn another_process(app: &Account) -> CryptoStoreAccess {
    let machine = app.device.driver.machine();
    let (user, device) = (
        owned_user(machine.user_id().as_str()),
        owned_device(machine.device_id().as_str()),
    );
    drop(machine);
    let access = CryptoStoreAccess::open(&app.device.dir, user, device, Holder::Push).await;
    match access {
        Ok(access) => access,
        Err(error) => panic!("{error}"),
    }
}

async fn is_kept_out(process: &CryptoStoreAccess) -> bool {
    match process.lease_is_with_another().await {
        Ok(kept_out) => kept_out,
        Err(error) => panic!("{error}"),
    }
}

/// An app that stops running, suspended or dead, writes nothing any more,
/// and the SDK gives a flow ten minutes from its last step. So each step,
/// of the other side and of the user, has to leave the hold its whole
/// lifetime: almost two of those pass here between any step and the one
/// after the next.
#[tokio::test(crate = "crate::testing::scoped")]
async fn every_step_gives_a_flow_its_whole_time_in_an_app_that_stops_running() {
    let clock = MovedClock::set(NEVER);
    let (_server, first, second) = first_and_second().await;
    let push = another_process(&first).await;

    let flow_id = first_asks(&first).await;
    clock.time_passes(ALMOST_A_LIFETIME);
    second
        .accepts(ALICE, &flow_id, vec![VerificationMethod::SasV1])
        .await;
    first.synced().await;
    flushed(&first).await;
    clock.time_passes(ALMOST_A_LIFETIME);
    assert!(is_kept_out(&push).await);
    second.compares_with(&first, ALICE, &flow_id).await;
    clock.time_passes(ALMOST_A_LIFETIME);
    assert!(is_kept_out(&push).await);
    let confirmed = first.security.confirm_sas(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    clock.time_passes(ALMOST_A_LIFETIME);
    assert!(is_kept_out(&push).await);
    assert!(never_replaced(&first));

    clock.time_passes(Duration::from_secs(2));
    let renewed = the_last_lease_of(&first).await;
    // A running app has the lease until the renewal task of its last guard
    // gives it up, which is no hold.
    given_up(&first, &renewed).await;
    assert!(!is_kept_out(&push).await);
}

/// Has the app take its lease, and returns once the renewal task of that
/// last guard renewed it, as it may well do after the clock moved on: it
/// gives the lease up only once released.
async fn the_last_lease_of(app: &Account) -> Arc<Pause> {
    let driver = &app.device.driver;
    let last_guard = driver.guard().await;
    assert!(last_guard.is_ok(), "{:?}", last_guard.err());
    let renewed = pause::arm_of(LEASE_TAKEN, driver.lease());
    renewed.until_arrived().await;
    drop(last_guard);
    renewed
}

/// Releases the lease [`the_last_lease_of`] the app held on to, and returns
/// once the app gave it up.
async fn given_up(app: &Account, renewed: &Pause) {
    let given_up = pause::arm_of(LEASE_GIVEN_UP, app.device.driver.lease());
    renewed.release();
    given_up.until_arrived().await;
    given_up.release();
}

/// The done and the signature of a flow that took all the time it had are
/// held up after it, and the machine they are in stays the store's.
#[tokio::test(crate = "crate::testing::scoped")]
async fn last_steps_keep_the_store_past_the_time_the_flow_had() {
    let clock = MovedClock::set(ALL_THE_TIME);
    let (server, first, _second, flow_id) = both_confirmed().await;
    let push = another_process(&first).await;
    first.synced().await;
    let flow = until_ended(&first, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);

    for _ in 0..3 {
        clock.time_passes(ALMOST_A_LIFETIME);
        hold_written_again().await;
    }

    assert!(is_kept_out(&push).await);
    assert!(never_replaced(&first));
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
    // The lease of the app's last guard has to run out as well.
    clock.time_passes(Duration::from_secs(1));
    let taken = push.driver().await;
    assert!(taken.is_ok(), "{:?}", taken.err());
}

fn holds_in(dir: &std::path::Path) -> u32 {
    let connection = rusqlite::Connection::open(dir.join(meteor_crypto_store::DATABASE_NAME));
    let holds = connection.and_then(|connection| {
        connection.query_row(
            "SELECT count(*) FROM lease_locks WHERE key = 'lease_hold'",
            [],
            |row| row.get(0),
        )
    });
    match holds {
        Ok(holds) => holds,
        Err(error) => panic!("{error}"),
    }
}
