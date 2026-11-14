//! A new device and an existing one going through a QR code login against a
//! homeserver with rendezvous sessions and device codes, in both directions
//! and both generations of the protocol, and what each makes of the other
//! one misbehaving.

use super::{
    channel::{Intent, SecureChannel},
    code::Scanned,
    flow::{Flow, Input},
    grant::{self, GrantStart, Granting},
    login::{self, LoginStart},
    messages::{DeviceGrantRequest, FailureReason, Message},
};
use crate::crypto::test_server::{ALICE, net_at};
use matrix_sdk_crypto::types::SecretsBundle;
use meteor_dto::{QrLoginFailure, QrLoginProgress, QrLoginStep};
use meteor_net::{
    Net,
    auth::rendezvous::{
        RendezvousKind::{self, Etag, Sequenced},
        poll_every_in_tests,
    },
    testing::{FakeDeviceGrant, FakeRendezvous, Route, ScratchDir, USER_CODE, headed_server},
};
use serde_json::json;
use std::time::Duration;
use tokio::{
    sync::{mpsc, watch},
    task::JoinHandle,
};

/// A homeserver, and the device that is signed in to it.
struct Home {
    url: String,
    sessions: FakeRendezvous,
    grants: FakeDeviceGrant,
    signed_in: Net,
    _dir: ScratchDir,
}

impl Home {
    /// One whose sessions are of `kind`, which is the only one it has.
    async fn with(kind: RendezvousKind) -> Self {
        let sessions = match kind {
            Etag => FakeRendezvous::default().without_sequenced(),
            Sequenced => FakeRendezvous::default(),
        };
        Self::serving(sessions, FakeDeviceGrant::of(ALICE), kind == Etag).await
    }

    async fn serving(
        sessions: FakeRendezvous,
        grants: FakeDeviceGrant,
        with_2024_sessions: bool,
    ) -> Self {
        poll_every_in_tests(Duration::from_millis(5));
        let answering = (sessions.clone(), grants.clone());
        let (url, _) = headed_server(move |asked| {
            let (sessions, grants) = &answering;
            if let Some(route) = sessions.answer(asked).or_else(|| grants.answer(asked)) {
                return route;
            }
            if asked.line.contains("/versions") {
                return Route::ok(json!({
                    "versions": ["v1.15"],
                    "unstable_features": {
                        "org.matrix.msc4108": with_2024_sessions,
                        "org.matrix.simplified_msc3575": true,
                    },
                }));
            }
            Route::with_status("404 Not Found", json!({ "errcode": "M_UNRECOGNIZED" }))
        })
        .await;
        let dir = meteor_net::testing::scratch_dir("qr-existing");
        let signed_in = net_at(&dir, &url, ALICE, "EXISTING");
        Self {
            url,
            sessions,
            grants,
            signed_in,
            _dir: dir,
        }
    }

    fn existing_device(&self, start: GrantStart) -> Device<()> {
        self.existing_device_holding(Some(secrets()), start)
    }

    fn existing_device_holding(
        &self,
        secrets: Option<SecretsBundle>,
        start: GrantStart,
    ) -> Device<()> {
        let granting = Granting {
            net: self.signed_in.clone(),
            secrets,
        };
        Device::running(|mut flow| async move {
            let let_in = grant::let_in(&mut flow, granting, start).await;
            flow.finish(let_in, true).await
        })
    }

    fn new_device_showing(&self) -> Device<Arrived> {
        new_device(LoginStart::Showing {
            server_name_or_url: self.url.clone(),
        })
    }

    /// Someone who speaks the protocol by hand shows a code as the existing
    /// device would.
    async fn stranger_showing(&self, kind: RendezvousKind) -> (SecureChannel, Vec<u8>) {
        let intent = Intent::Reciprocate {
            server_name: self.url.clone(),
        };
        match SecureChannel::host(&self.signed_in, kind, intent).await {
            Ok(hosted) => hosted,
            Err(error) => panic!("{error}"),
        }
    }
}

fn secrets() -> SecretsBundle {
    let bundle = json!({
        "cross_signing": {
            "master_key": "master",
            "self_signing_key": "self-signing",
            "user_signing_key": "user-signing",
        },
        "backup": null,
    });
    serde_json::from_value(bundle).unwrap_or_else(|error| panic!("{error}"))
}

/// The master key among the secrets a new device ended up with.
type Arrived = Option<String>;

fn new_device(start: LoginStart) -> Device<Arrived> {
    Device::running(|mut flow| async move {
        let signed_in = login::sign_in(&mut flow, start).await.map(|signed_in| {
            signed_in.login.taken_up();
            let secrets = signed_in.secrets?;
            Some(secrets.cross_signing.master_key.clone())
        });
        flow.finish(signed_in, false).await
    })
}

/// One side of an attempt, with what its app would show and enter.
struct Device<T> {
    shown: watch::Receiver<Vec<QrLoginProgress>>,
    inputs: mpsc::UnboundedSender<Input>,
    ended: JoinHandle<Option<T>>,
}

impl<T: Send + 'static> Device<T> {
    fn running<Run>(run: impl FnOnce(Flow) -> Run) -> Self
    where
        Run: Future<Output = Option<T>> + Send + 'static,
    {
        let (showing, shown) = watch::channel(Vec::new());
        let (inputs, entered) = mpsc::unbounded_channel();
        let report = Box::new(move |progress: &QrLoginProgress| {
            showing.send_modify(|shown| shown.push(progress.clone()));
        });
        let ended = tokio::spawn(run(Flow::new(1, report, entered)));
        Self {
            shown,
            inputs,
            ended,
        }
    }

    async fn reached(&mut self, step: QrLoginStep) -> QrLoginProgress {
        let at_step = |shown: &Vec<QrLoginProgress>| {
            shown
                .iter()
                .rev()
                .find(|progress| progress.step == step)
                .cloned()
        };
        let reached = match self.shown.wait_for(|shown| at_step(shown).is_some()).await {
            Ok(shown) => at_step(&shown),
            Err(_) => None,
        };
        reached.unwrap_or_else(|| panic!("the attempt ended before {step:?}: {:?}", self.steps()))
    }

    fn steps(&self) -> Vec<QrLoginStep> {
        let shown = self.shown.borrow();
        shown.iter().map(|progress| progress.step).collect()
    }

    async fn showed_code(&mut self) -> Vec<u8> {
        let showing = self.reached(QrLoginStep::ShowingQr).await;
        showing.qr.unwrap_or_else(|| panic!("no code is shown"))
    }

    async fn showed_check_code(&mut self) -> String {
        let showing = self.reached(QrLoginStep::ShowingCheckCode).await;
        showing
            .check_code
            .unwrap_or_else(|| panic!("no check code is shown"))
    }

    async fn enters_check_code(&mut self, check_code: &str) {
        self.reached(QrLoginStep::EnteringCheckCode).await;
        self.enters(Input::CheckCode(check_code.to_owned()));
    }

    fn enters(&self, input: Input) {
        assert!(self.inputs.send(input).is_ok(), "the attempt is over");
    }

    async fn failed(&mut self) -> QrLoginFailure {
        let failed = self.reached(QrLoginStep::Failed).await;
        failed.failure.unwrap_or_else(|| panic!("no failure"))
    }

    async fn ended(self) -> Option<T> {
        match self.ended.await {
            Ok(ended) => ended,
            Err(error) => panic!("{error}"),
        }
    }
}

/// Both devices up to the point where the channel is open and the user is
/// about to be sent to the authorization server.
async fn met(home: &Home, new_shows: bool) -> (Device<Arrived>, Device<()>) {
    if new_shows {
        let mut new = home.new_device_showing();
        let code = new.showed_code().await;
        let mut existing = home.existing_device(GrantStart::Scanned(code));
        let check_code = existing.showed_check_code().await;
        new.enters_check_code(&check_code).await;
        (new, existing)
    } else {
        let mut existing = home.existing_device(GrantStart::Showing);
        let code = existing.showed_code().await;
        let mut new = new_device(LoginStart::Scanned(code));
        let check_code = new.showed_check_code().await;
        existing.enters_check_code(&check_code).await;
        (new, existing)
    }
}

async fn the_new_device_is_let_in(kind: RendezvousKind, new_shows: bool) {
    let home = Home::with(kind).await;
    let (mut new, mut existing) = met(&home, new_shows).await;

    let opening = existing.reached(QrLoginStep::OpeningVerification).await;
    let page = opening.verification_uri.unwrap_or_default();
    assert_eq!(page, format!("{}/link", home.url));
    existing.enters(Input::VerificationOpened(true));
    let waiting = new.reached(QrLoginStep::WaitingForApproval).await;
    assert_eq!(waiting.user_code.as_deref(), Some(USER_CODE));
    existing.reached(QrLoginStep::WaitingForApproval).await;
    home.grants.until_asked().await;
    home.grants.approve();

    new.reached(QrLoginStep::Done).await;
    existing.reached(QrLoginStep::Done).await;
    assert_eq!(new.ended().await, Some(Some("master".to_owned())));
    assert_eq!(existing.ended().await, Some(()));
    assert!(!home.grants.revoked());
    assert_eq!(home.sessions.open(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_device_showing_a_2024_code_is_let_in() {
    the_new_device_is_let_in(Etag, true).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_device_scanning_a_2024_code_is_let_in() {
    the_new_device_is_let_in(Etag, false).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_device_showing_an_msc4388_code_is_let_in() {
    the_new_device_is_let_in(Sequenced, true).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_device_scanning_an_msc4388_code_is_let_in() {
    the_new_device_is_let_in(Sequenced, false).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_homeserver_with_both_generations_gets_the_one_the_clients_in_use_speak() {
    let home = Home::serving(FakeRendezvous::default(), FakeDeviceGrant::of(ALICE), true).await;
    let code = home.new_device_showing().showed_code().await;
    assert!(code.starts_with(b"MATRIX"));
    let code = home
        .existing_device(GrantStart::Showing)
        .showed_code()
        .await;
    assert!(code.starts_with(b"MATRIX"));

    let newer_only = Home::with(Sequenced).await;
    let code = newer_only.new_device_showing().showed_code().await;
    assert!(code.starts_with(b"IO_ELEMENT_MSC4388"));
}

async fn a_wrong_check_code_ends_the_attempt_on_both_devices(new_shows: bool) {
    let home = Home::with(Etag).await;
    let (shown, mut new, mut existing);
    if new_shows {
        new = home.new_device_showing();
        let code = new.showed_code().await;
        existing = home.existing_device(GrantStart::Scanned(code));
        shown = existing.showed_check_code().await;
    } else {
        existing = home.existing_device(GrantStart::Showing);
        let code = existing.showed_code().await;
        new = new_device(LoginStart::Scanned(code));
        shown = new.showed_check_code().await;
    }
    let mistyped = if shown == "11" { "12" } else { "11" };
    if new_shows {
        new.enters_check_code(mistyped).await;
        assert_eq!(new.failed().await, QrLoginFailure::WrongCheckCode);
        assert_eq!(
            existing.failed().await,
            QrLoginFailure::OtherDeviceCancelled
        );
    } else {
        existing.enters_check_code(mistyped).await;
        assert_eq!(existing.failed().await, QrLoginFailure::WrongCheckCode);
        assert_eq!(new.failed().await, QrLoginFailure::OtherDeviceCancelled);
    }

    assert_eq!(new.ended().await, None);
    assert_eq!(existing.ended().await, None);
    assert_eq!(home.sessions.open(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_wrong_check_code_on_the_new_device_ends_the_attempt_on_both() {
    a_wrong_check_code_ends_the_attempt_on_both_devices(true).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_wrong_check_code_on_the_existing_device_ends_the_attempt_on_both() {
    a_wrong_check_code_ends_the_attempt_on_both_devices(false).await;
}

/// Both devices, with the new one waiting for the user's answer at the
/// authorization server.
async fn waiting_for_approval(home: &Home) -> (Device<Arrived>, Device<()>) {
    let (mut new, mut existing) = met(home, true).await;
    existing.reached(QrLoginStep::OpeningVerification).await;
    existing.enters(Input::VerificationOpened(true));
    new.reached(QrLoginStep::WaitingForApproval).await;
    home.grants.until_asked().await;
    (new, existing)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_user_who_refuses_at_the_authorization_server_ends_it_on_both_devices() {
    let home = Home::with(Sequenced).await;
    let (mut new, mut existing) = waiting_for_approval(&home).await;

    home.grants.deny();

    assert_eq!(new.failed().await, QrLoginFailure::Declined);
    assert_eq!(existing.failed().await, QrLoginFailure::Declined);
    assert_eq!(new.ended().await, None);
    existing.ended().await;
    assert_eq!(home.sessions.open(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_code_nobody_approved_in_time_ends_it_on_both_devices() {
    let home = Home::with(Etag).await;
    let (mut new, mut existing) = waiting_for_approval(&home).await;

    home.grants.expire();

    assert_eq!(new.failed().await, QrLoginFailure::Expired);
    assert_eq!(existing.failed().await, QrLoginFailure::Expired);
    existing.ended().await;
    assert_eq!(home.sessions.open(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_the_existing_device_cannot_open_ends_it_on_both_devices() {
    let home = Home::with(Etag).await;
    let (mut new, mut existing) = met(&home, false).await;
    existing.reached(QrLoginStep::OpeningVerification).await;

    existing.enters(Input::VerificationOpened(false));

    assert_eq!(
        existing.failed().await,
        QrLoginFailure::CannotOpenVerification
    );
    assert_eq!(new.failed().await, QrLoginFailure::CannotOpenVerification);
    new.ended().await;
    assert_eq!(home.sessions.open(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_that_is_there_before_anyone_approved_it_is_not_let_in() {
    let home = Home::with(Etag).await;
    home.grants.approve();
    let (mut new, mut existing) = met(&home, true).await;

    assert_eq!(existing.failed().await, QrLoginFailure::DeviceAlreadyExists);
    assert_eq!(new.failed().await, QrLoginFailure::DeviceAlreadyExists);
    assert!(!existing.steps().contains(&QrLoginStep::OpeningVerification));
}

/// The existing device with a channel open to someone who speaks the
/// protocol by hand.
async fn existing_device_with_a_stranger(home: &Home) -> (Device<()>, SecureChannel) {
    let mut existing = home.existing_device(GrantStart::Showing);
    let code = existing.showed_code().await;
    let scanned = Scanned::read(&code).unwrap_or_else(|error| panic!("{error}"));
    let (stranger, check_code) = match SecureChannel::join(&scanned).await {
        Ok(joined) => joined,
        Err(error) => panic!("{error}"),
    };
    existing.enters_check_code(&check_code).await;
    (existing, stranger)
}

fn asking_for(device_id: &str, page: &str) -> Message {
    Message::Protocol(DeviceGrantRequest {
        device_id: device_id.to_owned(),
        verification_uri: page.to_owned(),
        verification_uri_complete: None,
    })
}

async fn said(channel: &mut SecureChannel, message: Message) {
    if let Err(error) = channel.send(&message).await {
        panic!("{error}");
    }
}

async fn heard(channel: &mut SecureChannel) -> Message {
    match channel.receive().await {
        Ok(message) => message,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_secrets_stay_when_the_homeserver_does_not_know_the_device() {
    let home = Home::with(Sequenced).await;
    let (mut existing, mut stranger) = existing_device_with_a_stranger(&home).await;
    assert!(matches!(
        heard(&mut stranger).await,
        Message::Protocols {
            offers_device_grant: true,
            ..
        }
    ));
    let page = format!("{}/link", home.url);
    said(&mut stranger, asking_for("NEVERSIGNEDIN", &page)).await;
    existing.reached(QrLoginStep::OpeningVerification).await;
    existing.enters(Input::VerificationOpened(true));
    assert!(matches!(
        heard(&mut stranger).await,
        Message::ProtocolAccepted
    ));

    said(&mut stranger, Message::Success).await;

    assert_eq!(existing.failed().await, QrLoginFailure::DeviceNotFound);
    assert!(matches!(
        heard(&mut stranger).await,
        Message::Failure(FailureReason::DeviceNotFound)
    ));
    assert!(!existing.steps().contains(&QrLoginStep::Finishing));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_anyone_on_the_way_could_replace_is_not_opened() {
    let home = Home::with(Etag).await;
    let (mut existing, mut stranger) = existing_device_with_a_stranger(&home).await;

    let page = "http://id.example.org/link";
    said(&mut stranger, asking_for("NEWDEVICE", page)).await;

    assert_eq!(
        existing.failed().await,
        QrLoginFailure::CannotOpenVerification
    );
    assert!(matches!(
        heard(&mut stranger).await,
        Message::Failure(FailureReason::UnableToOpenVerificationUri)
    ));
    assert!(!existing.steps().contains(&QrLoginStep::OpeningVerification));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_way_of_signing_in_the_existing_device_does_not_know_is_turned_down() {
    let home = Home::with(Etag).await;
    let (mut existing, mut stranger) = existing_device_with_a_stranger(&home).await;

    said(&mut stranger, Message::UnknownProtocol).await;

    assert_eq!(existing.failed().await, QrLoginFailure::Unsupported);
    assert!(matches!(
        heard(&mut stranger).await,
        Message::Failure(FailureReason::UnsupportedProtocol)
    ));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_out_of_turn_ends_the_attempt() {
    let home = Home::with(Etag).await;
    let (mut existing, mut stranger) = existing_device_with_a_stranger(&home).await;

    said(&mut stranger, Message::Success).await;

    assert_eq!(existing.failed().await, QrLoginFailure::Insecure);
    assert!(matches!(
        heard(&mut stranger).await,
        Message::Failure(FailureReason::UnexpectedMessageReceived)
    ));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_other_device_calling_it_off_is_told_as_that() {
    let home = Home::with(Etag).await;
    let (mut existing, mut stranger) = existing_device_with_a_stranger(&home).await;

    said(
        &mut stranger,
        Message::Failure(FailureReason::UserCancelled),
    )
    .await;

    assert_eq!(
        existing.failed().await,
        QrLoginFailure::OtherDeviceCancelled
    );
    existing.ended().await;
    assert_eq!(home.sessions.open(), 0);
}

/// The new device with a channel open to someone who shows a code like an
/// existing device and speaks the protocol by hand.
async fn new_device_with_a_stranger(
    home: &Home,
    kind: RendezvousKind,
) -> (Device<Arrived>, SecureChannel) {
    let (mut stranger, code) = home.stranger_showing(kind).await;
    let mut new = new_device(LoginStart::Scanned(code));
    if let Err(error) = stranger.accept().await {
        panic!("{error}");
    }
    let check_code = new.showed_check_code().await;
    if let Err(error) = stranger.confirm(&check_code) {
        panic!("{error}");
    }
    (new, stranger)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_existing_device_without_device_codes_cannot_let_the_new_one_in() {
    let home = Home::with(Sequenced).await;
    let (mut new, mut stranger) = new_device_with_a_stranger(&home, Sequenced).await;

    let protocols = Message::Protocols {
        homeserver: home.url.clone(),
        offers_device_grant: false,
    };
    said(&mut stranger, protocols).await;

    assert_eq!(new.failed().await, QrLoginFailure::Unsupported);
    assert!(matches!(
        heard(&mut stranger).await,
        Message::Failure(FailureReason::UnsupportedProtocol)
    ));
    assert_eq!(home.grants.device_id(), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_existing_device_that_gave_up_ends_the_wait_for_approval() {
    let home = Home::with(Etag).await;
    let (mut new, mut stranger) = new_device_with_a_stranger(&home, Etag).await;
    assert!(matches!(heard(&mut stranger).await, Message::Protocol(_)));
    said(&mut stranger, Message::ProtocolAccepted).await;
    new.reached(QrLoginStep::WaitingForApproval).await;
    home.grants.until_asked().await;

    said(
        &mut stranger,
        Message::Failure(FailureReason::UserCancelled),
    )
    .await;

    assert_eq!(new.failed().await, QrLoginFailure::OtherDeviceCancelled);
    assert_eq!(new.ended().await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_session_the_other_device_ended_ends_the_wait_for_approval() {
    let home = Home::with(Sequenced).await;
    let (mut new, _existing) = waiting_for_approval(&home).await;

    home.sessions.end_all();

    assert_eq!(new.failed().await, QrLoginFailure::OtherDeviceCancelled);
    assert_eq!(new.ended().await, None);
}

/// The new device asking for the check code of a stranger who scanned its
/// code and speaks the protocol by hand.
async fn new_device_asking_a_stranger(home: &Home) -> (Device<Arrived>, SecureChannel, String) {
    let mut new = home.new_device_showing();
    let code = new.showed_code().await;
    let scanned = Scanned::read(&code).unwrap_or_else(|error| panic!("{error}"));
    let (stranger, check_code) = match SecureChannel::join(&scanned).await {
        Ok(joined) => joined,
        Err(error) => panic!("{error}"),
    };
    new.reached(QrLoginStep::EnteringCheckCode).await;
    (new, stranger, check_code)
}

async fn the_other_device_giving_up_ends_the_wait_for_the_check_code(kind: RendezvousKind) {
    let home = Home::with(kind).await;
    let (mut new, mut stranger, _) = new_device_asking_a_stranger(&home).await;

    said(
        &mut stranger,
        Message::Failure(FailureReason::UserCancelled),
    )
    .await;

    assert_eq!(new.failed().await, QrLoginFailure::OtherDeviceCancelled);
    assert_eq!(new.ended().await, None);
    assert_eq!(home.sessions.open(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_that_gave_up_ends_the_wait_for_the_check_code_of_a_2024_session() {
    the_other_device_giving_up_ends_the_wait_for_the_check_code(Etag).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_that_gave_up_ends_the_wait_for_the_check_code_of_an_msc4388_session() {
    the_other_device_giving_up_ends_the_wait_for_the_check_code(Sequenced).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_session_the_other_device_ended_ends_the_wait_for_the_check_code() {
    let home = Home::with(Sequenced).await;
    let (mut new, _stranger, _) = new_device_asking_a_stranger(&home).await;

    home.sessions.end_all();

    assert_eq!(new.failed().await, QrLoginFailure::OtherDeviceCancelled);
    assert_eq!(new.ended().await, None);
}

async fn a_check_code_nobody_entered_in_time_ends_the_attempt(kind: RendezvousKind) {
    let sessions = FakeRendezvous::default().living_for(Duration::from_secs(1));
    let home = Home::serving(sessions, FakeDeviceGrant::of(ALICE), kind == Etag).await;
    let mut existing = home.existing_device(GrantStart::Showing);
    let code = existing.showed_code().await;
    let _new = new_device(LoginStart::Scanned(code));
    existing.reached(QrLoginStep::EnteringCheckCode).await;

    assert_eq!(existing.failed().await, QrLoginFailure::Expired);
    assert_eq!(existing.ended().await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_check_code_nobody_entered_before_a_2024_session_ran_out_ends_the_attempt() {
    a_check_code_nobody_entered_in_time_ends_the_attempt(Etag).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_check_code_nobody_entered_before_an_msc4388_session_ran_out_ends_the_attempt() {
    a_check_code_nobody_entered_in_time_ends_the_attempt(Sequenced).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_came_before_the_check_code_is_dealt_with_once_it_is_entered() {
    let home = Home::with(Sequenced).await;
    let (mut new, mut stranger, check_code) = new_device_asking_a_stranger(&home).await;
    let protocols = Message::Protocols {
        homeserver: home.url.clone(),
        offers_device_grant: true,
    };
    said(&mut stranger, protocols).await;
    home.sessions.until_taken().await;
    assert_eq!(new.steps().last(), Some(&QrLoginStep::EnteringCheckCode));
    assert_eq!(home.grants.device_id(), None);

    new.enters_check_code(&check_code).await;

    assert!(matches!(heard(&mut stranger).await, Message::Protocol(_)));
    assert!(home.grants.device_id().is_some());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_came_before_the_check_code_is_not_believed_without_it() {
    let home = Home::with(Etag).await;
    let (mut new, mut stranger, check_code) = new_device_asking_a_stranger(&home).await;
    let elsewhere = Message::Protocols {
        homeserver: "https://elsewhere.example".to_owned(),
        offers_device_grant: false,
    };
    said(&mut stranger, elsewhere).await;
    home.sessions.until_taken().await;

    let mistyped = if check_code == "11" { "12" } else { "11" };
    new.enters_check_code(mistyped).await;

    assert_eq!(new.failed().await, QrLoginFailure::WrongCheckCode);
    assert_eq!(new.ended().await, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_that_gave_up_after_it_said_something_ends_the_wait_for_the_check_code() {
    let home = Home::with(Etag).await;
    let (mut new, mut stranger, _) = new_device_asking_a_stranger(&home).await;
    said(&mut stranger, Message::ProtocolAccepted).await;
    home.sessions.until_taken().await;

    said(
        &mut stranger,
        Message::Failure(FailureReason::UserCancelled),
    )
    .await;

    assert_eq!(new.failed().await, QrLoginFailure::OtherDeviceCancelled);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_code_that_ran_out_before_the_other_device_took_it_ends_the_attempt() {
    let grants = FakeDeviceGrant::of(ALICE).with_codes_lasting(1);
    let home = Home::serving(FakeRendezvous::default(), grants, false).await;
    let (mut new, mut stranger) = new_device_with_a_stranger(&home, Sequenced).await;
    let protocols = Message::Protocols {
        homeserver: home.url.clone(),
        offers_device_grant: true,
    };
    said(&mut stranger, protocols).await;
    assert!(matches!(heard(&mut stranger).await, Message::Protocol(_)));

    assert_eq!(new.failed().await, QrLoginFailure::Expired);
    assert!(matches!(
        heard(&mut stranger).await,
        Message::Failure(FailureReason::AuthorizationExpired)
    ));
    assert_eq!(home.grants.asked_for_tokens(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_login_whose_secrets_never_came_is_kept() {
    let home = Home::with(Etag).await;
    let (mut new, mut stranger) = new_device_with_a_stranger(&home, Etag).await;
    assert!(matches!(heard(&mut stranger).await, Message::Protocol(_)));
    said(&mut stranger, Message::ProtocolAccepted).await;
    home.grants.until_asked().await;
    home.grants.approve();
    assert!(matches!(heard(&mut stranger).await, Message::Success));

    said(
        &mut stranger,
        Message::Failure(FailureReason::DeviceNotFound),
    )
    .await;

    new.reached(QrLoginStep::Done).await;
    assert_eq!(new.ended().await, Some(None));
    assert!(!home.grants.revoked());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_without_the_secrets_lets_nobody_in() {
    let home = Home::with(Etag).await;
    let mut existing = home.existing_device_holding(None, GrantStart::Showing);

    assert_eq!(existing.failed().await, QrLoginFailure::NotVerified);
    assert_eq!(home.sessions.open(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_homeserver_without_sessions_shows_no_code() {
    let sessions = FakeRendezvous::default().without_sequenced();
    let home = Home::serving(sessions, FakeDeviceGrant::of(ALICE), false).await;

    let mut new = home.new_device_showing();
    assert_eq!(new.failed().await, QrLoginFailure::Unsupported);
    let mut existing = home.existing_device(GrantStart::Showing);
    assert_eq!(existing.failed().await, QrLoginFailure::Unsupported);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_authorization_server_without_device_codes_lets_nobody_in() {
    let grants = FakeDeviceGrant::of(ALICE).without_device_codes();
    let home = Home::serving(FakeRendezvous::default(), grants, true).await;

    let mut existing = home.existing_device(GrantStart::Showing);

    assert_eq!(existing.failed().await, QrLoginFailure::Unsupported);
    assert_eq!(home.sessions.open(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_code_of_a_device_in_the_same_role_is_the_wrong_kind() {
    let home = Home::with(Etag).await;
    let of_a_new_device = home.new_device_showing().showed_code().await;
    let mut new = new_device(LoginStart::Scanned(of_a_new_device));
    assert_eq!(new.failed().await, QrLoginFailure::WrongKindOfCode);

    let (_stranger, of_an_existing_device) = home.stranger_showing(Etag).await;
    let mut existing = home.existing_device(GrantStart::Scanned(of_an_existing_device));
    assert_eq!(existing.failed().await, QrLoginFailure::WrongKindOfCode);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_code_for_something_else_is_told_as_no_login_code() {
    let mut new = new_device(LoginStart::Scanned(b"https://example.org/".to_vec()));
    assert_eq!(new.failed().await, QrLoginFailure::NotALoginCode);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_attempt_whose_app_went_away_ends_as_cancelled() {
    let home = Home::with(Etag).await;
    let mut new = home.new_device_showing();
    let code = new.showed_code().await;
    let scanned = Scanned::read(&code).unwrap_or_else(|error| panic!("{error}"));
    let Ok((mut stranger, _)) = SecureChannel::join(&scanned).await else {
        panic!("no channel");
    };
    new.reached(QrLoginStep::EnteringCheckCode).await;
    let Device {
        mut shown,
        inputs,
        ended,
    } = new;

    drop(inputs);

    assert_eq!(ended.await.ok().flatten(), None);
    let failed = shown.borrow_and_update().last().cloned();
    assert_eq!(
        failed.and_then(|failed| failed.failure),
        Some(QrLoginFailure::Cancelled)
    );
    // The channel never opened on that side, so it had no way of saying so.
    assert!(stranger.receive().await.is_err());
    assert_eq!(home.sessions.open(), 0);
}
