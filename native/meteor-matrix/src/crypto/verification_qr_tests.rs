//! QR code verification run to its end against the test server. This device
//! shows the code; the device that scans it is a second machine driven by
//! hand, as Meteor cannot scan yet. It reads the code the way a camera would,
//! from the modules the UI paints.

use super::{
    pause,
    security_tests::Account,
    test_server::{ALICE, BOB, TestServer},
    verification_sas_tests::{
        Peer as Scanner, cancel_code, cancelled_by_us_with, flushed, trusts, until_ended,
        until_flow, user,
    },
    verification_timeout::stand_in,
};
use matrix_sdk_crypto::{
    QrVerification, QrVerificationState, Verification, VerificationRequestState,
    matrix_sdk_qrcode::QrVerificationData,
};
use meteor_dto::{
    VerificationCancelCodeData, VerificationFlowData, VerificationFlowStateData,
    VerificationQrCodeData,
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

    let accepted = bob.security.accept_verification(ALICE, &flow_id).await;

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

#[tokio::test]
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

#[tokio::test]
async fn a_device_holding_the_keys_shows_a_code_that_has_it_sign_the_scanner() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Scanner::new(&server, ALICE, "SECOND").await;
    first.queried(ALICE).await;
    second.0.queried(ALICE).await;
    let started = first.security.start_sas_verification("SECOND").await;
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

#[tokio::test]
async fn a_device_without_the_keys_shows_a_code_that_has_the_scanner_sign_it() {
    let server = TestServer::start().await;
    let first = Scanner::new(&server, ALICE, "FIRST").await;
    let second = Account::new(&server, ALICE, "SECOND").await;
    first.0.queried(ALICE).await;
    second.queried(ALICE).await;
    let started = second.security.start_sas_verification("FIRST").await;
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
async fn a_peer_that_cannot_scan_gets_emoji_to_compare() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Scanner::new(&server, ALICE, "SECOND").await;
    first.queried(ALICE).await;
    second.0.queried(ALICE).await;
    let started = first.security.start_sas_verification("SECOND").await;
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
#[tokio::test]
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

#[tokio::test]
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
#[tokio::test]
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
#[tokio::test]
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
#[tokio::test]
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
#[tokio::test]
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
