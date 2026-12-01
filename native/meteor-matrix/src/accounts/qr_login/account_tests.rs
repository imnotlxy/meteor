//! QR code logins between two runs of the app on one homeserver: what ends
//! up on disk and on the server, and whether the device that was let in
//! starts out verified.

use super::{GrantStart, Input, LoginStart, QrGrantSupport};
use crate::accounts::{Account, SyncPolicy, layout};
use crate::crypto::test_server::{ALICE, TestServer, access_token};
use crate::runtime::MatrixRuntime;
use crate::runtime::testing::{App, SessionEnder};
use meteor_net::{
    auth::rendezvous::poll_every_in_tests,
    testing::{FakeDeviceGrant, FakeRendezvous, Route, scratch_dir},
};
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};

/// A homeserver that has what a QR code login needs, on top of what the
/// test server does for an account.
struct Home {
    server: TestServer,
    sessions: FakeRendezvous,
    grants: FakeDeviceGrant,
}

impl Home {
    async fn start() -> Self {
        Self::with(FakeDeviceGrant::of(ALICE)).await
    }

    async fn with(grants: FakeDeviceGrant) -> Self {
        Self::keeping_sessions(grants, true).await
    }

    async fn keeping_sessions(grants: FakeDeviceGrant, kept: bool) -> Self {
        let unrecognized = || {
            Route::with_status(
                "404 Not Found",
                json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }),
            )
        };
        Self::answering_for_sessions(grants, kept, unrecognized).await
    }

    /// One whose `/versions` names the 2024 sessions if `kept`, and that
    /// answers every request for a session with `instead` if not.
    async fn answering_for_sessions(
        grants: FakeDeviceGrant,
        kept: bool,
        instead: fn() -> Route,
    ) -> Self {
        poll_every_in_tests(Duration::from_millis(5));
        let sessions = FakeRendezvous::default();
        let grants = grants.issuing(access_token);
        let answering = (sessions.clone(), grants.clone());
        let server = TestServer::start_also_answering(move |asked| {
            let (sessions, grants) = &answering;
            if asked.line.contains("/versions") {
                return Some(Route::ok(json!({
                    "versions": ["v1.11"],
                    "unstable_features": {
                        "org.matrix.simplified_msc3575": true,
                        "org.matrix.msc4108": kept,
                    },
                })));
            }
            if !kept && asked.line.contains("/rendezvous") {
                return Some(instead());
            }
            sessions.answer(asked).or_else(|| grants.answer(asked))
        })
        .await;
        server.state().sync_waits = true;
        server.state().announces_signatures = true;
        Self {
            server,
            sessions,
            grants,
        }
    }

    /// A run of the app that talks to this homeserver.
    async fn app(&self, name: &str) -> App {
        let ender = SessionEnder::default();
        let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
        let policy = SyncPolicy::ForegroundOnly;
        App::under(
            policy,
            self.server.clone(),
            scratch_dir(name),
            runtime,
            ender,
        )
        .await
    }

    /// The app of a device that is signed in and holds the secrets.
    async fn signed_in_app(&self) -> (App, Arc<Account>) {
        let app = self.app("qr-existing").await;
        let account = app.login("alice").await;
        until_verified(&account).await;
        (app, account)
    }

    fn new_device_showing(&self, app: &App) -> u64 {
        let start = LoginStart::Showing {
            server_name_or_url: self.server.url.clone(),
        };
        started(app.manager.qr_sign_in(&app.issued(), start))
    }
}

fn started(attempt: crate::error::OpResult<u64>) -> u64 {
    match attempt {
        Ok(attempt) => attempt,
        Err(error) => panic!("{error:?}"),
    }
}

async fn until_verified(account: &Account) {
    let Some(session) = account.session() else {
        panic!("the account is not running");
    };
    let mut trust = session.crypto.own_trust();
    let verified = trust.wait_for(|trust| *trust == Some(true)).await;
    assert!(verified.is_ok(), "the account ended");
}

/// What the app shows of `attempt` once that is at `step`.
async fn shown_at(app: &App, attempt: u64, step: &str) -> Value {
    let at_step = |heard: &Value| heard["attempt"] == attempt && heard["step"] == step;
    app.heard
        .until(|heard| {
            heard
                .iter()
                .any(|heard| heard.name == "qr_login_progress" && at_step(&heard.data))
        })
        .await;
    let shown = app.heard.named("qr_login_progress");
    let found = shown.into_iter().rev().find(at_step);
    found.unwrap_or_default()
}

/// The code comes with a picture the app can draw as it is.
fn code_in(shown: &Value) -> Vec<u8> {
    let side = shown["qrCode"]["size"].as_u64().unwrap_or_default();
    let modules = shown["qrCode"]["modules"].as_str().unwrap_or_default();
    assert!(side >= 21, "{shown}");
    assert_eq!(modules.len() as u64, side * side);
    assert!(modules.contains('1') && modules.bytes().all(|module| matches!(module, b'0' | b'1')));
    serde_json::from_value(shown["qr"].clone()).unwrap_or_else(|error| panic!("{error}"))
}

fn accounts_on_disk(app: &App) -> usize {
    layout::account_dirs(&app.dir).len()
}

/// The user at the existing device sends the new one's code off and
/// approves it at the authorization server.
async fn approved(home: &Home, existing: &App, attempt: u64) {
    let opening = shown_at(existing, attempt, "openingVerification").await;
    assert_eq!(
        opening["verificationUri"],
        format!("{}/link", home.server.url)
    );
    existing
        .manager
        .qr_login_input(attempt, Input::VerificationOpened(true));
    home.grants.until_asked().await;
    home.grants.approve();
}

async fn the_device_let_in_is_verified_from_the_start(new_shows: bool) {
    let home = Home::start().await;
    let (existing, account) = home.signed_in_app().await;
    let support = account.qr_grant_support().await;
    let both = QrGrantSupport {
        can_scan: true,
        can_show: true,
    };
    assert_eq!(support.ok(), Some(both));
    let new = home.app("qr-new").await;

    let (signing_in, letting_in);
    if new_shows {
        signing_in = home.new_device_showing(&new);
        let code = code_in(&shown_at(&new, signing_in, "showingQr").await);
        let start = GrantStart::Scanned(code);
        letting_in = started(existing.manager.qr_let_in(&account, start));
        let check_code = shown_at(&existing, letting_in, "showingCheckCode").await;
        let check_code = check_code["checkCode"].as_str().unwrap_or_default();
        shown_at(&new, signing_in, "enteringCheckCode").await;
        let entered = Input::CheckCode(check_code.to_owned());
        new.manager.qr_login_input(signing_in, entered);
    } else {
        letting_in = started(existing.manager.qr_let_in(&account, GrantStart::Showing));
        let code = code_in(&shown_at(&existing, letting_in, "showingQr").await);
        let start = LoginStart::Scanned(code);
        signing_in = started(new.manager.qr_sign_in(&new.issued(), start));
        let check_code = shown_at(&new, signing_in, "showingCheckCode").await;
        let check_code = check_code["checkCode"].as_str().unwrap_or_default();
        shown_at(&existing, letting_in, "enteringCheckCode").await;
        let entered = Input::CheckCode(check_code.to_owned());
        existing.manager.qr_login_input(letting_in, entered);
    }
    approved(&home, &existing, letting_in).await;

    shown_at(&new, signing_in, "done").await;
    shown_at(&existing, letting_in, "done").await;
    let let_in = new.foreground();
    until_verified(&let_in).await;
    let device_id = home.grants.device_id().unwrap_or_default();
    let stored = let_in.dir().session_store().read();
    let stored = stored.unwrap_or_else(|| panic!("nothing is stored"));
    assert_eq!(stored.session.meta().user_id, ALICE);
    assert_eq!(stored.session.meta().device_id, device_id.as_str());
    assert!(home.server.state().is_cross_signed(ALICE, &device_id));
    assert_eq!(let_in.qr_grant_support().await.ok(), Some(both));
    assert_eq!(accounts_on_disk(&new), 1);
    assert!(!home.grants.revoked());
    home.sessions.until_open(0).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_let_in_by_showing_a_code_is_verified_from_the_start() {
    the_device_let_in_is_verified_from_the_start(true).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_let_in_by_scanning_a_code_is_verified_from_the_start() {
    the_device_let_in_is_verified_from_the_start(false).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cancelled_attempt_leaves_nothing_behind() {
    let home = Home::start().await;
    let new = home.app("qr-cancelled").await;
    let attempt = home.new_device_showing(&new);
    shown_at(&new, attempt, "showingQr").await;
    assert_eq!(home.sessions.open(), 1);

    new.manager.cancel_qr_login(attempt);

    let failed = shown_at(&new, attempt, "failed").await;
    assert_eq!(failed["failure"], "cancelled");
    home.sessions.until_open(0).await;
    assert_eq!(accounts_on_disk(&new), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_attempt_takes_the_place_of_the_one_before() {
    let home = Home::start().await;
    let new = home.app("qr-replaced").await;
    let first = home.new_device_showing(&new);
    shown_at(&new, first, "showingQr").await;

    let second = home.new_device_showing(&new);

    assert_ne!(first, second);
    let failed = shown_at(&new, first, "failed").await;
    assert_eq!(failed["failure"], "cancelled");
    shown_at(&new, second, "showingQr").await;
    new.manager.cancel_qr_login(first);
    new.manager
        .qr_login_input(first, Input::CheckCode("00".to_owned()));
    assert_eq!(home.sessions.open(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_on_the_new_device_tells_the_one_that_waits() {
    let home = Home::start().await;
    let (existing, account) = home.signed_in_app().await;
    let new = home.app("qr-called-off").await;
    let letting_in = started(existing.manager.qr_let_in(&account, GrantStart::Showing));
    let code = code_in(&shown_at(&existing, letting_in, "showingQr").await);
    let signing_in = started(
        new.manager
            .qr_sign_in(&new.issued(), LoginStart::Scanned(code)),
    );
    let check_code = shown_at(&new, signing_in, "showingCheckCode").await;
    let check_code = check_code["checkCode"].as_str().unwrap_or_default();
    shown_at(&existing, letting_in, "enteringCheckCode").await;
    let entered = Input::CheckCode(check_code.to_owned());
    existing.manager.qr_login_input(letting_in, entered);
    shown_at(&existing, letting_in, "openingVerification").await;
    existing
        .manager
        .qr_login_input(letting_in, Input::VerificationOpened(true));
    let waiting = shown_at(&new, signing_in, "waitingForApproval").await;
    assert_eq!(waiting["userCode"], meteor_net::testing::USER_CODE);

    new.manager.cancel_qr_login(signing_in);

    let failed = shown_at(&new, signing_in, "failed").await;
    assert_eq!(failed["failure"], "cancelled");
    let failed = shown_at(&existing, letting_in, "failed").await;
    assert_eq!(failed["failure"], "otherDeviceCancelled");
    assert_eq!(accounts_on_disk(&new), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_whose_server_has_no_device_codes_offers_no_way_in() {
    let home = Home::with(FakeDeviceGrant::of(ALICE).without_device_codes()).await;
    let (_existing, account) = home.signed_in_app().await;

    let support = account.qr_grant_support().await;

    assert_eq!(support, Ok(QrGrantSupport::default()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_whose_homeserver_keeps_no_sessions_lets_no_device_in_by_qr_code() {
    let home = Home::keeping_sessions(FakeDeviceGrant::of(ALICE), false).await;
    let (_existing, account) = home.signed_in_app().await;

    let support = account.qr_grant_support().await;

    assert_eq!(support, Ok(QrGrantSupport::default()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_whose_homeserver_could_not_say_keeps_the_way_in_by_qr_code() {
    let home = Home::answering_for_sessions(FakeDeviceGrant::of(ALICE), false, unavailable).await;
    let (_existing, account) = home.signed_in_app().await;

    let support = account.qr_grant_support().await;

    let both = QrGrantSupport {
        can_scan: true,
        can_show: true,
    };
    assert_eq!(support, Ok(both));
}

fn unavailable() -> Route {
    Route::with_status(
        "503 Service Unavailable",
        json!({ "errcode": "M_UNKNOWN", "error": "try later" }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn showing_a_code_tells_a_homeserver_that_could_not_say_from_one_without_sessions() {
    let failing = Home::answering_for_sessions(FakeDeviceGrant::of(ALICE), false, unavailable);
    let (existing, account) = failing.await.signed_in_app().await;
    let attempt = started(existing.manager.qr_let_in(&account, GrantStart::Showing));
    let failed = shown_at(&existing, attempt, "failed").await;
    assert_eq!(failed["failure"], "error");

    let without = Home::keeping_sessions(FakeDeviceGrant::of(ALICE), false).await;
    let (existing, account) = without.signed_in_app().await;
    let attempt = started(existing.manager.qr_let_in(&account, GrantStart::Showing));
    let failed = shown_at(&existing, attempt, "failed").await;
    assert_eq!(failed["failure"], "unsupported");
}
