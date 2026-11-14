//! Emoji verification run to its end against the test server. The other side
//! is a second machine driven by hand, which can also do what a well-behaved
//! peer would not, such as saying it is done before it is.

use super::{
    pause,
    security_tests::{Account, room_events, verification_room},
    test_server::{ALICE, BOB, TestServer},
    verification::RoomTimeline,
};
use matrix_sdk_crypto::{
    Sas, UserIdentity, Verification, VerificationRequest,
    types::requests::{OutgoingVerificationRequest, ToDeviceRequest},
};
use meteor_dto::{VerificationCancelCodeData, VerificationFlowData, VerificationFlowStateData};
use meteor_net::testing::Route;
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedDeviceId, OwnedUserId,
    events::{
        AnyMessageLikeEvent, MessageLikeEventContent,
        key::verification::{VerificationMethod, cancel::CancelCode},
    },
    serde::Raw,
};
use serde_json::{Value, json};

pub(super) fn user(user: &str) -> OwnedUserId {
    match user.try_into() {
        Ok(user) => user,
        Err(error) => panic!("{error}"),
    }
}

/// The other side. Its own `Security` never sees what it syncs, as that would
/// answer for it.
pub(super) struct Peer(pub(super) Account);

impl Peer {
    pub(super) async fn new(server: &TestServer, user: &str, device: &str) -> Self {
        Self(Account::new(server, user, device).await)
    }

    pub(super) async fn synced(&self) {
        let mut sync = self.0.device.e2ee_sync().await;
        let round = sync.round().await;
        assert!(matches!(round, Ok(super::Round::Applied(_))), "{round:?}");
        self.flushed().await;
    }

    pub(super) async fn flushed(&self) {
        let sent = self.0.device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
    }

    pub(super) async fn send(&self, outgoing: Option<OutgoingVerificationRequest>) {
        let Some(outgoing) = outgoing else {
            panic!("nothing to send");
        };
        let sent = self.0.device.outgoing.send(outgoing.into()).await;
        assert!(sent.is_ok(), "{sent:?}");
        self.flushed().await;
    }

    pub(super) fn request(&self, other_user: &str, flow_id: &str) -> VerificationRequest {
        let request = self
            .0
            .device
            .driver
            .machine()
            .get_verification_request(&user(other_user), flow_id);
        match request {
            Some(request) => request,
            None => panic!("no request {flow_id}"),
        }
    }

    /// Asks the device of another user.
    pub(super) async fn requests_with(
        &self,
        other_user: &str,
        device: &str,
        methods: Vec<VerificationMethod>,
    ) -> String {
        let machine = self.0.device.driver.machine();
        let other = machine
            .get_device(&user(other_user), device.into(), None)
            .await;
        let Ok(Some(other)) = other else {
            panic!("no such device: {other:?}");
        };
        let (request, outgoing) = other.request_verification_with_methods(methods);
        drop(machine);
        self.send(Some(outgoing)).await;
        request.flow_id().as_str().to_owned()
    }

    pub(super) async fn accepts(
        &self,
        other_user: &str,
        flow_id: &str,
        methods: Vec<VerificationMethod>,
    ) {
        self.synced().await;
        let request = self.request(other_user, flow_id);
        self.send(request.accept_with_methods(methods)).await;
    }

    /// Says it is done whatever its side of the flow is at, as a peer that
    /// gets ahead of itself or means harm would.
    pub(super) async fn says_done(&self, other_user: &str, other_device: &str, flow_id: &str) {
        let content = match Raw::new(&json!({ "transaction_id": flow_id })) {
            Ok(content) => content.cast_unchecked(),
            Err(error) => panic!("{error}"),
        };
        let done = ToDeviceRequest::new(
            &user(other_user),
            OwnedDeviceId::from(other_device),
            "m.key.verification.done",
            content,
        );
        self.send(Some(OutgoingVerificationRequest::ToDevice(done)))
            .await;
    }

    pub(super) fn verification(&self, other_user: &str, flow_id: &str) -> Option<Verification> {
        self.0
            .device
            .driver
            .machine()
            .get_verification(&user(other_user), flow_id)
    }

    pub(super) fn sas(&self, other_user: &str, flow_id: &str) -> Sas {
        match self.verification(other_user, flow_id) {
            Some(Verification::SasV1(sas)) => *sas,
            _ => panic!("no SAS"),
        }
    }

    /// Takes the start of the other side, which has sent it, and goes back
    /// and forth with `other` until both have the emoji.
    pub(super) async fn compares_with(&self, other: &Account, other_user: &str, flow_id: &str) {
        self.synced().await;
        self.send(self.sas(other_user, flow_id).accept()).await;
        other.synced().await;
        flushed(other).await;
        self.synced().await;
        other.synced().await;
        until_flow(other, flow_id, |flow| {
            flow.state == VerificationFlowStateData::ReadyToCompare
        })
        .await;
    }

    /// Says the emoji match, which sends its MAC, and its done if it has the
    /// other side's MAC already.
    pub(super) async fn confirms(&self, other_user: &str, flow_id: &str) {
        let confirmed = self.sas(other_user, flow_id).confirm().await;
        let Ok((requests, _)) = confirmed else {
            panic!("{confirmed:?}");
        };
        for request in requests {
            self.send(Some(request)).await;
        }
    }
}

pub(super) async fn flushed(account: &Account) {
    let sent = account.security.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
}

pub(super) async fn until_flow(
    account: &Account,
    flow_id: &str,
    wanted: impl Fn(&VerificationFlowData) -> bool,
) -> VerificationFlowData {
    let mut changes = account.security.status_changes();
    loop {
        let flow = shown(account, flow_id).filter(&wanted);
        if let Some(flow) = flow {
            return flow;
        }
        assert!(changes.changed().await.is_ok());
    }
}

pub(super) fn shown(account: &Account, flow_id: &str) -> Option<VerificationFlowData> {
    account
        .security
        .flows()
        .into_iter()
        .find(|flow| flow.flow_id == flow_id)
}

/// Until the flow ended one way or the other.
pub(super) async fn until_ended(account: &Account, flow_id: &str) -> VerificationFlowData {
    until_flow(account, flow_id, |flow| {
        flow.state == VerificationFlowStateData::Done || flow.cancellation.is_some()
    })
    .await
}

pub(super) fn cancelled_by_us_with(
    flow: &VerificationFlowData,
    code: VerificationCancelCodeData,
) -> bool {
    flow.cancellation.as_ref().is_some_and(|cancellation| {
        cancellation.cancelled_by_us
            && std::mem::discriminant(&cancellation.code) == std::mem::discriminant(&code)
    })
}

pub(super) async fn trusts(account: &Account, other_user: &str) -> bool {
    let identity = account
        .device
        .driver
        .machine()
        .get_identity(&user(other_user), None)
        .await;
    match identity {
        Ok(Some(identity)) => identity.is_verified(),
        other => panic!("no identity: {other:?}"),
    }
}

pub(super) fn cancel_code(verification: Option<Verification>) -> Option<CancelCode> {
    let info = match verification {
        Some(Verification::SasV1(sas)) => sas.cancel_info(),
        Some(Verification::QrV1(qr)) => qr.cancel_info(),
        _ => None,
    };
    info.map(|info| info.cancel_code().clone())
}

/// Two devices of Alice that know of each other.
pub(super) async fn first_and_second() -> (TestServer, Account, Peer) {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Peer::new(&server, ALICE, "SECOND").await;
    first.queried(ALICE).await;
    second.0.queried(ALICE).await;
    (server, first, second)
}

pub(super) async fn first_asks(first: &Account) -> String {
    let started = first.security.start_sas_verification("SECOND", false).await;
    let Ok(flow_id) = started else {
        panic!("{started:?}");
    };
    flow_id
}

/// The first device asked the second one of the same user, and the request
/// is ready, which has the first one start.
async fn first_asks_second() -> (TestServer, Account, Peer, String) {
    let (server, first, second) = first_and_second().await;
    let flow_id = first_asks(&first).await;
    (server, first, second, flow_id)
}

/// The emoji are up on both devices of Alice.
async fn first_compares_with(first: &Account, second: &Peer) -> String {
    let flow_id = first_asks(first).await;
    second
        .accepts(ALICE, &flow_id, vec![VerificationMethod::SasV1])
        .await;
    first.synced().await;
    flushed(first).await;
    second.compares_with(first, ALICE, &flow_id).await;
    flow_id
}

pub(super) async fn first_compares_with_second() -> (TestServer, Account, Peer, String) {
    let (server, first, second) = first_and_second().await;
    let flow_id = first_compares_with(&first, &second).await;
    (server, first, second, flow_id)
}

/// Both said the emoji match, the second device last, so its done is on the
/// way to the first one.
pub(super) async fn both_confirmed() -> (TestServer, Account, Peer, String) {
    let (server, first, second, flow_id) = first_compares_with_second().await;
    let confirmed = first.security.confirm_sas(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    until_flow(&first, &flow_id, |flow| {
        flow.state == VerificationFlowStateData::Confirmed
    })
    .await;
    second.synced().await;
    second.confirms(ALICE, &flow_id).await;
    (server, first, second, flow_id)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn emoji_both_sides_confirmed_verify_the_other_device() {
    let (server, first, _second, flow_id) = both_confirmed().await;

    first.synced().await;

    let flow = until_ended(&first, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_done_before_the_emoji_were_shown_is_no_success() {
    let (server, first, second, flow_id) = first_asks_second().await;
    // The flow has not seen the SAS yet when the done comes, so only the
    // request tells what to show.
    let looking = pause::arm("crypto.verification.flow_looks");
    second
        .accepts(ALICE, &flow_id, vec![VerificationMethod::SasV1])
        .await;
    first.synced().await;
    looking.until_arrived().await;

    second.says_done(ALICE, "FIRST", &flow_id).await;
    first.synced().await;

    let flow = shown(&first, &flow_id);
    assert!(flow.is_some_and(|flow| flow.state == VerificationFlowStateData::Ready));
    looking.release();
    let flow = until_ended(&first, &flow_id).await;
    assert!(
        cancelled_by_us_with(&flow, VerificationCancelCodeData::UnexpectedMessage),
        "{:?}",
        flow.state
    );
    flushed(&first).await;
    assert!(!server.state().is_cross_signed(ALICE, "SECOND"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_done_while_the_emoji_are_compared_is_no_success() {
    let (server, first, second, flow_id) = first_compares_with_second().await;

    second.says_done(ALICE, "FIRST", &flow_id).await;
    first.synced().await;

    let flow = until_ended(&first, &flow_id).await;
    assert!(
        cancelled_by_us_with(&flow, VerificationCancelCodeData::UnexpectedMessage),
        "{:?}",
        flow.state
    );
    flushed(&first).await;
    assert!(!server.state().is_cross_signed(ALICE, "SECOND"));
    second.synced().await;
    assert_eq!(
        cancel_code(second.verification(ALICE, &flow_id)),
        Some(CancelCode::UnexpectedMessage)
    );
}

/// Alice signs out the device she verified with and resets her identity after
/// she confirmed, so neither trust Bob would write for her fits any more. The
/// machine turns the SAS done as it takes her done in, before it finds that,
/// and leaves it done after writing nothing.
#[tokio::test(crate = "crate::testing::scoped")]
async fn trust_that_cannot_be_written_ends_the_flow_cancelled() {
    let server = TestServer::start().await;
    let alice = Peer::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    alice.0.queried(BOB).await;
    bob.queried(ALICE).await;
    let flow_id = alice
        .requests_with(BOB, "BOB", vec![VerificationMethod::SasV1])
        .await;
    bob.synced().await;
    until_flow(&bob, &flow_id, |flow| {
        flow.state == VerificationFlowStateData::Requested
    })
    .await;
    let accepted = bob
        .security
        .accept_verification(ALICE, &flow_id, false)
        .await;
    assert!(accepted.is_ok(), "{accepted:?}");
    alice.synced().await;
    let started = bob.security.start_sas_comparison(ALICE, &flow_id).await;
    assert!(started.is_ok(), "{started:?}");
    alice.compares_with(&bob, BOB, &flow_id).await;
    alice.confirms(BOB, &flow_id).await;
    bob.synced().await;
    let confirmed = bob.security.confirm_sas(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    alice.synced().await;
    assert!(alice.sas(BOB, &flow_id).is_done());
    server.state().forget_device(ALICE, "ALICE");
    server.state().forget_signing_keys(ALICE);
    let _reset = Account::new(&server, ALICE, "ALICE2").await;
    bob.queried(ALICE).await;
    let reading = pause::arm("crypto.identity.read");
    let looking_again = pause::arm("crypto.verification.done_looks_again");

    let mut sync = bob.device.e2ee_sync().await;
    let taking_in = tokio::spawn(async move { sync.round().await });
    reading.until_arrived().await;
    let Some(Verification::SasV1(sas)) = bob
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id)
    else {
        panic!("Bob compares no emoji");
    };
    assert!(sas.is_done());
    looking_again.until_arrived().await;
    let flow = shown(&bob, &flow_id);
    assert!(flow.is_some_and(|flow| flow.state == VerificationFlowStateData::Confirmed));
    looking_again.release();
    reading.release();

    let Ok(Ok(super::Round::Applied(changes))) = taking_in.await else {
        panic!("the round was not applied");
    };
    bob.security
        .on_to_device_events(&changes.to_device_events)
        .await;
    let flow = until_ended(&bob, &flow_id).await;
    assert!(
        cancelled_by_us_with(&flow, VerificationCancelCodeData::KeyMismatch),
        "{:?}",
        flow.state
    );
    assert!(!trusts(&bob, ALICE).await);
}

/// The user cancels and says the emoji differ while the machine writes the
/// trust the done of the second device brings. Both find the flow done
/// instead of cancelling a flow whose trust is written anyway.
#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_while_the_done_is_taken_in_leaves_the_flow_done() {
    let (server, first, _second, flow_id) = both_confirmed().await;
    let saving = pause::arm("crypto.save.changes");
    let mut sync = first.device.e2ee_sync().await;
    let taking_in = tokio::spawn(async move { sync.round().await });
    saving.until_arrived().await;
    let Some(Verification::SasV1(sas)) = first
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id)
    else {
        panic!("the first device compares no emoji");
    };
    assert!(sas.is_done());

    let cancelling = tokio::spawn({
        let security = first.security.clone();
        let flow_id = flow_id.clone();
        async move { security.cancel_verification(ALICE, &flow_id).await }
    });
    let reporting = tokio::spawn({
        let security = first.security.clone();
        let flow_id = flow_id.clone();
        async move { security.report_sas_mismatch(ALICE, &flow_id).await }
    });
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
    saving.release();

    let Ok(Ok(super::Round::Applied(changes))) = taking_in.await else {
        panic!("the round was not applied");
    };
    first
        .security
        .on_to_device_events(&changes.to_device_events)
        .await;
    let cancelled = cancelling.await;
    assert!(matches!(cancelled, Ok(Ok(()))), "{cancelled:?}");
    let reported = reporting.await;
    assert!(matches!(reported, Ok(Ok(()))), "{reported:?}");
    let flow = until_ended(&first, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
    let cancels = server
        .state()
        .requests
        .iter()
        .filter(|(line, _)| line.contains("/sendToDevice/m.key.verification.cancel/"))
        .count();
    assert_eq!(cancels, 0);
}

/// The machine lets go of a finished SAS with the next sync it takes in,
/// which can come before the flow looked at the SAS again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_flow_that_looks_after_the_machine_forgot_its_sas_still_ends_done() {
    let (server, first, _second, flow_id) = both_confirmed().await;
    let looking = pause::arm("crypto.verification.flow_looks");

    first.synced().await;
    looking.until_arrived().await;
    first.synced().await;
    let forgotten = first
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id);
    assert!(forgotten.is_none());
    looking.release();

    let mut running = first.security.verification.running_flows.subscribe();
    assert!(running.wait_for(|running| *running == 0).await.is_ok());
    let flow = until_ended(&first, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
}

fn step_type(step: &OutgoingVerificationRequest) -> String {
    match step {
        OutgoingVerificationRequest::ToDevice(request) => request.event_type.to_string(),
        OutgoingVerificationRequest::InRoom(request) => request.content.event_type().to_string(),
    }
}

/// Takes the step of `event_type` out of `steps`.
fn step_of(
    steps: &mut Vec<OutgoingVerificationRequest>,
    event_type: &str,
) -> OutgoingVerificationRequest {
    match steps.iter().position(|step| step_type(step) == event_type) {
        Some(index) => steps.remove(index),
        None => panic!("no {event_type} among the steps"),
    }
}

impl Peer {
    /// Says the emoji match and hands over the MAC and done that sends, for
    /// the test to send in the order it wants.
    async fn confirmed_steps(
        &self,
        other_user: &str,
        flow_id: &str,
    ) -> Vec<OutgoingVerificationRequest> {
        let confirmed = self.sas(other_user, flow_id).confirm().await;
        let Ok((steps, _)) = confirmed else {
            panic!("{confirmed:?}");
        };
        steps
    }
}

/// The peer asked the device `device` of `us` to verify, and both said the
/// emoji match, the peer first, so it is done and its done is on its way.
async fn peer_verified(
    peer: &Peer,
    peer_user: &str,
    account: &Account,
    us: &str,
    device: &str,
) -> String {
    peer.0.queried(us).await;
    account.queried(peer_user).await;
    let flow_id = peer
        .requests_with(us, device, vec![VerificationMethod::SasV1])
        .await;
    account.synced().await;
    until_flow(account, &flow_id, |flow| {
        flow.state == VerificationFlowStateData::Requested
    })
    .await;
    let accepted = account
        .security
        .accept_verification(peer_user, &flow_id, false)
        .await;
    assert!(accepted.is_ok(), "{accepted:?}");
    peer.synced().await;
    let started = account
        .security
        .start_sas_comparison(peer_user, &flow_id)
        .await;
    assert!(started.is_ok(), "{started:?}");
    peer.compares_with(account, us, &flow_id).await;
    peer.confirms(us, &flow_id).await;
    account.synced().await;
    let confirmed = account.security.confirm_sas(peer_user, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    flushed(account).await;
    peer.synced().await;
    assert!(peer.sas(us, &flow_id).is_done());
    flow_id
}

async fn alice_verified_bob_on(
    server: &TestServer,
    bob: &Account,
    bob_device: &str,
) -> (Peer, String) {
    let alice = Peer::new(server, ALICE, "ALICE").await;
    let flow_id = peer_verified(&alice, ALICE, bob, BOB, bob_device).await;
    (alice, flow_id)
}

/// Bob's device has no key to sign Alice's identity with: his identity came
/// from his first device. Alice signs out the device she verified with after
/// the emoji, so only her identity is left to trust, which Bob cannot.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_that_cannot_be_signed_is_no_success() {
    let server = TestServer::start().await;
    let _first_of_bob = Account::new(&server, BOB, "BOB").await;
    let bob = Account::new(&server, BOB, "BOB2").await;
    assert!(!bob.is_complete().await);
    let (_alice, flow_id) = alice_verified_bob_on(&server, &bob, "BOB2").await;
    server.state().forget_device(ALICE, "ALICE");
    bob.queried(ALICE).await;

    bob.synced().await;

    let flow = until_ended(&bob, &flow_id).await;
    assert!(
        cancelled_by_us_with(&flow, VerificationCancelCodeData::KeyMismatch),
        "{:?}",
        flow.state
    );
    assert!(!trusts(&bob, ALICE).await);
}

/// As above, but Bob's device can sign: the signature goes up, and Alice's
/// identity is trusted once her keys come back with it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_left_to_trust_is_signed_before_the_flow_ends_done() {
    let server = TestServer::start().await;
    let bob = Account::new(&server, BOB, "BOB").await;
    let (_alice, flow_id) = alice_verified_bob_on(&server, &bob, "BOB").await;
    server.state().forget_device(ALICE, "ALICE");
    bob.queried(ALICE).await;

    bob.synced().await;

    let flow = until_ended(&bob, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    assert!(trusts(&bob, ALICE).await);
}

/// Has `account` trust its own identity, as one that verified before does.
async fn verifies_own_identity(account: &Account) {
    let identity = account
        .device
        .driver
        .machine()
        .get_identity(&user(ALICE), None)
        .await;
    let Ok(Some(UserIdentity::Own(identity))) = identity else {
        panic!("no own identity: {identity:?}");
    };
    let verified = identity.verify().await;
    assert!(verified.is_ok(), "{verified:?}");
}

/// Both devices trusted their identity before, so the SAS verifies it along
/// with the second device. Writing the trust in the device fails, which
/// leaves the device this flow is about untrusted.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_trust_write_that_fails_is_no_success() {
    let (server, first, second) = first_and_second().await;
    verifies_own_identity(&first).await;
    verifies_own_identity(&second.0).await;
    let flow_id = first_compares_with(&first, &second).await;
    let confirmed = first.security.confirm_sas(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    flushed(&first).await;
    second.synced().await;
    second.confirms(ALICE, &flow_id).await;
    // The flow has the machine forget the SAS as soon as it ended, which
    // can be before the sync below returns.
    let Some(Verification::SasV1(sas)) = first
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id)
    else {
        panic!("the first device compares no emoji");
    };
    pause::fail_next("crypto.save.changes");

    first.synced().await;

    let flow = until_ended(&first, &flow_id).await;
    assert!(sas.is_done());
    assert!(
        cancelled_by_us_with(&flow, VerificationCancelCodeData::KeyMismatch),
        "{:?}",
        flow.state
    );
    flushed(&first).await;
    assert!(!server.state().is_cross_signed(ALICE, "SECOND"));
}

/// A new device verifies with the one Alice set up her identity on, which
/// she signs out after the emoji. Only her identity is left to trust, and
/// writing that trust fails.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_own_identity_whose_trust_write_fails_is_no_success() {
    let server = TestServer::start().await;
    let old = Peer::new(&server, ALICE, "OLD").await;
    let new = Account::new(&server, ALICE, "NEW").await;
    assert!(!new.is_complete().await);
    let flow_id = peer_verified(&old, ALICE, &new, ALICE, "NEW").await;
    server.state().forget_device(ALICE, "OLD");
    new.queried(ALICE).await;
    pause::fail_next("crypto.save.changes");

    new.synced().await;

    let flow = until_ended(&new, &flow_id).await;
    assert!(
        cancelled_by_us_with(&flow, VerificationCancelCodeData::KeyMismatch),
        "{:?}",
        flow.state
    );
    assert!(!trusts(&new, ALICE).await);
}

/// As above with the write going through.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_own_identity_left_to_trust_ends_the_flow_done() {
    let server = TestServer::start().await;
    let old = Peer::new(&server, ALICE, "OLD").await;
    let new = Account::new(&server, ALICE, "NEW").await;
    let flow_id = peer_verified(&old, ALICE, &new, ALICE, "NEW").await;
    server.state().forget_device(ALICE, "OLD");
    new.queried(ALICE).await;

    new.synced().await;

    let flow = until_ended(&new, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    assert!(trusts(&new, ALICE).await);
}

/// The second device sends its MAC and its done at once, and the done gets
/// to the first one a sync ahead of the MAC.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_done_ahead_of_its_mac_waits_for_it() {
    let (server, first, second, flow_id) = first_compares_with_second().await;
    let confirmed = first.security.confirm_sas(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    flushed(&first).await;
    second.synced().await;
    let mut steps = second.confirmed_steps(ALICE, &flow_id).await;

    second
        .send(Some(step_of(&mut steps, "m.key.verification.done")))
        .await;
    first.synced().await;
    let flow = shown(&first, &flow_id);
    assert!(flow.is_some_and(|flow| flow.state == VerificationFlowStateData::Confirmed));
    second
        .send(Some(step_of(&mut steps, "m.key.verification.mac")))
        .await;
    first.synced().await;

    let flow = until_ended(&first, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
}

/// The same within one sync.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_done_ahead_of_its_mac_in_the_same_sync_waits_for_it() {
    let (server, first, second, flow_id) = first_compares_with_second().await;
    let confirmed = first.security.confirm_sas(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    flushed(&first).await;
    second.synced().await;
    let mut steps = second.confirmed_steps(ALICE, &flow_id).await;
    second
        .send(Some(step_of(&mut steps, "m.key.verification.done")))
        .await;
    second
        .send(Some(step_of(&mut steps, "m.key.verification.mac")))
        .await;

    first.synced().await;

    let flow = until_ended(&first, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
}

/// Alice and Bob verify in a room, Alice with a second machine that takes
/// Bob's steps as the server holds them.
pub(super) struct InRoom<'a> {
    pub(super) server: &'a TestServer,
    pub(super) alice: &'a Peer,
    pub(super) bob: &'a Account,
    pub(super) seen_by_alice: usize,
    pub(super) seen_by_bob: usize,
}

impl InRoom<'_> {
    fn steps_of(&self, sender: &str, seen: usize) -> (Vec<Value>, usize) {
        let state = self.server.state();
        let now = u64::from(MilliSecondsSinceUnixEpoch::now().get());
        let steps = state.room_events[seen..]
            .iter()
            .filter(|event| event.sender == sender)
            .map(|event| {
                let mut step = event.as_synced();
                step["origin_server_ts"] = json!(now);
                step["room_id"] = json!(event.room_id);
                step
            })
            .collect();
        (steps, state.room_events.len())
    }

    pub(super) async fn alice_sends(&self, step: Option<OutgoingVerificationRequest>) {
        let Some(step) = step else {
            panic!("nothing to send");
        };
        let sent = self.alice.0.security.outgoing.send(step.into()).await;
        assert!(sent.is_ok(), "{sent:?}");
        flushed(&self.alice.0).await;
    }

    pub(super) async fn deliver_to_alice(&mut self) {
        let (steps, seen) = self.steps_of(BOB, self.seen_by_alice);
        self.seen_by_alice = seen;
        let driver = &self.alice.0.device.driver;
        for step in steps {
            let step: AnyMessageLikeEvent = match serde_json::from_value(step) {
                Ok(step) => step,
                Err(error) => panic!("{error}"),
            };
            let Ok(guard) = driver.guard().await else {
                panic!("no guard");
            };
            let taken_in = guard.receive_verification_event(&step).await;
            assert!(taken_in.is_ok(), "{taken_in:?}");
        }
        flushed(&self.alice.0).await;
    }

    pub(super) async fn deliver_to_bob(&mut self) {
        let (steps, seen) = self.steps_of(ALICE, self.seen_by_bob);
        self.seen_by_bob = seen;
        self.bob
            .security
            .on_room_timeline(RoomTimeline {
                room_id: verification_room(),
                events: &room_events(&steps),
                gap_before: None,
            })
            .await;
        flushed(self.bob).await;
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_done_ahead_of_its_mac_in_a_room_waits_for_it() {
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
    let identity = alice
        .0
        .device
        .driver
        .machine()
        .get_identity(&user(BOB), None)
        .await;
    let Ok(Some(UserIdentity::Other(identity))) = identity else {
        panic!("no identity of Bob: {identity:?}");
    };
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
    let flow_id = flow_id.to_string();
    room.deliver_to_bob().await;
    let accepted = bob
        .security
        .accept_verification(ALICE, &flow_id, false)
        .await;
    assert!(accepted.is_ok(), "{accepted:?}");
    room.deliver_to_alice().await;
    let started = bob.security.start_sas_comparison(ALICE, &flow_id).await;
    assert!(started.is_ok(), "{started:?}");
    flushed(&bob).await;
    room.deliver_to_alice().await;
    room.alice_sends(alice.sas(BOB, &flow_id).accept()).await;
    room.deliver_to_bob().await;
    room.deliver_to_alice().await;
    room.deliver_to_bob().await;
    until_flow(&bob, &flow_id, |flow| {
        flow.state == VerificationFlowStateData::ReadyToCompare
    })
    .await;
    let confirmed = bob.security.confirm_sas(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    flushed(&bob).await;
    room.deliver_to_alice().await;
    let mut steps = alice.confirmed_steps(BOB, &flow_id).await;

    room.alice_sends(Some(step_of(&mut steps, "m.key.verification.done")))
        .await;
    room.deliver_to_bob().await;
    let flow = shown(&bob, &flow_id);
    assert!(flow.is_some_and(|flow| flow.state == VerificationFlowStateData::Confirmed));
    room.alice_sends(Some(step_of(&mut steps, "m.key.verification.mac")))
        .await;
    room.deliver_to_bob().await;

    let flow = until_ended(&bob, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    let device = bob
        .device
        .driver
        .machine()
        .get_device(&user(ALICE), "ALICE".into(), None)
        .await;
    assert!(matches!(device, Ok(Some(device)) if device.is_locally_trusted()));
}

const KEY_QUERY: &str = "/keys/query";

fn key_queries(server: &TestServer) -> usize {
    let state = server.state();
    let requests = state.requests.iter();
    requests
        .filter(|(line, _)| line.contains(KEY_QUERY))
        .count()
}

/// A third device of Alice signed in after the first one last fetched her
/// devices, and asks the first one, which hears of the new device in the
/// same answer that brings the request.
async fn a_new_device_asks_first(server: &TestServer) -> (Peer, String) {
    let third = Peer::new(server, ALICE, "THIRD").await;
    third.0.queried(ALICE).await;
    let flow_id = third
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    (third, flow_id)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_of_a_device_that_signed_in_since_the_last_fetch_goes_through() {
    let (server, first, _second) = first_and_second().await;
    let (third, flow_id) = a_new_device_asks_first(&server).await;

    first.synced().await;

    assert!(shown(&first, &flow_id).is_some());
    let accepted = first
        .security
        .accept_verification(ALICE, &flow_id, false)
        .await;
    assert!(accepted.is_ok(), "{accepted:?}");
    third.synced().await;
    let started = first.security.start_sas_comparison(ALICE, &flow_id).await;
    assert!(started.is_ok(), "{started:?}");
    third.compares_with(&first, ALICE, &flow_id).await;
    third.confirms(ALICE, &flow_id).await;
    first.synced().await;
    let confirmed = first.security.confirm_sas(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    flushed(&first).await;
    third.synced().await;
    first.synced().await;
    let flow = until_ended(&first, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_of_a_known_device_is_taken_in_without_asking_the_server() {
    let (server, first, second) = first_and_second().await;
    let flow_id = second
        .requests_with(ALICE, "FIRST", vec![VerificationMethod::SasV1])
        .await;
    let asked = key_queries(&server);

    first.synced().await;

    assert!(shown(&first, &flow_id).is_some());
    assert_eq!(key_queries(&server), asked);
}

/// The server answered, and knows no such device either: it signed out.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_of_a_device_the_server_knows_nothing_of_is_passed_over() {
    let (server, first, _second) = first_and_second().await;
    let content = json!({
        "from_device": "GONE",
        "methods": ["m.sas.v1"],
        "timestamp": MilliSecondsSinceUnixEpoch::now(),
        "transaction_id": "of-a-device-that-is-gone",
    });
    server.state().deliver(
        (ALICE, "FIRST"),
        ALICE,
        "m.key.verification.request",
        content,
    );
    let asked = key_queries(&server);

    first.synced().await;

    assert_eq!(key_queries(&server), asked + 1);
    assert!(first.security.flows().is_empty());
}

/// The round is not held up by a server that fails to tell of the device:
/// the request is passed over, as the machine would without asking.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_whose_device_the_server_fails_to_tell_of_lets_the_round_through() {
    let (server, first, _second) = first_and_second().await;
    let (_third, _flow_id) = a_new_device_asks_first(&server).await;
    let failure = Route::with_status("502 Bad Gateway", json!({}));
    server.state().failures.push((KEY_QUERY, failure));
    let asked = key_queries(&server);

    first.synced().await;

    assert_eq!(key_queries(&server), asked + 1);
    assert!(first.security.flows().is_empty());
}
