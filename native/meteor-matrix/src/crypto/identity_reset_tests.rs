//! Resetting the identity against a homeserver that asks for authentication
//! the way each test scripts it.

use super::{
    Holder,
    driver::CryptoError,
    identity_reset::IDENTITY_MADE,
    kept_identities::{NOTHING_TO_SETTLE, keep_new_identity, keeps},
    pause,
    security::{QUEUED_BEHIND_A_CHANGE, Security},
    security_error::SecurityError,
    security_tests::{Account, current_backup, keys_of_own_user_queried},
    test_server::{ALICE, TestDevice, TestServer},
};
use meteor_dto::{ErrorCode, HubError, IdentityResetStep, OwnDeviceVerificationStatusData};
use meteor_net::testing::{HeldAnswers, LateRequests, Route};
use serde_json::{Value, json};
use std::{fmt::Debug, sync::Arc};
use tokio::task::JoinHandle;

const SIGNING_KEYS: &str = "/keys/device_signing/upload";
const ASK_FOR_PASSWORD: IdentityResetStep = IdentityResetStep::PasswordRequired {
    password_rejected: false,
};

fn challenge(body: Value) -> Route {
    Route::with_status("401 Unauthorized", body)
}

fn password_challenge() -> Route {
    challenge(json!({
        "flows": [{ "stages": ["m.login.password"] }],
        "params": {},
        "session": "uiaa-session",
    }))
}

fn rejected_password() -> Route {
    challenge(json!({
        "flows": [{ "stages": ["m.login.password"] }],
        "params": {},
        "session": "uiaa-session",
        "completed": [],
        "errcode": "M_FORBIDDEN",
        "error": "Invalid password",
    }))
}

fn oauth_challenge() -> Route {
    challenge(json!({
        "flows": [{ "stages": ["m.oauth"] }],
        "params": { "m.oauth": { "url": "https://auth.localhost/approve" } },
        "session": "oauth-session",
    }))
}

/// Ends the connection in the middle of the answer.
fn cut_off_answer() -> Route {
    Route::ok(json!({})).with_header("Content-Length", "100000")
}

fn answer_next(server: &TestServer, route: Route) {
    server.state().failures.push((SIGNING_KEYS, route));
}

fn uploads(server: &TestServer) -> Vec<Value> {
    server.requests.json_bodies(SIGNING_KEYS)
}

fn master_keys(server: &TestServer) -> Vec<Value> {
    uploads(server)
        .into_iter()
        .map(|upload| upload["master_key"].clone())
        .collect()
}

fn step(result: Result<IdentityResetStep, HubError>) -> IdentityResetStep {
    match result {
        Ok(step) => step,
        Err(error) => panic!("the reset failed: {error:?}"),
    }
}

fn error_code(result: Result<IdentityResetStep, HubError>) -> ErrorCode {
    match result {
        Ok(step) => panic!("the reset went on to {step:?}"),
        Err(error) => error.code,
    }
}

async fn alice(server: &TestServer) -> Account {
    Account::new(server, ALICE, "ALICE").await
}

fn waiting_for_approval(
    security: &Arc<Security>,
) -> tokio::task::JoinHandle<Result<IdentityResetStep, HubError>> {
    let security = security.clone();
    tokio::spawn(async move { security.await_identity_reset_approval().await })
}

async fn finished(
    wait: tokio::task::JoinHandle<Result<IdentityResetStep, HubError>>,
) -> Result<IdentityResetStep, HubError> {
    match wait.await {
        Ok(result) => result,
        Err(error) => panic!("the wait panicked: {error}"),
    }
}

/// Starts a reset that needs an approval, and a wait for it whose first
/// attempt the server answers only when told to.
async fn hanging_approval(
    server: &TestServer,
    account: &Account,
    answer: Route,
) -> (
    tokio::task::JoinHandle<Result<IdentityResetStep, HubError>>,
    HeldAnswers,
) {
    answer_next(server, oauth_challenge());
    assert!(matches!(
        step(account.security.start_identity_reset().await),
        IdentityResetStep::OAuthApprovalRequired { .. }
    ));
    let held = HeldAnswers::default();
    answer_next(server, answer.held_by(&held));
    let wait = waiting_for_approval(&account.security);
    held.until_arrived().await;
    (wait, held)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reset_the_homeserver_needs_no_authentication_for_finishes_at_once() {
    let server = TestServer::start().await;
    let account = alice(&server).await;

    let result = account.security.start_identity_reset().await;

    assert_eq!(step(result), IdentityResetStep::Done);
    let keys = master_keys(&server);
    assert_eq!(keys.len(), 2);
    assert_ne!(keys[0], keys[1]);
    assert!(account.is_complete().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_backup_is_deleted_and_new_cross_signing_keys_replace_the_old_ones() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    server.state().backup = Some(current_backup());

    let result = account.security.start_identity_reset().await;

    assert_eq!(step(result), IdentityResetStep::Done);
    assert!(server.state().backup.is_none());
    assert_eq!(server.requests.count("DELETE"), 1);
    assert!(server.requests.has("m.secret_storage.default_key"));
    assert_eq!(master_keys(&server).len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rejected_password_can_be_entered_again() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, password_challenge());
    assert_eq!(
        step(account.security.start_identity_reset().await),
        ASK_FOR_PASSWORD
    );

    answer_next(&server, rejected_password());
    let wrong = account
        .security
        .submit_identity_reset_password("wrong".to_owned())
        .await;
    assert_eq!(
        step(wrong),
        IdentityResetStep::PasswordRequired {
            password_rejected: true,
        }
    );

    let right = account
        .security
        .submit_identity_reset_password("right".to_owned())
        .await;
    assert_eq!(step(right), IdentityResetStep::Done);
    let sent = uploads(&server);
    let last = &sent[sent.len() - 1]["auth"];
    assert_eq!(last["password"], "right");
    assert_eq!(last["session"], "uiaa-session");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cancelled_password_prompt_leaves_nothing_to_submit() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, password_challenge());
    step(account.security.start_identity_reset().await);

    account.security.cancel_identity_reset();

    let result = account
        .security
        .submit_identity_reset_password("secret".to_owned())
        .await;
    assert_eq!(error_code(result), ErrorCode::NotFound);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_homeserver_asking_for_more_than_a_password_is_not_supported() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(
        &server,
        challenge(json!({
            "flows": [{ "stages": ["m.login.password", "m.login.email.identity"] }],
            "params": {},
            "session": "uiaa-session",
        })),
    );

    let result = account.security.start_identity_reset().await;

    assert_eq!(error_code(result), ErrorCode::Unsupported);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_lost_at_the_password_prompt_are_replaced_before_the_password_is_sent() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, password_challenge());
    step(account.security.start_identity_reset().await);
    keys_of_own_user_queried(&account).await;
    assert!(!account.is_complete().await);

    answer_next(&server, password_challenge());
    let result = account
        .security
        .submit_identity_reset_password("secret".to_owned())
        .await;

    assert_eq!(step(result), IdentityResetStep::Done);
    let sent = uploads(&server);
    let with_password: Vec<_> = sent
        .iter()
        .filter(|upload| upload.get("auth").is_some())
        .collect();
    assert_eq!(with_password.len(), 1);
    assert_ne!(with_password[0]["master_key"], sent[1]["master_key"]);
    assert!(account.is_complete().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_lost_by_the_time_the_upload_is_approved_start_the_reset_over() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, password_challenge());
    step(account.security.start_identity_reset().await);

    let held = HeldAnswers::default();
    answer_next(&server, Route::ok(json!({})).held_by(&held));
    let security = account.security.clone();
    let submitted = tokio::spawn(async move {
        security
            .submit_identity_reset_password("secret".to_owned())
            .await
    });
    held.until_arrived().await;
    keys_of_own_user_queried(&account).await;
    held.release();

    assert_eq!(step(finished(submitted).await), IdentityResetStep::Done);
    let keys = master_keys(&server);
    assert_eq!(keys.len(), 4);
    assert_ne!(keys[2], keys[3]);
    assert!(account.is_complete().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_approval_in_the_browser_completes_the_challenged_session() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, oauth_challenge());
    assert_eq!(
        step(account.security.start_identity_reset().await),
        IdentityResetStep::OAuthApprovalRequired {
            approval_url: "https://auth.localhost/approve".to_owned(),
        }
    );
    answer_next(&server, oauth_challenge());

    let result = account.security.await_identity_reset_approval().await;

    assert_eq!(step(result), IdentityResetStep::Done);
    let sent = uploads(&server);
    assert_eq!(sent.len(), 4);
    assert_eq!(sent[3]["auth"]["session"], "oauth-session");
    assert_eq!(sent[1]["master_key"], sent[3]["master_key"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_password_reset_has_no_approval_to_wait_for_and_the_other_way_around() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, password_challenge());
    step(account.security.start_identity_reset().await);
    let result = account.security.await_identity_reset_approval().await;
    assert_eq!(error_code(result), ErrorCode::Invalid);

    answer_next(&server, oauth_challenge());
    step(account.security.start_identity_reset().await);
    let result = account
        .security
        .submit_identity_reset_password("secret".to_owned())
        .await;
    assert_eq!(error_code(result), ErrorCode::Invalid);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_does_not_wait_for_a_hanging_request() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let (wait, _held) = hanging_approval(&server, &account, oauth_challenge()).await;

    account.security.cancel_identity_reset();

    assert_eq!(step(finished(wait).await), IdentityResetStep::Cancelled);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn returning_from_the_browser_replaces_a_hanging_request() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let (wait, held) = hanging_approval(&server, &account, oauth_challenge()).await;

    account.security.retry_identity_reset_approval();

    held.until_hung_up().await;
    assert_eq!(step(finished(wait).await), IdentityResetStep::Done);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_dropped_connection_waits_for_the_user_instead_of_failing() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, oauth_challenge());
    step(account.security.start_identity_reset().await);
    answer_next(&server, cut_off_answer());

    let wait = waiting_for_approval(&account.security);
    account.security.until_approval_wait_idle().await;
    assert!(!wait.is_finished());
    let sent_before = uploads(&server).len();

    account.security.retry_identity_reset_approval();

    assert_eq!(step(finished(wait).await), IdentityResetStep::Done);
    assert_eq!(uploads(&server).len(), sent_before + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_an_attempt_without_an_answer_keeps_waiting() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, oauth_challenge());
    step(account.security.start_identity_reset().await);
    answer_next(
        &server,
        Route::with_status(
            "403 Forbidden",
            json!({ "errcode": "M_FORBIDDEN", "error": "Refused" }),
        ),
    );

    let result = account.security.await_identity_reset_approval().await;

    assert!(result.is_err(), "{result:?}");
    let again = account.security.await_identity_reset_approval().await;
    assert_eq!(error_code(again), ErrorCode::NotFound);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_lost_while_waiting_for_the_approval_start_the_reset_over() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let (wait, _held) = hanging_approval(&server, &account, oauth_challenge()).await;

    keys_of_own_user_queried(&account).await;

    assert_eq!(step(finished(wait).await), IdentityResetStep::Done);
    let keys = master_keys(&server);
    assert_ne!(keys[1], keys[keys.len() - 1]);
    assert!(account.is_complete().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_ended_account_abandons_the_wait_for_the_approval() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let (wait, _held) = hanging_approval(&server, &account, oauth_challenge()).await;

    account.tasks.end().await;

    assert_eq!(step(finished(wait).await), IdentityResetStep::Cancelled);
}

const SIGNATURES: &str = "/keys/signatures/upload";
const LAST_SECRET_READ: &str = "m.cross_signing.user_signing";

/// Returns once `waiting` stands in line behind the change in flight.
async fn queues<T: Debug>(queued: &pause::Pause, waiting: &mut JoinHandle<T>) {
    tokio::select! {
        () = queued.until_arrived() => queued.release(),
        result = waiting => panic!("this went ahead of the change in flight: {result:?}"),
    }
}

fn starting_a_reset(security: &Arc<Security>) -> JoinHandle<Result<IdentityResetStep, HubError>> {
    let security = security.clone();
    tokio::spawn(async move { security.start_identity_reset().await })
}

fn submitting(
    security: &Arc<Security>,
    password: &str,
) -> JoinHandle<Result<IdentityResetStep, HubError>> {
    let security = security.clone();
    let password = password.to_owned();
    tokio::spawn(async move { security.submit_identity_reset_password(password).await })
}

fn recovering(security: &Arc<Security>, key: &str) -> JoinHandle<Result<(), SecurityError>> {
    let security = security.clone();
    let key = key.to_owned();
    tokio::spawn(async move { security.recover(&key).await })
}

async fn joined<T>(task: JoinHandle<T>) -> T {
    match task.await {
        Ok(result) => result,
        Err(error) => panic!("the task panicked: {error}"),
    }
}

async fn recovery_key(account: &Account) -> String {
    match account.security.enable_recovery().await {
        Ok(key) => key,
        Err(error) => panic!("recovery was not enabled: {error:?}"),
    }
}

/// Whether the private keys on the device are those of the identity the
/// homeserver has: a key query drops any other ones.
async fn holds_the_identity_on_the_server(account: &Account) -> bool {
    keys_of_own_user_queried(account).await;
    account.is_complete().await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reset_waits_for_the_answer_to_the_password_of_the_one_before() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    server.state().requires_auth_for_signing_keys = true;
    assert_eq!(
        step(account.security.start_identity_reset().await),
        ASK_FOR_PASSWORD
    );
    let late = server.requests.take_in_late("first-password");
    let first = submitting(&account.security, "first-password");
    late.until_arrived().await;

    let queued = pause::arm(QUEUED_BEHIND_A_CHANGE);
    let mut second = starting_a_reset(&account.security);
    queues(&queued, &mut second).await;
    late.release();

    assert_eq!(step(joined(first).await), IdentityResetStep::Done);
    assert_eq!(step(joined(second).await), ASK_FOR_PASSWORD);
    let submitted = account
        .security
        .submit_identity_reset_password("second-password".to_owned())
        .await;
    assert_eq!(step(submitted), IdentityResetStep::Done);
    let sent = uploads(&server);
    let passwords: Vec<_> = sent
        .iter()
        .filter_map(|upload| upload["auth"]["password"].as_str())
        .collect();
    assert_eq!(passwords, ["first-password", "second-password"]);
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_password_on_its_way_finishes_a_reset_cancelled_meanwhile() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    server.state().requires_auth_for_signing_keys = true;
    step(account.security.start_identity_reset().await);
    let signatures_before = server.requests.count(SIGNATURES);
    let held = server.requests.hold(SIGNING_KEYS);
    let submitted = submitting(&account.security, "secret");
    held.until_arrived().await;

    account.security.cancel_identity_reset();
    held.release();

    assert_eq!(step(joined(submitted).await), IdentityResetStep::Done);
    assert_eq!(server.requests.count(SIGNATURES), signatures_before + 1);
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reset_waits_for_a_recovery_in_flight() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let key = recovery_key(&account).await;
    let held = server.requests.hold(LAST_SECRET_READ);
    let recovery = recovering(&account.security, &key);
    held.until_arrived().await;

    let queued = pause::arm(QUEUED_BEHIND_A_CHANGE);
    let mut reset = starting_a_reset(&account.security);
    queues(&queued, &mut reset).await;
    held.release();

    let recovered = joined(recovery).await;
    assert!(recovered.is_ok(), "{recovered:?}");
    assert_eq!(step(joined(reset).await), IdentityResetStep::Done);
    assert_eq!(
        account.security.recovery_state(),
        super::recovery::RecoveryState::Disabled
    );
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reset_waits_for_a_new_recovery_key_in_flight() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    recovery_key(&account).await;
    let held = server.requests.hold(LAST_SECRET_READ);
    let security = account.security.clone();
    let rekeying = tokio::spawn(async move { security.reset_recovery_key().await });
    held.until_arrived().await;

    let queued = pause::arm(QUEUED_BEHIND_A_CHANGE);
    let mut reset = starting_a_reset(&account.security);
    queues(&queued, &mut reset).await;
    held.release();

    let rekeyed = joined(rekeying).await;
    assert!(rekeyed.is_ok(), "{rekeyed:?}");
    assert_eq!(step(joined(reset).await), IdentityResetStep::Done);
    assert_eq!(
        account.security.recovery_state(),
        super::recovery::RecoveryState::Disabled
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn enabling_recovery_waits_for_a_reset_in_flight() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let held = server.requests.hold(SIGNING_KEYS);
    let reset = starting_a_reset(&account.security);
    held.until_arrived().await;

    let queued = pause::arm(QUEUED_BEHIND_A_CHANGE);
    let security = account.security.clone();
    let mut enabling = tokio::spawn(async move { security.enable_recovery().await });
    queues(&queued, &mut enabling).await;
    held.release();

    assert_eq!(step(joined(reset).await), IdentityResetStep::Done);
    let key = match joined(enabling).await {
        Ok(key) => key,
        Err(error) => panic!("recovery was not enabled: {error:?}"),
    };
    let recovered = account.security.recover(&key).await;
    assert!(recovered.is_ok(), "{recovered:?}");
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn recovering_waits_for_a_request_for_the_approval() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let key = recovery_key(&account).await;
    let (wait, held) = hanging_approval(&server, &account, Route::ok(json!({}))).await;

    let queued = pause::arm(QUEUED_BEHIND_A_CHANGE);
    let mut recovery = recovering(&account.security, &key);
    queues(&queued, &mut recovery).await;
    held.release();

    assert_eq!(step(finished(wait).await), IdentityResetStep::Done);
    let recovered = joined(recovery).await;
    assert!(
        matches!(recovered, Err(SecurityError::MissingKeyInfo)),
        "{recovered:?}"
    );
    assert!(account.is_complete().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn starting_over_waits_for_recovery_being_enabled() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, oauth_challenge());
    step(account.security.start_identity_reset().await);
    answer_next(&server, cut_off_answer());
    let mut wait = waiting_for_approval(&account.security);
    account.security.until_approval_wait_idle().await;
    let held = server.requests.hold(LAST_SECRET_READ);
    let security = account.security.clone();
    let enabling = tokio::spawn(async move { security.enable_recovery().await });
    held.until_arrived().await;

    let queued = pause::arm(QUEUED_BEHIND_A_CHANGE);
    keys_of_own_user_queried(&account).await;
    queues(&queued, &mut wait).await;
    held.release();

    let enabled = joined(enabling).await;
    assert!(enabled.is_ok(), "{enabled:?}");
    assert_eq!(step(finished(wait).await), IdentityResetStep::Done);
    assert_eq!(
        account.security.recovery_state(),
        super::recovery::RecoveryState::Disabled
    );
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_keys_of_another_identity_do_not_pass_for_those_of_the_new_one() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let key = recovery_key(&account).await;
    let (secret_storage, backup) = {
        let state = server.state();
        (state.account_data.clone(), state.backup.clone())
    };
    server.state().requires_auth_for_signing_keys = true;
    step(account.security.start_identity_reset().await);
    let new_identity = master_keys(&server).pop();

    // Another device turns recovery on again with the identity that is
    // still the account's one, and this one recovers from it.
    {
        let mut state = server.state();
        state.account_data = secret_storage;
        state.backup = backup;
    }
    let recovered = account.security.recover(&key).await;
    assert!(recovered.is_ok(), "{recovered:?}");
    assert!(account.is_complete().await);

    let submitted = account
        .security
        .submit_identity_reset_password("secret".to_owned())
        .await;

    assert_eq!(step(submitted), IdentityResetStep::Done);
    let authenticated: Vec<_> = uploads(&server)
        .into_iter()
        .filter(|upload| upload.get("auth").is_some())
        .map(|upload| upload["master_key"].clone())
        .collect();
    assert_eq!(authenticated.len(), 1);
    assert_ne!(Some(&authenticated[0]), new_identity.as_ref());
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_lost_while_an_upload_without_authentication_is_on_its_way_are_replaced() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let held = HeldAnswers::default();
    answer_next(&server, Route::ok(json!({})).held_by(&held));
    let reset = starting_a_reset(&account.security);
    held.until_arrived().await;

    keys_of_own_user_queried(&account).await;
    held.release();

    assert_eq!(step(joined(reset).await), IdentityResetStep::Done);
    let keys = master_keys(&server);
    assert_eq!(keys.len(), 3);
    assert_ne!(keys[1], keys[2]);
    assert!(holds_the_identity_on_the_server(&account).await);
}

/// Starts a reset that needs an approval, and a wait for it whose first
/// attempt the server gets to only when told to.
async fn approval_on_its_way(
    server: &TestServer,
    account: &Account,
) -> (
    JoinHandle<Result<IdentityResetStep, HubError>>,
    LateRequests,
) {
    answer_next(server, oauth_challenge());
    assert!(matches!(
        step(account.security.start_identity_reset().await),
        IdentityResetStep::OAuthApprovalRequired { .. }
    ));
    let late = server.requests.take_in_late(SIGNING_KEYS);
    let wait = waiting_for_approval(&account.security);
    late.until_arrived().await;
    (wait, late)
}

/// Starts another reset that needs an approval while the server still has
/// not got to the upload of the one before.
async fn next_reset_started(server: &TestServer, account: &Account) {
    server.requests.take_in_late(SIGNING_KEYS).release();
    answer_next(server, oauth_challenge());
    assert!(matches!(
        step(account.security.start_identity_reset().await),
        IdentityResetStep::OAuthApprovalRequired { .. }
    ));
}

/// Asks the homeserver the way the account does while it runs, which is
/// what tells [`Security`] of the identity the homeserver has.
async fn own_identity_asked_for(account: &Account) {
    let machine = account.device.driver.machine();
    let own_user = machine.user_id().to_owned();
    drop(machine);
    let queried = account
        .security
        .outgoing()
        .query_users([&*own_user].into_iter())
        .await;
    assert!(queried.is_ok(), "{queried:?}");
}

async fn settled(account: &Account) {
    let settled = account.security.settle_kept_identities().await;
    assert!(settled.is_ok(), "{settled:?}");
}

async fn signed_by_own_identity(account: &Account) -> bool {
    matches!(
        account.security.own_device_status().await,
        OwnDeviceVerificationStatusData::Verified
    )
}

fn master_key_on(server: &TestServer) -> Value {
    server.state().master_key_of(ALICE)
}

async fn kept(account: &Account) -> usize {
    super::kept_identities::kept_identities(&account.device.driver.machine()).await
}

/// Another device of the account replaces its identity.
async fn identity_replaced_elsewhere(server: &TestServer) {
    let elsewhere = Account::new(server, ALICE, "ELSEWHERE").await;
    server.requests.take_in_late(SIGNING_KEYS).release();
    assert_eq!(
        step(elsewhere.security.start_identity_reset().await),
        IdentityResetStep::Done
    );
}

/// A reset whose request for the approval the server has not got to when
/// the user gives up on it.
async fn reset_given_up_with_a_request_on_its_way(
    server: &TestServer,
    account: &Account,
) -> LateRequests {
    let (wait, late) = approval_on_its_way(server, account).await;
    account.security.cancel_identity_reset();
    assert_eq!(step(finished(wait).await), IdentityResetStep::Cancelled);
    late
}

async fn taken_in(late: &LateRequests) {
    late.release();
    late.until_taken_in().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_the_homeserver_took_after_the_next_reset_began_is_taken_up_again() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    next_reset_started(&server, &account).await;
    own_identity_asked_for(&account).await;
    settled(&account).await;
    assert_eq!(kept(&account).await, 2);

    taken_in(&late).await;
    own_identity_asked_for(&account).await;
    assert!(!account.is_complete().await);
    settled(&account).await;

    let sent = master_keys(&server);
    assert_eq!(master_key_on(&server), sent[1]["keys"]);
    assert!(signed_by_own_identity(&account).await);
    assert!(holds_the_identity_on_the_server(&account).await);
    assert_eq!(kept(&account).await, 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_is_taken_up_over_the_one_a_reset_made_since_the_homeserver_told_of_it() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    taken_in(&late).await;
    own_identity_asked_for(&account).await;
    next_reset_started(&server, &account).await;

    settled(&account).await;

    assert!(signed_by_own_identity(&account).await);
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reset_goes_on_after_an_earlier_identity_was_taken_up() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    next_reset_started(&server, &account).await;
    taken_in(&late).await;
    own_identity_asked_for(&account).await;
    settled(&account).await;

    let wait = waiting_for_approval(&account.security);

    assert_eq!(step(finished(wait).await), IdentityResetStep::Done);
    own_identity_asked_for(&account).await;
    settled(&account).await;
    let sent = master_keys(&server);
    assert_eq!(
        Some(&master_key_on(&server)),
        sent.last().map(|key| &key["keys"])
    );
    assert!(signed_by_own_identity(&account).await);
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_the_homeserver_took_after_a_later_one_is_taken_up_again() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    server.requests.take_in_late(SIGNING_KEYS).release();
    assert_eq!(
        step(account.security.start_identity_reset().await),
        IdentityResetStep::Done
    );
    own_identity_asked_for(&account).await;
    settled(&account).await;
    assert!(holds_the_identity_on_the_server(&account).await);

    taken_in(&late).await;
    own_identity_asked_for(&account).await;
    settled(&account).await;

    let sent = master_keys(&server);
    assert_eq!(master_key_on(&server), sent[1]["keys"]);
    assert!(signed_by_own_identity(&account).await);
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_the_homeserver_took_after_one_from_elsewhere_is_taken_up_again() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    identity_replaced_elsewhere(&server).await;
    own_identity_asked_for(&account).await;
    settled(&account).await;
    assert!(!account.is_complete().await);
    assert_eq!(kept(&account).await, 1);

    taken_in(&late).await;
    own_identity_asked_for(&account).await;
    settled(&account).await;

    let sent = master_keys(&server);
    assert_eq!(master_key_on(&server), sent[1]["keys"]);
    assert!(signed_by_own_identity(&account).await);
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_replaced_elsewhere_while_it_is_taken_up_is_left_alone() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    next_reset_started(&server, &account).await;
    account.security.cancel_identity_reset();
    taken_in(&late).await;
    own_identity_asked_for(&account).await;
    identity_replaced_elsewhere(&server).await;
    let mut status = account.security.status_changes();
    status.borrow_and_update();

    settled(&account).await;

    assert!(!account.is_complete().await);
    assert!(!signed_by_own_identity(&account).await);
    assert!(matches!(status.has_changed(), Ok(false)));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_stays_kept_while_the_homeserver_has_the_one_it_was_to_replace() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;

    own_identity_asked_for(&account).await;
    settled(&account).await;
    assert_eq!(kept(&account).await, 1);

    taken_in(&late).await;
    own_identity_asked_for(&account).await;
    settled(&account).await;
    assert!(signed_by_own_identity(&account).await);
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_running_account_takes_up_a_kept_identity_once_a_key_query_tells_of_it() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    next_reset_started(&server, &account).await;
    account.security.cancel_identity_reset();
    let security = account.security.clone();
    let asked_at_the_start = server.requests.hold("/keys/query");
    let running = tokio::spawn(async move { security.keep_kept_identities_settled().await });
    asked_at_the_start.until_arrived().await;
    asked_at_the_start.release();
    let mut status = account.security.status_changes();
    status.borrow_and_update();

    taken_in(&late).await;
    own_identity_asked_for(&account).await;

    assert!(status.changed().await.is_ok());
    running.abort();
    assert!(signed_by_own_identity(&account).await);
    assert!(holds_the_identity_on_the_server(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_asks_for_its_identity_at_the_start_while_any_is_kept() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    taken_in(&late).await;
    let mut status = account.security.status_changes();
    status.borrow_and_update();

    let security = account.security.clone();
    let running = tokio::spawn(async move { security.keep_kept_identities_settled().await });

    assert!(status.changed().await.is_ok());
    running.abort();
    assert!(signed_by_own_identity(&account).await);
    assert!(holds_the_identity_on_the_server(&account).await);
}

const KEY_QUERY: &str = "/keys/query";
const IDENTITY_UPDATE_WAITS: &str = "crypto.identities.update_waits";

fn asked(server: &TestServer, fragment: &str) -> usize {
    let lines = server.requests.lines();
    lines.iter().filter(|line| line.contains(fragment)).count()
}

fn asking_for_the_own_identity(account: &Account) -> JoinHandle<()> {
    let security = account.security.clone();
    tokio::spawn(async move {
        let own_user = security.driver.machine().user_id().to_owned();
        let queried = security
            .outgoing()
            .query_users([&*own_user].into_iter())
            .await;
        assert!(queried.is_ok(), "{queried:?}");
    })
}

fn keeping_kept_identities_settled(account: &Account) -> JoinHandle<()> {
    let security = account.security.clone();
    tokio::spawn(async move { security.keep_kept_identities_settled().await })
}

async fn keeps_the_identity_last_uploaded(server: &TestServer, account: &Account) -> bool {
    let sent = master_keys(server);
    let master_key = sent
        .last()
        .and_then(|key| key["keys"].as_object())
        .and_then(|keys| keys.values().next())
        .and_then(Value::as_str);
    match master_key {
        Some(master_key) => keeps(&account.device.driver.machine(), master_key).await,
        None => false,
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_query_answered_while_an_identity_is_made_waits_until_it_is_kept() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    answer_next(&server, oauth_challenge());
    let made = pause::arm(IDENTITY_MADE);
    let update_waits = pause::arm(IDENTITY_UPDATE_WAITS);
    let reset = starting_a_reset(&account.security);
    made.until_arrived().await;

    let mut asking = asking_for_the_own_identity(&account);
    queues(&update_waits, &mut asking).await;
    made.release();
    joined(asking).await;

    assert!(matches!(
        step(joined(reset).await),
        IdentityResetStep::OAuthApprovalRequired { .. }
    ));
    assert!(!account.is_complete().await);
    assert!(keeps_the_identity_last_uploaded(&server, &account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_this_device_does_not_hold_is_neither_kept_nor_uploaded() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let made = pause::arm(IDENTITY_MADE);
    let reset = starting_a_reset(&account.security);
    made.until_arrived().await;

    let replaced = account
        .device
        .driver
        .machine()
        .bootstrap_cross_signing(true)
        .await;
    assert!(replaced.is_ok(), "the identity was not replaced");
    made.release();

    assert_eq!(error_code(joined(reset).await), ErrorCode::Unknown);
    assert_eq!(uploads(&server).len(), 1);
    assert_eq!(kept(&account).await, 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_lease_is_free_while_an_identity_taken_up_with_its_signature_is_asked_for() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    assert_eq!(
        step(account.security.start_identity_reset().await),
        IdentityResetStep::Done
    );
    own_identity_asked_for(&account).await;
    answer_next(&server, oauth_challenge());
    assert!(matches!(
        step(account.security.start_identity_reset().await),
        IdentityResetStep::OAuthApprovalRequired { .. }
    ));
    account.security.cancel_identity_reset();
    own_identity_asked_for(&account).await;
    assert!(!account.is_complete().await);
    let before_the_keys = server.requests.take_in_late(KEY_QUERY);
    let signatures_before = asked(&server, SIGNATURES);

    let security = account.security.clone();
    let settling = tokio::spawn(async move { security.settle_kept_identities().await });
    before_the_keys.until_arrived().await;
    let after_the_keys = server.requests.take_in_late(KEY_QUERY);
    before_the_keys.release();
    after_the_keys.until_arrived().await;

    let dir = &account.device.dir;
    let push = TestDevice::at(dir, &server.url, ALICE, "ALICE", Holder::Push).await;
    let guard = push.driver.guard().await;
    assert!(guard.is_ok());
    drop(guard);
    drop(push);

    after_the_keys.release();
    let settled = joined(settling).await;
    assert!(settled.is_ok(), "{settled:?}");
    assert_eq!(asked(&server, SIGNATURES), signatures_before);
    assert!(signed_by_own_identity(&account).await);
    assert!(holds_the_identity_on_the_server(&account).await);
}

fn refused_signatures() -> Route {
    Route::ok(json!({ "failures": { ALICE: { "ALICE": {
        "errcode": "M_INVALID_SIGNATURE",
        "error": "no",
    }}}}))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_signature_the_homeserver_refuses_fails_taking_up_an_identity() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    taken_in(&late).await;
    own_identity_asked_for(&account).await;
    server
        .state()
        .failures
        .push((SIGNATURES, refused_signatures()));
    let asked_before = asked(&server, KEY_QUERY);

    let settled = account.security.settle_kept_identities().await;

    assert!(matches!(
        settled,
        Err(SecurityError::Crypto(CryptoError::SignaturesRefused(_)))
    ));
    assert_eq!(asked(&server, KEY_QUERY), asked_before);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_signature_is_sent_again_only_after_a_key_query_made_for_something_else() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    taken_in(&late).await;
    for _ in 0..2 {
        server
            .state()
            .failures
            .push((SIGNATURES, refused_signatures()));
    }
    let signatures_before = asked(&server, SIGNATURES);
    let nothing_to_settle = pause::arm(NOTHING_TO_SETTLE);
    let running = keeping_kept_identities_settled(&account);
    nothing_to_settle.until_arrived().await;
    assert_eq!(asked(&server, SIGNATURES), signatures_before + 1);

    let nothing_to_settle_again = pause::arm(NOTHING_TO_SETTLE);
    nothing_to_settle.release();
    own_identity_asked_for(&account).await;
    nothing_to_settle_again.until_arrived().await;

    running.abort();
    assert_eq!(asked(&server, SIGNATURES), signatures_before + 2);
    assert!(!signed_by_own_identity(&account).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_served_without_its_signatures_is_asked_for_once_for_each_key_query() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let late = reset_given_up_with_a_request_on_its_way(&server, &account).await;
    next_reset_started(&server, &account).await;
    account.security.cancel_identity_reset();
    taken_in(&late).await;
    server.state().break_self_signing_key(ALICE);
    let asked_before = asked(&server, KEY_QUERY);
    let signatures_before = asked(&server, SIGNATURES);
    let nothing_to_settle = pause::arm(NOTHING_TO_SETTLE);
    let running = keeping_kept_identities_settled(&account);
    nothing_to_settle.until_arrived().await;
    assert_eq!(asked(&server, KEY_QUERY), asked_before + 2);

    let nothing_to_settle_again = pause::arm(NOTHING_TO_SETTLE);
    nothing_to_settle.release();
    own_identity_asked_for(&account).await;
    nothing_to_settle_again.until_arrived().await;

    running.abort();
    assert_eq!(asked(&server, KEY_QUERY), asked_before + 4);
    assert_eq!(asked(&server, SIGNATURES), signatures_before);
    let settled = account.security.settle_kept_identities().await;
    assert!(settled.is_err(), "{settled:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_identity_is_kept_only_for_an_upload_of_all_three_of_its_keys() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let guard = match account.device.driver.guard_between_syncs().await {
        Ok(guard) => guard,
        Err(error) => panic!("the crypto store is not this device's: {error}"),
    };
    let (Ok(other), Ok(held)) = (
        guard.bootstrap_cross_signing(true).await,
        guard.bootstrap_cross_signing(true).await,
    ) else {
        panic!("the identities were not made");
    };
    let (other, held) = (other.upload_signing_keys_req, held.upload_signing_keys_req);

    let mut with_another_master_key = held.clone();
    with_another_master_key.master_key = other.master_key;
    let mut with_another_self_signing_key = held.clone();
    with_another_self_signing_key.self_signing_key = other.self_signing_key;
    let mut with_another_user_signing_key = held.clone();
    with_another_user_signing_key.user_signing_key = other.user_signing_key;
    let mut without_user_signing_key = held.clone();
    without_user_signing_key.user_signing_key = None;
    for upload in [
        with_another_master_key,
        with_another_self_signing_key,
        with_another_user_signing_key,
        without_user_signing_key,
    ] {
        let kept = keep_new_identity(&guard, &upload).await;
        assert!(matches!(kept, Err(CryptoError::NewIdentityNotHeld)));
    }
    assert_eq!(kept(&account).await, 0);

    let kept_for_its_upload = keep_new_identity(&guard, &held).await;
    assert!(kept_for_its_upload.is_ok(), "{kept_for_its_upload:?}");
    drop(guard);
    assert_eq!(kept(&account).await, 1);
}
