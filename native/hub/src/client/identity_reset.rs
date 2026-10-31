//! Resetting the account's encryption identity: the key backup and secret
//! storage are deleted and new cross-signing keys are uploaded. The upload
//! usually needs the user to authenticate (a password, or an approval in the
//! browser for OAuth accounts), so the SDK's reset handle is parked here
//! between the commands that drive it.

use std::sync::{Arc, Mutex, MutexGuard};

use matrix_sdk::{
    encryption::{
        CrossSigningResetAuthType,
        recovery::{IdentityResetHandle, RecoveryError},
    },
    ruma::api::{client::uiaa::UiaaInfo, error::ErrorKind},
};
use once_cell::sync::Lazy;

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
        pending.handle.cancel().await;
    }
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

pub async fn submit_identity_reset_password(password: String) -> HubResult<IdentityResetStep> {
    let client = current_client().await?;
    let pending = pending_reset()?;
    let uiaa = pending
        .uiaa
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()
        .ok_or_else(|| HubError::invalid("This identity reset is approved in the browser"))?;
    let auth = password_auth(&client, &uiaa, password)?;

    match pending.handle.reset(Some(auth)).await {
        Ok(()) => conclude(&pending).await,
        Err(error) => match rejected_password_challenge(&error) {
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
        },
    }
}

/// Waits until the user approved the reset in the browser. The SDK gives
/// up after two minutes; the UI then offers to start over.
pub async fn await_identity_reset_approval() -> HubResult<IdentityResetStep> {
    let pending = pending_reset()?;
    if !matches!(
        pending.handle.auth_type(),
        CrossSigningResetAuthType::OAuth(_)
    ) {
        return Err(HubError::invalid("This identity reset needs a password"));
    }
    match pending.handle.reset(None).await {
        Ok(()) => conclude(&pending).await,
        Err(error) => fail(&pending, &error),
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
        pending.handle.cancel().await;
    }
}

/// A cancelled handle stops waiting by reporting success, so whether the
/// reset really happened is told by it still being the pending one.
async fn conclude(pending: &Arc<PendingIdentityReset>) -> HubResult<IdentityResetStep> {
    if pending.session != current_session() {
        return Err(session_ended());
    }
    if !take_if_pending(pending) {
        return Ok(IdentityResetStep::Cancelled);
    }
    ensure_new_identity_kept().await?;
    finished().await
}

/// While the homeserver waited for authentication it still served the old
/// identity, and a key query in that window (e.g. after another of the
/// user's devices signed in) makes the crypto store drop the new private
/// keys as stale. The upload then succeeds with keys no device holds; only
/// starting over gives the account a usable identity again.
async fn ensure_new_identity_kept() -> HubResult<()> {
    let client = current_client().await?;
    let complete = client
        .encryption()
        .cross_signing_status()
        .await
        .is_some_and(|status| status.is_complete());
    if complete {
        Ok(())
    } else {
        Err(HubError::from(
            "The new cross-signing keys were lost while waiting for authentication",
        ))
    }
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
        test_homeserver::{Requests, Route, routed_client},
    };
    use serde_json::{Value, json};
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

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
        let uploads = AtomicUsize::new(0);
        let backup_deleted = AtomicBool::new(false);
        let (client, requests) = routed_client(ROOM, move |line| {
            if line.contains(DEVICE_SIGNING) {
                Some(device_signing(uploads.fetch_add(1, Ordering::SeqCst)))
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
        while requests.json_bodies(DEVICE_SIGNING).len() < 2 {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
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
}
