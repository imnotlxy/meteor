//! Resetting the identity against a homeserver that asks for authentication
//! the way each test scripts it.

use super::{
    security::Security,
    security_tests::{Account, current_backup, keys_of_own_user_queried},
    test_server::{ALICE, TestServer},
};
use meteor_dto::{ErrorCode, HubError, IdentityResetStep};
use meteor_net::testing::{HeldAnswers, Route};
use serde_json::{Value, json};
use std::sync::Arc;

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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
async fn cancelling_does_not_wait_for_a_hanging_request() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let (wait, _held) = hanging_approval(&server, &account, oauth_challenge()).await;

    account.security.cancel_identity_reset();

    assert_eq!(step(finished(wait).await), IdentityResetStep::Cancelled);
}

#[tokio::test]
async fn returning_from_the_browser_replaces_a_hanging_request() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let (wait, held) = hanging_approval(&server, &account, oauth_challenge()).await;

    account.security.retry_identity_reset_approval();

    held.until_hung_up().await;
    assert_eq!(step(finished(wait).await), IdentityResetStep::Done);
}

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
async fn an_ended_account_abandons_the_wait_for_the_approval() {
    let server = TestServer::start().await;
    let account = alice(&server).await;
    let (wait, _held) = hanging_approval(&server, &account, oauth_challenge()).await;

    account.tasks.end().await;

    assert_eq!(step(finished(wait).await), IdentityResetStep::Cancelled);
}
