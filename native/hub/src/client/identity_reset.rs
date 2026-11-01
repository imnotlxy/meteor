//! Resetting the account's encryption identity: the key backup and secret
//! storage are deleted and new cross-signing keys are uploaded. The upload
//! usually needs the user to authenticate (a password, or an approval in the
//! browser for OAuth accounts), so the SDK's reset handle is parked here
//! between the commands that drive it.

use std::{
    pin::pin,
    sync::{Arc, Mutex, MutexGuard},
};

use futures_util::StreamExt;
use matrix_sdk::{
    Client, HttpError, RefreshTokenError,
    authentication::oauth::{
        OAuthError,
        error::{HttpClientError, OAuthDiscoveryError, RequestTokenError},
    },
    encryption::{
        CrossSigningResetAuthType,
        recovery::{IdentityResetHandle, RecoveryError},
    },
    ruma::api::{
        client::uiaa::{AuthData, UiaaInfo},
        error::ErrorKind,
    },
};
use once_cell::sync::Lazy;
use tokio::sync::{Notify, watch};

use super::{
    devices::{password_auth, supports_password_auth},
    session::{check_issuing_session, current_client, current_session, issuing_session},
    verification::current_verification_status,
};
use crate::dto::IdentityResetStep;
use crate::error::{ErrorCode, HubError, HubResult};

struct PendingIdentityReset {
    /// The session the reset was started in; no other account may finish it.
    session: u64,
    handle: IdentityResetHandle,
    /// The latest challenge, whose session a password attempt must carry.
    uiaa: Mutex<Option<UiaaInfo>>,
    /// Ends the approval wait's current attempt, either to start the next
    /// one or because the reset was abandoned.
    nudge: Notify,
    /// Whether the approval wait sends nothing until it is nudged; lets tests
    /// see it go idle instead of guessing from elapsed time.
    idle: watch::Sender<bool>,
}

static PENDING_RESET: Lazy<Mutex<Option<Arc<PendingIdentityReset>>>> =
    Lazy::new(|| Mutex::new(None));

fn pending_slot() -> MutexGuard<'static, Option<Arc<PendingIdentityReset>>> {
    PENDING_RESET
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Ends a reset waiting for authentication, as when the session it was
/// started in ends.
pub(super) async fn clear_identity_reset() {
    let pending = pending_slot().take();
    if let Some(pending) = pending {
        abandon(&pending).await;
    }
}

/// For a reset already taken out of the slot.
async fn abandon(pending: &PendingIdentityReset) {
    pending.nudge.notify_one();
    pending.handle.cancel().await;
}

fn session_ended() -> HubError {
    HubError::new(
        ErrorCode::SessionEnded,
        "The identity reset belongs to a session that has ended",
    )
}

/// The reset waiting for authentication in the running command's session.
fn pending_reset() -> HubResult<Arc<PendingIdentityReset>> {
    let slot = pending_slot();
    check_issuing_session()?;
    let pending = slot
        .as_ref()
        .ok_or_else(|| HubError::not_found("No encryption identity reset is in progress"))?;
    if pending.session != current_session() {
        return Err(session_ended());
    }
    Ok(pending.clone())
}

/// Takes `pending` out of the slot unless it was cancelled or replaced in
/// the meantime, which the return value tells.
fn take_if_pending(pending: &Arc<PendingIdentityReset>) -> bool {
    let mut slot = pending_slot();
    if slot
        .as_ref()
        .is_some_and(|current| Arc::ptr_eq(current, pending))
    {
        *slot = None;
        true
    } else {
        false
    }
}

fn is_pending(pending: &Arc<PendingIdentityReset>) -> bool {
    pending_slot()
        .as_ref()
        .is_some_and(|current| Arc::ptr_eq(current, pending))
}

/// Starts over, abandoning any reset still waiting for authentication: a
/// reset that failed halfway may have left the identity inconsistent, and
/// running it again is how that is repaired.
pub async fn start_identity_reset() -> HubResult<IdentityResetStep> {
    let client = current_client().await?;
    let session = issuing_session().unwrap_or_else(current_session);
    clear_identity_reset().await;

    let Some(handle) = client
        .encryption()
        .recovery()
        .reset_identity()
        .await
        .map_err(|error| HubError::sdk("Failed to reset the encryption identity", &error))?
    else {
        return finished().await;
    };

    let (step, uiaa) = match handle.auth_type() {
        CrossSigningResetAuthType::Uiaa(info) if supports_password_auth(info) => (
            IdentityResetStep::PasswordRequired {
                password_rejected: false,
            },
            Some(info.clone()),
        ),
        CrossSigningResetAuthType::Uiaa(_) => {
            handle.cancel().await;
            return Err(HubError::new(
                ErrorCode::Unsupported,
                "The homeserver asks for more than a password to reset the encryption identity",
            ));
        }
        CrossSigningResetAuthType::OAuth(info) => (
            IdentityResetStep::OAuthApprovalRequired {
                approval_url: info.approval_url.to_string(),
            },
            None,
        ),
    };

    let pending = Arc::new(PendingIdentityReset {
        session,
        handle,
        uiaa: Mutex::new(uiaa),
        nudge: Notify::new(),
        idle: watch::Sender::new(false),
    });
    {
        let mut slot = pending_slot();
        // Checked under the slot's lock: a session that ended while the
        // reset ran must not leave its handle where the next account looks.
        if check_issuing_session().is_ok() {
            *slot = Some(pending.clone());
            return Ok(step);
        }
    }
    pending.handle.cancel().await;
    Err(session_ended())
}

/// A reset started over because its keys were lost asks for the password
/// again, which the user has already given.
pub async fn submit_identity_reset_password(password: String) -> HubResult<IdentityResetStep> {
    let client = current_client().await?;
    loop {
        let pending = pending_reset()?;
        let step = if new_keys_kept(&client).await {
            let uiaa = pending
                .uiaa
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .clone()
                .ok_or_else(|| {
                    HubError::invalid("This identity reset is approved in the browser")
                })?;
            let auth = password_auth(&client, &uiaa, password.clone())?;
            match pending.handle.reset(Some(auth)).await {
                Ok(()) => conclude(&pending).await?,
                Err(error) => {
                    return match rejected_password_challenge(&error) {
                        Some(challenge) if is_pending(&pending) => {
                            *pending
                                .uiaa
                                .lock()
                                .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(challenge);
                            Ok(IdentityResetStep::PasswordRequired {
                                password_rejected: true,
                            })
                        }
                        _ => fail(&pending, &error),
                    };
                }
            }
        } else {
            start_over(&pending).await?
        };
        if step
            != (IdentityResetStep::PasswordRequired {
                password_rejected: false,
            })
        {
            return Ok(step);
        }
    }
}

/// Waits until the user approved the reset in the browser, for as long as
/// the reset is pending. The SDK polls for two minutes per attempt, and the
/// next attempt follows at once. An attempt cut off by the connection (as
/// while the app is in the background) leaves the wait idle until
/// [`retry_identity_reset_approval`] starts the next one, so that a device
/// without a network does not keep failing in a loop. A reset whose new keys
/// were lost meanwhile is started over, which may need a new approval.
pub async fn await_identity_reset_approval() -> HubResult<IdentityResetStep> {
    let client = current_client().await?;
    let pending = pending_reset()?;
    let CrossSigningResetAuthType::OAuth(info) = pending.handle.auth_type() else {
        return Err(HubError::invalid("This identity reset needs a password"));
    };
    // The approval completes the challenge's UIA session, which a request
    // only continues by naming it; without it the homeserver may take every
    // poll for a new request and keep asking for an approval.
    let auth = info.session.clone().map(AuthData::fallback_acknowledgement);
    let mut keys_lost = pin!(new_keys_lost(&client));
    loop {
        pending.idle.send_replace(false);
        let attempt = tokio::select! {
            result = pending.handle.reset(auth.clone()) => Some(result),
            () = pending.nudge.notified() => None,
            () = &mut keys_lost => return start_over(&pending).await,
        };
        match attempt {
            Some(Ok(())) => return conclude(&pending).await,
            Some(Err(error)) => match attempt_outcome(&error) {
                AttemptOutcome::StoppedPolling => {}
                AttemptOutcome::ConnectionFailed => {
                    pending.idle.send_replace(true);
                    tokio::select! {
                        () = pending.nudge.notified() => {}
                        () = &mut keys_lost => return start_over(&pending).await,
                    }
                }
                AttemptOutcome::Final => return fail(&pending, &error),
            },
            None => {}
        }
        if !is_pending(&pending) {
            return abandoned(&pending);
        }
    }
}

/// Makes the approval wait send the upload again at once, as when the user
/// is back from the browser: the request in flight may hang on a connection
/// cut while the app was suspended, or the wait may have gone idle.
pub fn retry_identity_reset_approval() {
    if let Ok(pending) = pending_reset() {
        pending.nudge.notify_one();
    }
}

pub async fn cancel_identity_reset() {
    let pending = {
        let mut slot = pending_slot();
        if check_issuing_session().is_err() {
            return;
        }
        slot.take()
    };
    if let Some(pending) = pending {
        abandon(&pending).await;
    }
}

fn abandoned(pending: &PendingIdentityReset) -> HubResult<IdentityResetStep> {
    if pending.session != current_session() {
        Err(session_ended())
    } else {
        Ok(IdentityResetStep::Cancelled)
    }
}

/// A cancelled handle stops waiting by reporting success, so whether the
/// reset really happened is told by it still being the pending one.
async fn conclude(pending: &Arc<PendingIdentityReset>) -> HubResult<IdentityResetStep> {
    if pending.session != current_session() {
        return Err(session_ended());
    }
    if !is_pending(pending) {
        return Ok(IdentityResetStep::Cancelled);
    }
    if !new_keys_kept(&*current_client().await?).await {
        return start_over(pending).await;
    }
    if !take_if_pending(pending) {
        return Ok(IdentityResetStep::Cancelled);
    }
    finished().await
}

/// Whether this device still holds the private keys of the identity the
/// reset uploads. While the homeserver waits for authentication it still
/// serves the old identity, and a key query in that window makes the crypto
/// store drop the new private keys as stale: after another of the user's
/// devices signed in, or once the homeserver tells of the identity a
/// previous reset uploaded.
async fn new_keys_kept(client: &Client) -> bool {
    client
        .encryption()
        .cross_signing_status()
        .await
        .is_some_and(|status| status.is_complete())
}

/// Resolves once the new private keys are gone; uploading them then would
/// only give the account an identity no device holds.
async fn new_keys_lost(client: &Client) {
    let Ok(updates) = client.encryption().user_identities_stream().await else {
        return std::future::pending().await;
    };
    let mut updates = pin!(updates);
    while new_keys_kept(client).await {
        if updates.next().await.is_none() {
            return std::future::pending().await;
        }
    }
}

/// Replaces `pending`, whose new keys are gone, with a reset whose keys this
/// device holds. The key query that dropped them has been answered by then;
/// only a later change of the account's devices or identity can hit the next
/// reset, which then starts over again.
async fn start_over(pending: &Arc<PendingIdentityReset>) -> HubResult<IdentityResetStep> {
    if pending.session != current_session() {
        return Err(session_ended());
    }
    if !take_if_pending(pending) {
        return Ok(IdentityResetStep::Cancelled);
    }
    pending.handle.cancel().await;
    start_identity_reset().await
}

fn fail(
    pending: &Arc<PendingIdentityReset>,
    error: &RecoveryError,
) -> HubResult<IdentityResetStep> {
    if pending.session != current_session() {
        return Err(session_ended());
    }
    if !take_if_pending(pending) {
        return Ok(IdentityResetStep::Cancelled);
    }
    Err(HubError::sdk(
        "Failed to reset the encryption identity",
        error,
    ))
}

async fn finished() -> HubResult<IdentityResetStep> {
    crate::ffi::events::verification_status(&current_verification_status().await);
    Ok(IdentityResetStep::Done)
}

/// How an approval attempt that failed bears on the approval.
#[derive(Debug, PartialEq)]
enum AttemptOutcome {
    /// The SDK polled for as long as it does per attempt and the homeserver
    /// still waits for the approval. Only the SDK's own polling deadline
    /// yields its `Timeout` here, so starting over at once cannot spin.
    StoppedPolling,
    /// A request never got an answer; the approval may still arrive.
    ConnectionFailed,
    Final,
}

fn attempt_outcome(error: &RecoveryError) -> AttemptOutcome {
    match error {
        RecoveryError::Sdk(matrix_sdk::Error::Timeout) => AttemptOutcome::StoppedPolling,
        RecoveryError::Sdk(matrix_sdk::Error::Http(http)) if connection_failed(http) => {
            AttemptOutcome::ConnectionFailed
        }
        _ => AttemptOutcome::Final,
    }
}

/// Also looks into the token refresh the SDK runs before retrying a request
/// whose access token expired, which needs the network as much; a refresh
/// the authorization server turned down is final.
fn connection_failed(error: &HttpError) -> bool {
    match error {
        HttpError::Reqwest(_) => true,
        HttpError::Cached(error) => connection_failed(error),
        HttpError::RefreshToken(RefreshTokenError::MatrixAuth(error)) => connection_failed(error),
        HttpError::RefreshToken(RefreshTokenError::OAuth(error)) => match &**error {
            OAuthError::RefreshToken(RequestTokenError::Request(
                HttpClientError::Reqwest(_) | HttpClientError::Io(_),
            )) => true,
            OAuthError::Discovery(OAuthDiscoveryError::Http(error)) => connection_failed(error),
            _ => false,
        },
        _ => false,
    }
}

/// The homeserver's new challenge when it turned the password down.
fn rejected_password_challenge(error: &RecoveryError) -> Option<UiaaInfo> {
    let RecoveryError::Sdk(matrix_sdk::Error::Http(http)) = error else {
        return None;
    };
    let info = http.as_uiaa_response()?;
    let rejected = info
        .auth_error
        .as_ref()
        .is_some_and(|auth_error| matches!(auth_error.kind, ErrorKind::Forbidden));
    rejected.then(|| info.clone())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::{
        session::{
            MAIN_SESSION_TESTS, replace_client_for_tests, replace_session_for_tests, run_in_session,
        },
        test_homeserver::{OWN_USER_ID, Requests, Route, routed_client},
    };
    use matrix_sdk::authentication::oauth::error::{BasicErrorResponseType, StandardErrorResponse};
    use serde_json::{Value, json};
    use std::sync::{
        OnceLock,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    };
    use std::time::Duration;

    const ROOM: &str = "!identity-reset:localhost";
    const DEVICE_SIGNING: &str = "/keys/device_signing/upload";

    fn challenge(body: Value) -> Route {
        Route {
            status: "401 Unauthorized",
            body: body.to_string(),
            delay: std::time::Duration::ZERO,
        }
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

    /// A homeserver that keeps a key backup (version 1) until it is deleted
    /// and answers the n-th cross-signing upload with `device_signing(n)`.
    async fn reset_client(
        device_signing: impl Fn(usize) -> Route + Send + Sync + 'static,
    ) -> Requests {
        reset_client_reading_uploads(move |upload, _| device_signing(upload)).await
    }

    /// Like [`reset_client`], also handing `device_signing` the upload's
    /// body.
    async fn reset_client_reading_uploads(
        device_signing: impl Fn(usize, &Value) -> Route + Send + Sync + 'static,
    ) -> Requests {
        reset_client_answering_key_queries(device_signing, None).await
    }

    /// Like [`reset_client_reading_uploads`], answering `/keys/query` with
    /// `keys_query`.
    async fn reset_client_answering_key_queries(
        device_signing: impl Fn(usize, &Value) -> Route + Send + Sync + 'static,
        keys_query: Option<Value>,
    ) -> Requests {
        let uploads = AtomicUsize::new(0);
        let backup_deleted = AtomicBool::new(false);
        let recorded = Arc::new(OnceLock::<Requests>::new());
        let recorded_by_server = recorded.clone();
        let (client, requests) = routed_client(ROOM, move |line| {
            if line.contains(DEVICE_SIGNING) {
                let body = recorded_by_server
                    .get()
                    .and_then(|requests| requests.json_body(DEVICE_SIGNING))
                    .unwrap_or_default();
                Some(device_signing(
                    uploads.fetch_add(1, Ordering::SeqCst),
                    &body,
                ))
            } else if line.contains("/keys/query") {
                keys_query.clone().map(Route::ok)
            } else if line.contains("/keys/signatures/upload") {
                Some(Route::ok(json!({ "failures": {} })))
            } else if line.contains("/keys/upload") {
                Some(Route::ok(
                    json!({ "one_time_key_counts": { "signed_curve25519": 50 } }),
                ))
            } else if line.starts_with("GET") && line.contains("/room_keys/version ") {
                (!backup_deleted.load(Ordering::SeqCst)).then(|| {
                    Route::ok(json!({
                        "algorithm": "m.megolm_backup.v1.curve25519-aes-sha2",
                        "auth_data": {
                            "public_key": "hSDwCYkwp1R0i33ctD73Wg2/Og0mOBr066SpjqqbTmo",
                            "signatures": {},
                        },
                        "count": 0,
                        "etag": "0",
                        "version": "1",
                    }))
                })
            } else if line.starts_with("DELETE") && line.contains("/room_keys/version/1") {
                backup_deleted.store(true, Ordering::SeqCst);
                Some(Route::ok(json!({})))
            } else if line.starts_with("PUT") && line.contains("/account_data/") {
                Some(Route::ok(json!({})))
            } else {
                None
            }
        })
        .await;
        let _ = recorded.set(requests.clone());
        clear_identity_reset().await;
        replace_client_for_tests(Some(Arc::new(client))).await;
        requests
    }

    fn uploaded_master_keys(requests: &Requests) -> Vec<Value> {
        requests
            .json_bodies(DEVICE_SIGNING)
            .into_iter()
            .map(|body| body["master_key"].clone())
            .collect()
    }

    fn passwords_sent(requests: &Requests) -> Vec<Value> {
        requests
            .json_bodies(DEVICE_SIGNING)
            .into_iter()
            .map(|body| body["auth"].clone())
            .filter(|auth| !auth.is_null())
            .collect()
    }

    fn assert_step(result: HubResult<IdentityResetStep>, expected: IdentityResetStep) {
        match result {
            Ok(step) => assert_eq!(step, expected),
            Err(error) => panic!("expected {expected:?}, got {error:?}"),
        }
    }

    fn assert_error(result: HubResult<IdentityResetStep>, code: ErrorCode) {
        match result {
            Err(error) => assert_eq!(error.code, code, "{error:?}"),
            Ok(step) => panic!("expected {code:?}, got {step:?}"),
        }
    }

    #[tokio::test]
    async fn a_reset_the_homeserver_needs_no_authentication_for_finishes_at_once() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|_| Route::ok(json!({}))).await;

        assert_step(start_identity_reset().await, IdentityResetStep::Done);

        assert!(
            requests
                .beyond_sync()
                .iter()
                .any(|line| line.contains("/keys/signatures/upload"))
        );
        assert_error(
            submit_identity_reset_password("password".to_owned()).await,
            ErrorCode::NotFound,
        );
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn the_backup_is_deleted_and_new_cross_signing_keys_replace_the_old_ones() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|_| Route::ok(json!({}))).await;

        assert_step(start_identity_reset().await, IdentityResetStep::Done);
        assert_step(start_identity_reset().await, IdentityResetStep::Done);

        let lines = requests.beyond_sync();
        assert_eq!(
            lines
                .iter()
                .filter(|line| line.starts_with("DELETE") && line.contains("/room_keys/version/1"))
                .count(),
            1,
            "{lines:#?}"
        );
        assert!(
            lines.iter().any(|line| line.starts_with("PUT")
                && line.contains("/account_data/m.secret_storage.default_key")),
            "{lines:#?}"
        );
        let master_keys = uploaded_master_keys(&requests);
        assert_eq!(master_keys.len(), 2);
        assert!(master_keys.iter().all(Value::is_object), "{master_keys:?}");
        assert_ne!(master_keys[0], master_keys[1]);

        let client = current_client().await;
        let status = match &client {
            Ok(client) => client.encryption().cross_signing_status().await,
            Err(error) => panic!("no client: {error:?}"),
        };
        assert!(status.is_some_and(|status| status.is_complete()));
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn a_rejected_password_can_be_entered_again() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|upload| match upload {
            0 => password_challenge(),
            1 => rejected_password(),
            _ => Route::ok(json!({})),
        })
        .await;

        assert_step(
            start_identity_reset().await,
            IdentityResetStep::PasswordRequired {
                password_rejected: false,
            },
        );
        assert_step(
            submit_identity_reset_password("wrong".to_owned()).await,
            IdentityResetStep::PasswordRequired {
                password_rejected: true,
            },
        );
        assert_step(
            submit_identity_reset_password("right".to_owned()).await,
            IdentityResetStep::Done,
        );

        let auths = passwords_sent(&requests);
        let passwords = auths
            .iter()
            .map(|auth| (auth["password"].clone(), auth["session"].clone()))
            .collect::<Vec<_>>();
        assert_eq!(
            passwords,
            vec![
                (json!("wrong"), json!("uiaa-session")),
                (json!("right"), json!("uiaa-session")),
            ]
        );
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn cancelling_stops_waiting_for_the_browser_approval() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|_| oauth_challenge()).await;

        assert_step(
            start_identity_reset().await,
            IdentityResetStep::OAuthApprovalRequired {
                approval_url: "https://auth.localhost/approve".to_owned(),
            },
        );
        let waiting = tokio::spawn(await_identity_reset_approval());
        // The first retry shows the SDK is polling for the approval.
        wait_for_uploads(&requests, 2).await;
        cancel_identity_reset().await;

        match waiting.await {
            Ok(result) => assert_step(result, IdentityResetStep::Cancelled),
            Err(error) => panic!("waiting panicked: {error:?}"),
        }
        assert!(
            !requests
                .beyond_sync()
                .iter()
                .any(|line| line.contains("/keys/signatures/upload"))
        );
        assert_error(await_identity_reset_approval().await, ErrorCode::NotFound);
        replace_client_for_tests(None).await;
    }

    async fn wait_for_uploads(requests: &Requests, count: usize) {
        while requests.json_bodies(DEVICE_SIGNING).len() < count {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    type Waiting = tokio::task::JoinHandle<HubResult<IdentityResetStep>>;

    /// Bounded so that a wait that never ends fails the test instead of
    /// hanging it.
    async fn outcome(waiting: Waiting) -> HubResult<IdentityResetStep> {
        outcome_within(Duration::from_secs(10), waiting).await
    }

    async fn outcome_within(bound: Duration, waiting: Waiting) -> HubResult<IdentityResetStep> {
        match tokio::time::timeout(bound, waiting).await {
            Ok(Ok(result)) => result,
            Ok(Err(error)) => panic!("waiting panicked: {error:?}"),
            Err(_) => panic!("the wait for the approval never ended"),
        }
    }

    /// The pending reset's idle flag, once the approval wait went idle.
    async fn idle_wait() -> watch::Receiver<bool> {
        let Some(pending) = pending_slot().clone() else {
            panic!("no reset is pending");
        };
        let mut idle = pending.idle.subscribe();
        match tokio::time::timeout(Duration::from_secs(10), idle.wait_for(|idle| *idle)).await {
            Ok(Ok(_)) => {}
            Ok(Err(error)) => panic!("the reset went away: {error:?}"),
            Err(_) => panic!("the approval wait never went idle"),
        }
        idle.mark_unchanged();
        idle
    }

    fn signatures_uploaded(requests: &Requests) -> bool {
        requests
            .beyond_sync()
            .iter()
            .any(|line| line.contains("/keys/signatures/upload"))
    }

    async fn start_awaiting_approval() -> Waiting {
        assert!(matches!(
            start_identity_reset().await,
            Ok(IdentityResetStep::OAuthApprovalRequired { .. })
        ));
        tokio::spawn(await_identity_reset_approval())
    }

    /// Like a homeserver following the spec, which only lets the request
    /// through once it names the UIA session the user approved.
    #[tokio::test]
    async fn an_approval_in_the_browser_completes_the_challenged_session() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let approved = Arc::new(AtomicBool::new(false));
        let approved_by_server = approved.clone();
        let requests = reset_client_reading_uploads(move |_, body| {
            let names_session = body["auth"] == json!({ "session": "oauth-session" });
            if approved_by_server.load(Ordering::SeqCst) && names_session {
                Route::ok(json!({}))
            } else {
                oauth_challenge()
            }
        })
        .await;

        let waiting = start_awaiting_approval().await;
        wait_for_uploads(&requests, 2).await;
        approved.store(true, Ordering::SeqCst);

        assert_step(outcome(waiting).await, IdentityResetStep::Done);
        assert!(signatures_uploaded(&requests));
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn returning_from_the_browser_replaces_a_hanging_request() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|upload| match upload {
            0 => oauth_challenge(),
            1 => Route {
                delay: Duration::from_secs(3600),
                ..oauth_challenge()
            },
            _ => Route::ok(json!({})),
        })
        .await;

        let waiting = start_awaiting_approval().await;
        wait_for_uploads(&requests, 2).await;
        retry_identity_reset_approval();

        assert_step(outcome(waiting).await, IdentityResetStep::Done);
        assert!(signatures_uploaded(&requests));
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn a_dropped_connection_waits_for_the_user_instead_of_failing() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|upload| match upload {
            0 => oauth_challenge(),
            1 => Route {
                status: "not a status",
                ..oauth_challenge()
            },
            _ => Route::ok(json!({})),
        })
        .await;

        let waiting = start_awaiting_approval().await;
        let idle = idle_wait().await;
        // On a paused clock an hour passes as soon as nothing else can run,
        // so any retry the wait scheduled by itself would have been sent.
        tokio::time::pause();
        tokio::time::sleep(Duration::from_secs(3600)).await;
        tokio::time::resume();
        assert!(!idle.has_changed().unwrap_or(true));
        assert_eq!(requests.json_bodies(DEVICE_SIGNING).len(), 2);
        assert!(!waiting.is_finished());

        retry_identity_reset_approval();

        assert_step(outcome(waiting).await, IdentityResetStep::Done);
        assert_eq!(requests.json_bodies(DEVICE_SIGNING).len(), 3);
        replace_client_for_tests(None).await;
    }

    /// The SDK gives up polling after two minutes, long before a user who
    /// left for the browser may be done there.
    #[tokio::test]
    async fn polling_goes_on_after_the_sdk_stops_until_the_approval_arrives() {
        const SDK_POLLING: Duration = Duration::from_secs(120);
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let first_poll = Arc::new(Mutex::new(None::<tokio::time::Instant>));
        let first_poll_by_server = first_poll.clone();
        let requests = reset_client_reading_uploads(move |upload, body| {
            if upload == 0 {
                return oauth_challenge();
            }
            let now = tokio::time::Instant::now();
            let first_poll = *first_poll_by_server
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .get_or_insert(now);
            let names_session = body["auth"] == json!({ "session": "oauth-session" });
            if names_session && now.duration_since(first_poll) > SDK_POLLING {
                Route::ok(json!({}))
            } else {
                oauth_challenge()
            }
        })
        .await;

        assert!(matches!(
            start_identity_reset().await,
            Ok(IdentityResetStep::OAuthApprovalRequired { .. })
        ));
        tokio::time::pause();
        let waiting = tokio::spawn(await_identity_reset_approval());
        let mut idle = match pending_slot().clone() {
            Some(pending) => pending.idle.subscribe(),
            None => panic!("no reset is pending"),
        };

        assert_step(
            outcome_within(SDK_POLLING * 10, waiting).await,
            IdentityResetStep::Done,
        );
        tokio::time::resume();
        assert!(!*idle.borrow_and_update());
        assert!(signatures_uploaded(&requests));
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn cancelling_does_not_wait_for_a_hanging_request() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|upload| match upload {
            0 => oauth_challenge(),
            _ => Route {
                delay: Duration::from_secs(3600),
                ..oauth_challenge()
            },
        })
        .await;

        let waiting = start_awaiting_approval().await;
        wait_for_uploads(&requests, 2).await;
        cancel_identity_reset().await;

        assert_step(outcome(waiting).await, IdentityResetStep::Cancelled);
        assert!(!signatures_uploaded(&requests));
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn an_ended_session_abandons_the_wait_for_the_approval() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|_| oauth_challenge()).await;
        let started_in = current_session();

        assert!(matches!(
            run_in_session(started_in, start_identity_reset()).await,
            Ok(IdentityResetStep::OAuthApprovalRequired { .. })
        ));
        let waiting = tokio::spawn(run_in_session(started_in, await_identity_reset_approval()));
        wait_for_uploads(&requests, 2).await;
        replace_session_for_tests();
        clear_identity_reset().await;

        assert_error(outcome(waiting).await, ErrorCode::SessionEnded);
        assert!(!signatures_uploaded(&requests));
        replace_client_for_tests(None).await;
    }

    async fn unreachable_server_error() -> matrix_sdk::reqwest::Error {
        let closed_port = match std::net::TcpListener::bind("127.0.0.1:0")
            .and_then(|listener| listener.local_addr())
        {
            Ok(address) => address.port(),
            Err(error) => panic!("no free port: {error:?}"),
        };
        match matrix_sdk::reqwest::get(format!("http://127.0.0.1:{closed_port}")).await {
            Err(error) => error,
            Ok(response) => panic!("a closed port answered: {response:?}"),
        }
    }

    fn sdk_http(error: HttpError) -> RecoveryError {
        RecoveryError::Sdk(matrix_sdk::Error::Http(Box::new(error)))
    }

    fn oauth_refresh(error: OAuthError) -> HttpError {
        HttpError::RefreshToken(RefreshTokenError::OAuth(Arc::new(error)))
    }

    #[tokio::test]
    async fn only_an_attempt_without_an_answer_keeps_waiting() {
        assert_eq!(
            attempt_outcome(&RecoveryError::Sdk(matrix_sdk::Error::Timeout)),
            AttemptOutcome::StoppedPolling
        );
        assert_eq!(
            attempt_outcome(&sdk_http(HttpError::Reqwest(
                unreachable_server_error().await
            ))),
            AttemptOutcome::ConnectionFailed
        );
        assert_eq!(
            attempt_outcome(&RecoveryError::BackupExistsOnServer),
            AttemptOutcome::Final
        );
    }

    /// As when the access token expired while the user was in the browser
    /// and the network is gone by the time they are back.
    #[tokio::test]
    async fn a_token_refresh_without_a_network_keeps_waiting() {
        let refresh_unreachable =
            oauth_refresh(OAuthError::RefreshToken(RequestTokenError::Request(
                HttpClientError::Reqwest(Box::new(unreachable_server_error().await)),
            )));
        let refresh_cut_off = oauth_refresh(OAuthError::RefreshToken(RequestTokenError::Request(
            HttpClientError::Io(std::io::ErrorKind::ConnectionReset.into()),
        )));
        let metadata_unreachable = oauth_refresh(OAuthError::Discovery(OAuthDiscoveryError::Http(
            HttpError::Reqwest(unreachable_server_error().await),
        )));
        let matrix_refresh_unreachable = HttpError::RefreshToken(RefreshTokenError::MatrixAuth(
            Arc::new(HttpError::Reqwest(unreachable_server_error().await)),
        ));
        for error in [
            refresh_unreachable,
            refresh_cut_off,
            metadata_unreachable,
            matrix_refresh_unreachable,
        ] {
            let error = sdk_http(error);
            assert_eq!(
                attempt_outcome(&error),
                AttemptOutcome::ConnectionFailed,
                "{error:?}"
            );
        }

        let refresh_rejected =
            oauth_refresh(OAuthError::RefreshToken(RequestTokenError::ServerResponse(
                StandardErrorResponse::new(BasicErrorResponseType::InvalidGrant, None, None),
            )));
        assert_eq!(
            attempt_outcome(&sdk_http(refresh_rejected)),
            AttemptOutcome::Final
        );
        assert_eq!(
            attempt_outcome(&sdk_http(HttpError::RefreshToken(
                RefreshTokenError::RefreshTokenRequired
            ))),
            AttemptOutcome::Final
        );
    }

    #[tokio::test]
    async fn a_cancelled_password_prompt_leaves_nothing_to_submit() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|_| password_challenge()).await;

        assert_step(
            start_identity_reset().await,
            IdentityResetStep::PasswordRequired {
                password_rejected: false,
            },
        );
        cancel_identity_reset().await;

        assert_error(
            submit_identity_reset_password("password".to_owned()).await,
            ErrorCode::NotFound,
        );
        assert_eq!(passwords_sent(&requests), Vec::<Value>::new());
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn a_reset_started_by_an_ended_session_cannot_be_finished() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client(|_| password_challenge()).await;
        let started_in = current_session();

        assert_step(
            run_in_session(started_in, start_identity_reset()).await,
            IdentityResetStep::PasswordRequired {
                password_rejected: false,
            },
        );
        replace_session_for_tests();

        assert_error(
            run_in_session(
                current_session(),
                submit_identity_reset_password("password".to_owned()),
            )
            .await,
            ErrorCode::SessionEnded,
        );
        assert_error(
            run_in_session(
                started_in,
                submit_identity_reset_password("password".to_owned()),
            )
            .await,
            ErrorCode::SessionEnded,
        );
        assert_eq!(passwords_sent(&requests), Vec::<Value>::new());
        replace_client_for_tests(None).await;
    }

    /// The account's identity from before the reset, signed as a homeserver
    /// serves it to a key query.
    fn old_identity_keys_query() -> Value {
        use matrix_sdk::ruma::canonical_json::to_canonical_value;
        use matrix_sdk_crypto::vodozemac::Ed25519SecretKey;

        let master = Ed25519SecretKey::new();
        let master_public_key = master.public_key().to_base64();
        let key = |usage: &str, public_key: &str| {
            json!({
                "user_id": OWN_USER_ID,
                "usage": [usage],
                "keys": { format!("ed25519:{public_key}"): public_key },
            })
        };
        let signed_by_master = |usage: &str| {
            let mut subkey = key(usage, &Ed25519SecretKey::new().public_key().to_base64());
            let canonical = match to_canonical_value(&subkey) {
                Ok(value) => value.to_string(),
                Err(error) => panic!("not canonical JSON: {error:?}"),
            };
            let signature = master.sign(canonical.as_bytes()).to_base64();
            subkey["signatures"] = json!({
                OWN_USER_ID: { format!("ed25519:{master_public_key}"): signature },
            });
            subkey
        };
        json!({
            "device_keys": { OWN_USER_ID: {} },
            "master_keys": { OWN_USER_ID: key("master", &master_public_key) },
            "self_signing_keys": { OWN_USER_ID: signed_by_master("self_signing") },
            "user_signing_keys": { OWN_USER_ID: signed_by_master("user_signing") },
            "failures": {},
        })
    }

    /// Queries the account's own keys while the homeserver still serves the
    /// identity from before the reset, which drops the reset's new keys.
    async fn query_own_keys() {
        let client = match current_client().await {
            Ok(client) => client,
            Err(error) => panic!("no client: {error:?}"),
        };
        let own_user = match client.user_id() {
            Some(user_id) => user_id.to_owned(),
            None => panic!("not logged in"),
        };
        if let Err(error) = client.encryption().request_user_identity(&own_user).await {
            panic!("the key query failed: {error:?}");
        }
        assert!(!new_keys_kept(&client).await, "the new keys were kept");
    }

    async fn new_keys_held() -> bool {
        match current_client().await {
            Ok(client) => new_keys_kept(&client).await,
            Err(error) => panic!("no client: {error:?}"),
        }
    }

    /// As when another of the user's devices signs in while they are in the
    /// browser, or a sync tells of the identity a previous reset uploaded:
    /// the homeserver still serves the old identity until the upload is
    /// approved.
    #[tokio::test]
    async fn keys_lost_while_waiting_for_the_approval_start_the_reset_over() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let approved = Arc::new(AtomicBool::new(false));
        let approved_by_server = approved.clone();
        let requests = reset_client_answering_key_queries(
            move |_, body| {
                let names_session = body["auth"] == json!({ "session": "oauth-session" });
                if approved_by_server.load(Ordering::SeqCst) && names_session {
                    Route::ok(json!({}))
                } else {
                    oauth_challenge()
                }
            },
            Some(old_identity_keys_query()),
        )
        .await;

        let waiting = start_awaiting_approval().await;
        wait_for_uploads(&requests, 2).await;
        query_own_keys().await;

        assert_step(
            outcome(waiting).await,
            IdentityResetStep::OAuthApprovalRequired {
                approval_url: "https://auth.localhost/approve".to_owned(),
            },
        );
        assert!(new_keys_held().await);
        let waiting = tokio::spawn(await_identity_reset_approval());
        approved.store(true, Ordering::SeqCst);

        assert_step(outcome(waiting).await, IdentityResetStep::Done);
        assert!(new_keys_held().await);
        let master_keys = uploaded_master_keys(&requests);
        let (Some(first), Some(last)) = (master_keys.first(), master_keys.last()) else {
            panic!("nothing was uploaded");
        };
        assert_ne!(first, last, "the lost keys were uploaded");
        replace_client_for_tests(None).await;
    }

    /// The keys may also be dropped just before the approval lets the
    /// upload through; that upload gives the account keys no device holds.
    #[tokio::test]
    async fn keys_lost_by_the_time_the_upload_is_approved_start_the_reset_over() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client_answering_key_queries(
            |upload, _| match upload {
                0 | 2 => oauth_challenge(),
                _ => Route::ok(json!({})),
            },
            Some(old_identity_keys_query()),
        )
        .await;

        assert!(matches!(
            start_identity_reset().await,
            Ok(IdentityResetStep::OAuthApprovalRequired { .. })
        ));
        query_own_keys().await;
        let Some(pending) = pending_slot().clone() else {
            panic!("no reset is pending");
        };
        if let Err(error) = pending.handle.reset(None).await {
            panic!("the upload failed: {error:?}");
        }

        assert_step(
            conclude(&pending).await,
            IdentityResetStep::OAuthApprovalRequired {
                approval_url: "https://auth.localhost/approve".to_owned(),
            },
        );
        assert_step(
            await_identity_reset_approval().await,
            IdentityResetStep::Done,
        );
        assert!(new_keys_held().await);
        assert_eq!(uploaded_master_keys(&requests).len(), 4);
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn keys_lost_at_the_password_prompt_are_replaced_before_the_password_is_sent() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = reset_client_answering_key_queries(
            |upload, _| match upload {
                0 | 1 => password_challenge(),
                _ => Route::ok(json!({})),
            },
            Some(old_identity_keys_query()),
        )
        .await;

        assert_step(
            start_identity_reset().await,
            IdentityResetStep::PasswordRequired {
                password_rejected: false,
            },
        );
        query_own_keys().await;

        assert_step(
            submit_identity_reset_password("password".to_owned()).await,
            IdentityResetStep::Done,
        );
        assert!(new_keys_held().await);
        let master_keys = uploaded_master_keys(&requests);
        assert_eq!(master_keys.len(), 3, "{master_keys:?}");
        assert_eq!(master_keys[1], master_keys[2]);
        assert_ne!(master_keys[0], master_keys[2]);
        assert_eq!(passwords_sent(&requests).len(), 1);
        replace_client_for_tests(None).await;
    }
}
