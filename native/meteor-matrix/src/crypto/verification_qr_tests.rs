//! QR code verification run to its end against the test server. The other
//! device is a second machine driven by hand, which scans the code this
//! device shows or shows one for this device to scan. Either side reads the
//! code the way a camera would, from the modules painted.

use super::{
    pause,
    security_tests::Account,
    test_server::{ALICE, BOB, TestServer},
    verification::qr_code_data,
    verification_sas_tests::{
        InRoom, Peer as Scanner, cancel_code, cancelled_by_us_with, flushed, shown, trusts,
        until_ended, until_flow, user,
    },
    verification_timeout::stand_in,
};
use matrix_sdk_crypto::{
    QrVerification, QrVerificationState, UserIdentity, Verification, VerificationRequestState,
    matrix_sdk_qrcode::{
        QrVerificationData, SelfVerificationData, SelfVerificationNoMasterKey, VerificationData,
    },
};
use meteor_dto::{
    VerificationCancelCodeData, VerificationFlowData, VerificationFlowStateData,
    VerificationQrCodeData, VerificationScanResultData,
};
use meteor_qr::GrayPlane;
use ruma::events::key::verification::{VerificationMethod, cancel::CancelCode};

const QUIET_ZONE: usize = 4;
const MODULE_PIXELS: usize = 4;

fn scanning_methods() -> Vec<VerificationMethod> {
    vec![
        VerificationMethod::SasV1,
        VerificationMethod::QrCodeScanV1,
        VerificationMethod::ReciprocateV1,
    ]
}

/// The device that scans. Its own `Security` never sees what it syncs, as
/// that would answer for it.
impl Scanner {
    /// Asks the device of another user, the way a peer that scans does.
    pub(super) async fn requests(&self, other_user: &str, device: &str) -> String {
        self.requests_with(other_user, device, scanning_methods())
            .await
    }

    async fn scans(&self, other_user: &str, flow_id: &str, code: &VerificationQrCodeData) {
        let data = match QrVerificationData::from_bytes(read_code(code)) {
            Ok(data) => data,
            Err(error) => panic!("not a verification code: {error}"),
        };
        let scanned = self.request(other_user, flow_id).scan_qr_code(data).await;
        let qr = match scanned {
            Ok(Some(qr)) => qr,
            other => panic!("the scan was not taken: {other:?}"),
        };
        self.send(qr.reciprocate()).await;
    }

    pub(super) fn qr(&self, other_user: &str, flow_id: &str) -> QrVerification {
        match self.verification(other_user, flow_id) {
            Some(Verification::QrV1(qr)) => *qr,
            _ => panic!("no QR code verification"),
        }
    }
}

/// What a camera reads off the painted code.
fn read_code(code: &VerificationQrCodeData) -> Vec<u8> {
    assert_eq!(code.modules.len(), code.size * code.size);
    let side = (code.size + 2 * QUIET_ZONE) * MODULE_PIXELS;
    let mut pixels = vec![u8::MAX; side * side];
    for (index, module) in code.modules.chars().enumerate() {
        if module != '1' {
            continue;
        }
        let (row, column) = (index / code.size, index % code.size);
        for y in 0..MODULE_PIXELS {
            let start = ((row + QUIET_ZONE) * MODULE_PIXELS + y) * side
                + (column + QUIET_ZONE) * MODULE_PIXELS;
            pixels[start..start + MODULE_PIXELS].fill(0);
        }
    }
    let plane = GrayPlane {
        data: &pixels,
        width: side as u32,
        height: side as u32,
        stride: side,
    };
    match meteor_qr::decode(&plane) {
        Some(code) => code.bytes,
        None => panic!("the code does not read"),
    }
}

pub(super) async fn until_state(
    account: &Account,
    flow_id: &str,
    state: VerificationFlowStateData,
) -> VerificationFlowData {
    until_flow(account, flow_id, |flow| flow.state == state).await
}

/// The state shows the cancel a moment before the flow records why.
async fn until_cancelled(account: &Account, flow_id: &str) -> VerificationFlowData {
    until_flow(account, flow_id, |flow| flow.cancellation.is_some()).await
}

fn shown_code(flow: &VerificationFlowData) -> &VerificationQrCodeData {
    match &flow.qr_code {
        Some(code) => code,
        None => panic!("no QR code shown"),
    }
}

/// Bob shows the code to Alice, who asked him and can scan.
async fn bob_shows_alice() -> (TestServer, Account, Scanner, String) {
    let server = TestServer::start().await;
    let alice = Scanner::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    alice.0.queried(BOB).await;
    bob.queried(ALICE).await;
    let flow_id = alice.requests(BOB, "BOB").await;
    bob.synced().await;
    until_state(&bob, &flow_id, VerificationFlowStateData::Requested).await;

    let accepted = bob
        .security
        .accept_verification(ALICE, &flow_id, false)
        .await;

    assert!(accepted.is_ok(), "{accepted:?}");
    let flow = until_state(&bob, &flow_id, VerificationFlowStateData::ShowingQrCode).await;
    assert!(flow.can_start);
    alice.synced().await;
    (server, bob, alice, flow_id)
}

/// Alice scanned Bob's code.
pub(super) async fn alice_scanned(bob: &Account, alice: &Scanner, flow_id: &str) {
    let flow = until_state(bob, flow_id, VerificationFlowStateData::ShowingQrCode).await;
    alice.scans(BOB, flow_id, shown_code(&flow)).await;
    bob.synced().await;
    let flow = until_state(bob, flow_id, VerificationFlowStateData::QrScanned).await;
    assert!(flow.qr_code.is_none());
}

/// Confirms on the showing side and goes back and forth until both are done.
async fn confirmed_to_the_end(
    shower: &Account,
    scanner: &Scanner,
    other_user: &str,
    flow_id: &str,
) {
    let confirmed = shower
        .security
        .confirm_qr_scanned(other_user, flow_id)
        .await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    scanner.synced().await;
    shower.synced().await;
    until_state(shower, flow_id, VerificationFlowStateData::Done).await;
    flushed(shower).await;
    let shower_user = shower.device.driver.machine().user_id().to_string();
    assert!(scanner.qr(&shower_user, flow_id).is_done());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn another_user_scanning_our_code_verifies_both_once_we_confirm() {
    let (_server, bob, alice, flow_id) = bob_shows_alice().await;
    alice_scanned(&bob, &alice, &flow_id).await;

    confirmed_to_the_end(&bob, &alice, ALICE, &flow_id).await;

    bob.queried(ALICE).await;
    let identity = bob
        .device
        .driver
        .machine()
        .get_identity(&user(ALICE), None)
        .await;
    let Ok(Some(identity)) = identity else {
        panic!("no identity of Alice");
    };
    assert!(identity.is_verified());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_holding_the_keys_shows_a_code_that_has_it_sign_the_scanner() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Scanner::new(&server, ALICE, "SECOND").await;
    first.queried(ALICE).await;
    second.0.queried(ALICE).await;
    let started = first.security.start_sas_verification("SECOND", false).await;
    let Ok(flow_id) = started else {
        panic!("{started:?}");
    };
    second.accepts(ALICE, &flow_id, scanning_methods()).await;
    first.synced().await;
    let flow = until_state(&first, &flow_id, VerificationFlowStateData::ShowingQrCode).await;
    second.scans(ALICE, &flow_id, shown_code(&flow)).await;
    first.synced().await;
    until_state(&first, &flow_id, VerificationFlowStateData::QrScanned).await;
    assert!(!server.state().is_cross_signed(ALICE, "SECOND"));

    confirmed_to_the_end(&first, &second, ALICE, &flow_id).await;

    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_without_the_keys_shows_a_code_that_has_the_scanner_sign_it() {
    let server = TestServer::start().await;
    let first = Scanner::new(&server, ALICE, "FIRST").await;
    let second = Account::new(&server, ALICE, "SECOND").await;
    first.0.queried(ALICE).await;
    second.queried(ALICE).await;
    let started = second.security.start_sas_verification("FIRST", false).await;
    let Ok(flow_id) = started else {
        panic!("{started:?}");
    };
    first.accepts(ALICE, &flow_id, scanning_methods()).await;
    second.synced().await;
    let flow = until_state(&second, &flow_id, VerificationFlowStateData::ShowingQrCode).await;
    first.scans(ALICE, &flow_id, shown_code(&flow)).await;
    second.synced().await;
    until_state(&second, &flow_id, VerificationFlowStateData::QrScanned).await;

    confirmed_to_the_end(&second, &first, ALICE, &flow_id).await;
    first.flushed().await;

    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
    let identity = second
        .device
        .driver
        .machine()
        .get_identity(&user(ALICE), None)
        .await;
    let Ok(Some(identity)) = identity else {
        panic!("no own identity");
    };
    assert!(identity.is_verified());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_scan_the_user_denies_cancels_both_sides_and_says_why() {
    let (_server, bob, alice, flow_id) = bob_shows_alice().await;
    alice_scanned(&bob, &alice, &flow_id).await;

    let denied = bob.security.deny_qr_scanned(ALICE, &flow_id).await;

    assert!(denied.is_ok(), "{denied:?}");
    let flow = until_cancelled(&bob, &flow_id).await;
    let cancellation = flow.cancellation.as_ref();
    assert!(cancellation.is_some_and(|cancellation| {
        cancellation.cancelled_by_us
            && matches!(
                cancellation.code,
                VerificationCancelCodeData::ScanNotConfirmed
            )
    }));
    flushed(&bob).await;
    alice.synced().await;
    let QrVerificationState::Cancelled(info) = alice.qr(BOB, &flow_id).state() else {
        panic!("Alice's side goes on");
    };
    assert_eq!(*info.cancel_code(), CancelCode::User);
    let identity = bob
        .device
        .driver
        .machine()
        .get_identity(&user(ALICE), None)
        .await;
    assert!(
        identity.is_ok_and(|identity| identity.is_some_and(|identity| !identity.is_verified()))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_other_side_cancelling_ends_a_shown_code() {
    let (_server, bob, alice, flow_id) = bob_shows_alice().await;

    alice.send(alice.request(BOB, &flow_id).cancel()).await;
    bob.synced().await;

    let flow = until_cancelled(&bob, &flow_id).await;
    let cancellation = flow.cancellation.as_ref();
    assert!(cancellation.is_some_and(|cancellation| {
        !cancellation.cancelled_by_us
            && matches!(cancellation.code, VerificationCancelCodeData::User)
    }));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_user_can_compare_emoji_instead_of_showing_the_code() {
    let (_server, bob, alice, flow_id) = bob_shows_alice().await;

    let started = bob.security.start_sas_comparison(ALICE, &flow_id).await;

    assert!(started.is_ok(), "{started:?}");
    let flow = until_flow(&bob, &flow_id, |flow| {
        flow.state != VerificationFlowStateData::ShowingQrCode
    })
    .await;
    assert_eq!(flow.state, VerificationFlowStateData::Ready);
    assert!(flow.qr_code.is_none());
    alice.synced().await;
    let state = alice.request(BOB, &flow_id).state();
    assert!(matches!(
        state,
        VerificationRequestState::Transitioned {
            verification: Verification::SasV1(_),
            ..
        }
    ));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_other_side_starting_emoji_replaces_the_code_we_show() {
    let (_server, bob, alice, flow_id) = bob_shows_alice().await;
    let started = alice.request(BOB, &flow_id).start_sas().await;
    let Ok(Some((_, start))) = started else {
        panic!("no start: {started:?}");
    };

    alice.send(Some(start)).await;
    bob.synced().await;

    let flow = until_flow(&bob, &flow_id, |flow| {
        flow.state != VerificationFlowStateData::ShowingQrCode
    })
    .await;
    assert_eq!(flow.state, VerificationFlowStateData::Ready);
    assert!(flow.qr_code.is_none());
    let verification = bob
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id);
    assert!(matches!(verification, Some(Verification::SasV1(_))));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_peer_that_cannot_scan_gets_emoji_to_compare() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Scanner::new(&server, ALICE, "SECOND").await;
    first.queried(ALICE).await;
    second.0.queried(ALICE).await;
    let started = first.security.start_sas_verification("SECOND", false).await;
    let Ok(flow_id) = started else {
        panic!("{started:?}");
    };

    second
        .accepts(ALICE, &flow_id, vec![VerificationMethod::SasV1])
        .await;
    first.synced().await;

    let verification = first
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id);
    assert!(matches!(verification, Some(Verification::SasV1(_))));
    let flow = until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;
    assert!(flow.qr_code.is_none());
}

/// Tokio's paused clock, as a shown code lives as long as its request.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_code_nobody_scans_times_out_with_its_request() {
    let (_server, bob, _alice, flow_id) = bob_shows_alice().await;
    stand_in::set(|request, _| {
        if let VerificationRequestState::Transitioned {
            verification: Verification::QrV1(qr),
            ..
        } = request.state()
        {
            drop(qr.cancel_with_code(CancelCode::Timeout));
        }
        true
    });
    tokio::time::pause();

    let flow = until_cancelled(&bob, &flow_id).await;

    let cancellation = flow.cancellation.as_ref();
    assert!(cancellation.is_some_and(|cancellation| {
        cancellation.cancelled_by_us
            && matches!(cancellation.code, VerificationCancelCodeData::Timeout)
    }));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_done_before_the_user_confirmed_the_scan_is_no_success() {
    let (_server, bob, alice, flow_id) = bob_shows_alice().await;
    alice_scanned(&bob, &alice, &flow_id).await;

    alice.says_done(BOB, "BOB", &flow_id).await;
    bob.synced().await;

    let flow = until_ended(&bob, &flow_id).await;
    assert!(
        cancelled_by_us_with(&flow, VerificationCancelCodeData::UnexpectedMessage),
        "{:?}",
        flow.state
    );
    assert!(!trusts(&bob, ALICE).await);
    flushed(&bob).await;
    alice.synced().await;
    assert_eq!(
        cancel_code(alice.verification(BOB, &flow_id)),
        Some(CancelCode::UnexpectedMessage)
    );
}

/// Alice resets her identity after she scanned, so the trust Bob would write
/// for her no longer fits, and the machine cancels as it takes her done in.
#[tokio::test(crate = "crate::testing::scoped")]
async fn trust_that_cannot_be_written_ends_the_flow_cancelled() {
    let (server, bob, alice, flow_id) = bob_shows_alice().await;
    alice_scanned(&bob, &alice, &flow_id).await;
    let confirmed = bob.security.confirm_qr_scanned(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    alice.synced().await;
    assert!(alice.qr(BOB, &flow_id).is_done());
    server.state().forget_signing_keys(ALICE);
    let _reset = Account::new(&server, ALICE, "ALICE2").await;
    bob.queried(ALICE).await;

    bob.synced().await;

    let flow = until_ended(&bob, &flow_id).await;
    // The machine says the other side cancelled when it finds the keys
    // changed, so only the code tells.
    let code = flow
        .cancellation
        .as_ref()
        .map(|cancellation| &cancellation.code);
    assert!(
        matches!(code, Some(VerificationCancelCodeData::KeyMismatch)),
        "{:?}",
        flow.state
    );
    assert!(!trusts(&bob, ALICE).await);
}

/// The user cancels while the machine writes the trust Alice's done brings.
/// The cancel waits for that and finds the flow done, instead of cancelling
/// a flow whose trust is written anyway.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cancel_while_the_done_is_taken_in_leaves_the_flow_done() {
    let (server, bob, alice, flow_id) = bob_shows_alice().await;
    alice_scanned(&bob, &alice, &flow_id).await;
    let confirmed = bob.security.confirm_qr_scanned(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    alice.synced().await;
    let saving = pause::arm("crypto.save.changes");
    let mut sync = bob.device.e2ee_sync().await;
    let taking_in = tokio::spawn(async move { sync.round().await });
    saving.until_arrived().await;
    let request = bob
        .device
        .driver
        .machine()
        .get_verification_request(&user(ALICE), &flow_id);
    assert!(request.is_some_and(|request| request.is_done()));
    let Some(Verification::QrV1(shown)) = bob
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id)
    else {
        panic!("Bob shows no code");
    };
    let QrVerificationState::Confirmed = shown.state() else {
        panic!("not writing the trust of a confirmed code");
    };

    let cancelling = tokio::spawn({
        let security = bob.security.clone();
        let flow_id = flow_id.clone();
        async move { security.cancel_verification(ALICE, &flow_id).await }
    });
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
    saving.release();

    let Ok(Ok(super::Round::Applied(changes))) = taking_in.await else {
        panic!("the round was not applied");
    };
    bob.security
        .on_to_device_events(&changes.to_device_events)
        .await;
    let cancelled = cancelling.await;
    assert!(matches!(cancelled, Ok(Ok(()))), "{cancelled:?}");
    let flow = until_ended(&bob, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    assert!(shown.is_done());
    flushed(&bob).await;
    let cancels = server
        .state()
        .requests
        .iter()
        .filter(|(line, _)| line.contains("/sendToDevice/m.key.verification.cancel/"))
        .count();
    assert_eq!(cancels, 0);
}

/// The machine lets go of a finished code with the next sync it takes in,
/// which can come before the flow looked at the code again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_flow_that_looks_after_the_machine_forgot_its_code_still_ends_done() {
    let (_server, bob, alice, flow_id) = bob_shows_alice().await;
    alice_scanned(&bob, &alice, &flow_id).await;
    let confirmed = bob.security.confirm_qr_scanned(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");
    alice.synced().await;
    let looking = pause::arm("crypto.verification.flow_looks");

    bob.synced().await;
    looking.until_arrived().await;
    bob.synced().await;
    let forgotten = bob
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id);
    assert!(forgotten.is_none());
    looking.release();

    let mut running = bob.security.verification.running_flows.subscribe();
    assert!(running.wait_for(|running| *running == 0).await.is_ok());
    let flow = until_ended(&bob, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    flushed(&bob).await;
    bob.queried(ALICE).await;
    assert!(trusts(&bob, ALICE).await);
}

/// A denial that comes after the confirmation, as a second tap would, finds
/// the scan no longer waiting for an answer.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_denial_after_the_confirmation_changes_nothing() {
    let (_server, bob, alice, flow_id) = bob_shows_alice().await;
    alice_scanned(&bob, &alice, &flow_id).await;
    let confirmed = bob.security.confirm_qr_scanned(ALICE, &flow_id).await;
    assert!(confirmed.is_ok(), "{confirmed:?}");

    let denied = bob.security.deny_qr_scanned(ALICE, &flow_id).await;

    assert!(denied.is_ok(), "{denied:?}");
    flushed(&bob).await;
    alice.synced().await;
    bob.synced().await;
    let flow = until_ended(&bob, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
}

fn showing_methods() -> Vec<VerificationMethod> {
    vec![
        VerificationMethod::SasV1,
        VerificationMethod::QrCodeShowV1,
        VerificationMethod::ReciprocateV1,
    ]
}

fn all_qr_methods() -> Vec<VerificationMethod> {
    vec![
        VerificationMethod::SasV1,
        VerificationMethod::QrCodeShowV1,
        VerificationMethod::QrCodeScanV1,
        VerificationMethod::ReciprocateV1,
    ]
}

/// The other device as one that shows a code for this device to scan.
type Shower = Scanner;

impl Shower {
    /// The code the peer shows, as the modules it paints.
    async fn shows(&self, other_user: &str, flow_id: &str) -> VerificationQrCodeData {
        let generated = self.request(other_user, flow_id).generate_qr_code().await;
        let qr = match generated {
            Ok(Some(qr)) => qr,
            other => panic!("no code to show: {other:?}"),
        };
        match qr_code_data(&qr) {
            Ok(code) => code,
            Err(error) => panic!("{error:?}"),
        }
    }

    /// Says the device that scanned its code shows success.
    async fn confirms_scan(&self, other_user: &str, flow_id: &str) {
        let qr = self.qr(other_user, flow_id);
        assert!(matches!(qr.state(), QrVerificationState::Scanned));
        self.send(qr.confirm_scanning()).await;
    }
}

async fn scans(
    account: &Account,
    other_user: &str,
    flow_id: &str,
    code: &[u8],
) -> VerificationScanResultData {
    let scanned = account
        .security
        .scan_qr_code(other_user, flow_id, code)
        .await;
    match scanned {
        Ok(result) => result,
        Err(error) => panic!("{error:?}"),
    }
}

/// The first device can scan and asks the second, which only shows codes:
/// so nothing starts until the user picks a way.
async fn first_can_scan_second_shows() -> (TestServer, Account, Shower, String) {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Shower::new(&server, ALICE, "SECOND").await;
    first.queried(ALICE).await;
    second.0.queried(ALICE).await;
    let started = first.security.start_sas_verification("SECOND", true).await;
    let Ok(flow_id) = started else {
        panic!("{started:?}");
    };
    second.accepts(ALICE, &flow_id, showing_methods()).await;
    first.synced().await;
    (server, first, second, flow_id)
}

/// The same code with its keys in each other's place, or for another flow.
fn altered(code: QrVerificationData, flow_id: Option<&str>, swap_keys: bool) -> Vec<u8> {
    let flow_id = flow_id.unwrap_or(code.flow_id()).to_owned();
    let (first, second) = match swap_keys {
        true => (code.second_key(), code.first_key()),
        false => (code.first_key(), code.second_key()),
    };
    let secret = code.secret().clone();
    let altered = match code {
        QrVerificationData::Verification(_) => {
            QrVerificationData::Verification(VerificationData::new(flow_id, first, second, secret))
        }
        QrVerificationData::SelfVerification(_) => QrVerificationData::SelfVerification(
            SelfVerificationData::new(flow_id, first, second, secret),
        ),
        QrVerificationData::SelfVerificationNoMasterKey(_) => {
            QrVerificationData::SelfVerificationNoMasterKey(SelfVerificationNoMasterKey::new(
                flow_id, first, second, secret,
            ))
        }
    };
    match altered.to_bytes() {
        Ok(bytes) => bytes,
        Err(error) => panic!("{error}"),
    }
}

fn decoded(code: &VerificationQrCodeData) -> QrVerificationData {
    match QrVerificationData::from_bytes(read_code(code)) {
        Ok(data) => data,
        Err(error) => panic!("not a verification code: {error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_that_can_scan_waits_for_the_user_instead_of_starting_emoji() {
    let (_server, first, _second, flow_id) = first_can_scan_second_shows().await;

    let flow = until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;

    assert!(flow.can_scan_qr_code);
    assert!(flow.can_start);
    assert!(flow.qr_code.is_none());
    let verification = first
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id);
    assert!(verification.is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn scanning_the_code_of_our_other_device_verifies_it_once_it_confirms() {
    let (server, first, second, flow_id) = first_can_scan_second_shows().await;
    until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;
    let code = read_code(&second.shows(ALICE, &flow_id).await);

    let scanned = scans(&first, ALICE, &flow_id, &code).await;

    assert_eq!(scanned, VerificationScanResultData::Scanned);
    let flow = until_state(&first, &flow_id, VerificationFlowStateData::Confirmed).await;
    assert!(!flow.can_scan_qr_code);
    assert!(!server.state().is_cross_signed(ALICE, "SECOND"));
    second.synced().await;
    second.confirms_scan(ALICE, &flow_id).await;
    first.synced().await;
    until_state(&first, &flow_id, VerificationFlowStateData::Done).await;
    flushed(&first).await;
    second.synced().await;
    assert!(second.qr(ALICE, &flow_id).is_done());
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
}

/// A new device of Alice's, which does not trust her identity yet, asks the
/// one her identity was set up on, which shows its code.
async fn new_device_scans_old_one() -> (TestServer, Account, Shower, String) {
    let server = TestServer::start().await;
    let old = Shower::new(&server, ALICE, "OLD").await;
    let new = Account::new(&server, ALICE, "NEW").await;
    new.queried(ALICE).await;
    old.0.queried(ALICE).await;
    let started = new.security.start_sas_verification("OLD", true).await;
    let Ok(flow_id) = started else {
        panic!("{started:?}");
    };
    old.accepts(ALICE, &flow_id, showing_methods()).await;
    new.synced().await;
    until_state(&new, &flow_id, VerificationFlowStateData::Ready).await;
    (server, new, old, flow_id)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_device_trusts_its_identity_once_the_device_it_scanned_confirms() {
    let (server, new, old, flow_id) = new_device_scans_old_one().await;
    assert!(!trusts(&new, ALICE).await);
    let code = read_code(&old.shows(ALICE, &flow_id).await);
    assert!(matches!(
        QrVerificationData::from_bytes(code.clone()),
        Ok(QrVerificationData::SelfVerification(_))
    ));

    let scanned = scans(&new, ALICE, &flow_id, &code).await;

    assert_eq!(scanned, VerificationScanResultData::Scanned);
    until_state(&new, &flow_id, VerificationFlowStateData::Confirmed).await;
    assert!(!trusts(&new, ALICE).await);
    assert!(!server.state().is_cross_signed(ALICE, "NEW"));
    old.synced().await;
    old.confirms_scan(ALICE, &flow_id).await;
    new.synced().await;
    until_state(&new, &flow_id, VerificationFlowStateData::Done).await;
    assert!(trusts(&new, ALICE).await);
    flushed(&new).await;
    old.synced().await;
    assert!(server.state().is_cross_signed(ALICE, "NEW"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_scan_after_the_flow_turned_to_emoji_is_too_late() {
    let (_server, new, old, flow_id) = new_device_scans_old_one().await;
    let code = read_code(&old.shows(ALICE, &flow_id).await);
    let started = new.security.start_sas_comparison(ALICE, &flow_id).await;
    assert!(started.is_ok(), "{started:?}");

    let scanned = scans(&new, ALICE, &flow_id, &code).await;

    assert_eq!(scanned, VerificationScanResultData::TooLate);
    assert!(!trusts(&new, ALICE).await);
    let verification = new
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id);
    assert!(matches!(verification, Some(Verification::SasV1(_))));
}

/// A peer that does not compare emoji leaves scanning its code as the only
/// way, and the user is not offered emoji that would end the flow.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_peer_without_emoji_is_only_scanned() {
    let (server, first, second, flow_id) = {
        let server = TestServer::start().await;
        let first = Account::new(&server, ALICE, "FIRST").await;
        let second = Shower::new(&server, ALICE, "SECOND").await;
        first.queried(ALICE).await;
        second.0.queried(ALICE).await;
        let started = first.security.start_sas_verification("SECOND", true).await;
        let Ok(flow_id) = started else {
            panic!("{started:?}");
        };
        let only_showing = vec![
            VerificationMethod::QrCodeShowV1,
            VerificationMethod::ReciprocateV1,
        ];
        second.accepts(ALICE, &flow_id, only_showing).await;
        first.synced().await;
        (server, first, second, flow_id)
    };

    let flow = until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;

    assert!(!flow.can_start);
    assert!(flow.can_scan_qr_code);
    let code = read_code(&second.shows(ALICE, &flow_id).await);
    let scanned = scans(&first, ALICE, &flow_id, &code).await;
    assert_eq!(scanned, VerificationScanResultData::Scanned);
    second.synced().await;
    second.confirms_scan(ALICE, &flow_id).await;
    first.synced().await;
    until_state(&first, &flow_id, VerificationFlowStateData::Done).await;
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_user_can_still_compare_emoji_instead_of_scanning() {
    let (_server, first, second, flow_id) = first_can_scan_second_shows().await;
    until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;

    let started = first.security.start_sas_comparison(ALICE, &flow_id).await;

    assert!(started.is_ok(), "{started:?}");
    second.synced().await;
    let state = second.request(ALICE, &flow_id).state();
    assert!(matches!(
        state,
        VerificationRequestState::Transitioned {
            verification: Verification::SasV1(_),
            ..
        }
    ));
    let flow = until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;
    assert!(!flow.can_scan_qr_code);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_without_a_camera_starts_emoji_with_a_peer_that_only_shows_its_code() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Scanner::new(&server, ALICE, "SECOND").await;
    first.queried(ALICE).await;
    second.0.queried(ALICE).await;
    let started = first.security.start_sas_verification("SECOND", false).await;
    let Ok(flow_id) = started else {
        panic!("{started:?}");
    };

    second.accepts(ALICE, &flow_id, showing_methods()).await;
    first.synced().await;

    let verification = first
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id);
    assert!(matches!(verification, Some(Verification::SasV1(_))));
    let flow = until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;
    assert!(!flow.can_scan_qr_code);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_that_can_scan_still_starts_emoji_with_a_peer_that_shows_no_code() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Scanner::new(&server, ALICE, "SECOND").await;
    first.queried(ALICE).await;
    second.0.queried(ALICE).await;
    let started = first.security.start_sas_verification("SECOND", true).await;
    let Ok(flow_id) = started else {
        panic!("{started:?}");
    };

    second
        .accepts(ALICE, &flow_id, vec![VerificationMethod::SasV1])
        .await;
    first.synced().await;

    let asked_for = second.request(ALICE, &flow_id);

    assert!(
        asked_for
            .their_supported_methods()
            .is_some_and(|methods| methods.contains(&VerificationMethod::QrCodeScanV1))
    );
    let verification = first
        .device
        .driver
        .machine()
        .get_verification(&user(ALICE), &flow_id);
    assert!(matches!(verification, Some(Verification::SasV1(_))));
    let flow = until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;
    assert!(!flow.can_scan_qr_code);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_without_a_camera_says_it_cannot_scan() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Scanner::new(&server, ALICE, "SECOND").await;
    first.queried(ALICE).await;
    second.0.queried(ALICE).await;

    let started = first.security.start_sas_verification("SECOND", false).await;

    let Ok(flow_id) = started else {
        panic!("{started:?}");
    };
    second.synced().await;
    let methods = second.request(ALICE, &flow_id).their_supported_methods();
    assert!(methods.is_some_and(|methods| {
        methods.contains(&VerificationMethod::QrCodeShowV1)
            && !methods.contains(&VerificationMethod::QrCodeScanV1)
    }));
}

/// Both can show and scan: this device shows its code and the user scans
/// the other one's instead, which takes the place of the code shown.
#[tokio::test(crate = "crate::testing::scoped")]
async fn scanning_their_code_replaces_the_one_we_show() {
    let server = TestServer::start().await;
    let alice = Shower::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    alice.0.queried(BOB).await;
    bob.queried(ALICE).await;
    let flow_id = alice.requests_with(BOB, "BOB", all_qr_methods()).await;
    bob.synced().await;
    until_state(&bob, &flow_id, VerificationFlowStateData::Requested).await;
    let accepted = bob
        .security
        .accept_verification(ALICE, &flow_id, true)
        .await;
    assert!(accepted.is_ok(), "{accepted:?}");
    let flow = until_state(&bob, &flow_id, VerificationFlowStateData::ShowingQrCode).await;
    assert!(flow.can_scan_qr_code);
    alice.synced().await;
    let code = read_code(&alice.shows(BOB, &flow_id).await);

    let scanned = scans(&bob, ALICE, &flow_id, &code).await;

    assert_eq!(scanned, VerificationScanResultData::Scanned);
    let flow = until_state(&bob, &flow_id, VerificationFlowStateData::Confirmed).await;
    assert!(flow.qr_code.is_none());
    alice.synced().await;
    alice.confirms_scan(BOB, &flow_id).await;
    bob.synced().await;
    until_state(&bob, &flow_id, VerificationFlowStateData::Done).await;
    flushed(&bob).await;
    bob.queried(ALICE).await;
    assert!(trusts(&bob, ALICE).await);
    alice.synced().await;
    assert!(alice.qr(BOB, &flow_id).is_done());
}

/// The way another user is verified: in a room, the other side showing the
/// code and this device scanning it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn scanning_another_users_code_in_a_room_verifies_them() {
    let server = TestServer::start().await;
    let alice = Shower::new(&server, ALICE, "ALICE").await;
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
    let methods = Some(showing_methods());
    let content = identity.verification_request_content(methods.clone());
    let security = &alice.0.security;
    let sent = security
        .room_events
        .send_verification_request(
            &security.outgoing,
            super::security_tests::verification_room(),
            content,
        )
        .await;
    let Ok(flow_id) = sent else {
        panic!("{sent:?}");
    };
    identity.request_verification(
        super::security_tests::verification_room(),
        &flow_id,
        methods,
    );
    let flow_id = flow_id.to_string();
    room.deliver_to_bob().await;
    let accepted = bob
        .security
        .accept_verification(ALICE, &flow_id, true)
        .await;
    assert!(accepted.is_ok(), "{accepted:?}");
    let flow = until_state(&bob, &flow_id, VerificationFlowStateData::Ready).await;
    assert!(flow.can_scan_qr_code);
    room.deliver_to_alice().await;
    let code = read_code(&alice.shows(BOB, &flow_id).await);

    let scanned = scans(&bob, ALICE, &flow_id, &code).await;

    assert_eq!(scanned, VerificationScanResultData::Scanned);
    flushed(&bob).await;
    room.deliver_to_alice().await;
    let qr = alice.qr(BOB, &flow_id);
    assert!(matches!(qr.state(), QrVerificationState::Scanned));
    room.alice_sends(qr.confirm_scanning()).await;
    room.deliver_to_bob().await;
    let flow = until_ended(&bob, &flow_id).await;
    assert_eq!(flow.state, VerificationFlowStateData::Done);
    flushed(&bob).await;
    bob.queried(ALICE).await;
    assert!(trusts(&bob, ALICE).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_is_no_code_of_this_flow_is_turned_away_and_the_flow_goes_on() {
    let (server, first, second, flow_id) = first_can_scan_second_shows().await;
    until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;
    let code = decoded(&second.shows(ALICE, &flow_id).await);

    let not_one = scans(&first, ALICE, &flow_id, b"https://example.org").await;
    let other_flow = altered(code.clone(), Some("another-flow"), false);
    let of_another_flow = scans(&first, ALICE, &flow_id, &other_flow).await;

    assert_eq!(not_one, VerificationScanResultData::NotVerificationCode);
    assert_eq!(
        of_another_flow,
        VerificationScanResultData::OtherVerification
    );
    let flow = shown(&first, &flow_id);
    assert!(flow.is_some_and(|flow| {
        flow.state == VerificationFlowStateData::Ready && flow.can_scan_qr_code
    }));
    let right = altered(code, None, false);
    let scanned = scans(&first, ALICE, &flow_id, &right).await;
    assert_eq!(scanned, VerificationScanResultData::Scanned);
    second.synced().await;
    second.confirms_scan(ALICE, &flow_id).await;
    first.synced().await;
    until_state(&first, &flow_id, VerificationFlowStateData::Done).await;
    flushed(&first).await;
    assert!(server.state().is_cross_signed(ALICE, "SECOND"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_code_with_other_keys_cancels_both_sides() {
    let (server, first, second, flow_id) = first_can_scan_second_shows().await;
    until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;
    let code = decoded(&second.shows(ALICE, &flow_id).await);

    let scanned = scans(&first, ALICE, &flow_id, &altered(code, None, true)).await;

    assert_eq!(scanned, VerificationScanResultData::KeysMismatch);
    let flow = until_cancelled(&first, &flow_id).await;
    assert!(
        cancelled_by_us_with(&flow, VerificationCancelCodeData::KeyMismatch),
        "{:?}",
        flow.state
    );
    flushed(&first).await;
    second.synced().await;
    assert!(second.request(ALICE, &flow_id).is_cancelled());
    assert!(!server.state().is_cross_signed(ALICE, "SECOND"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_other_side_cancelling_after_our_scan_ends_the_flow() {
    let (server, first, second, flow_id) = first_can_scan_second_shows().await;
    until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;
    let code = read_code(&second.shows(ALICE, &flow_id).await);
    let scanned = scans(&first, ALICE, &flow_id, &code).await;
    assert_eq!(scanned, VerificationScanResultData::Scanned);
    second.synced().await;

    second
        .send(
            second
                .qr(ALICE, &flow_id)
                .cancel_with_code(CancelCode::User),
        )
        .await;
    first.synced().await;

    let flow = until_cancelled(&first, &flow_id).await;
    let cancellation = flow.cancellation.as_ref();
    assert!(cancellation.is_some_and(|cancellation| {
        !cancellation.cancelled_by_us
            && matches!(cancellation.code, VerificationCancelCodeData::User)
    }));
    flushed(&first).await;
    assert!(!server.state().is_cross_signed(ALICE, "SECOND"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_scan_after_the_flow_ended_is_too_late() {
    let (_server, first, second, flow_id) = first_can_scan_second_shows().await;
    until_state(&first, &flow_id, VerificationFlowStateData::Ready).await;
    let code = read_code(&second.shows(ALICE, &flow_id).await);
    let cancelled = first.security.cancel_verification(ALICE, &flow_id).await;
    assert!(cancelled.is_ok(), "{cancelled:?}");
    until_cancelled(&first, &flow_id).await;

    let scanned = scans(&first, ALICE, &flow_id, &code).await;

    assert_eq!(scanned, VerificationScanResultData::TooLate);
}
