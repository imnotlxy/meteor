//! Resetting the account's encryption identity: the key backup and secret
//! storage are deleted and new cross-signing keys are uploaded. The upload
//! usually needs the user to authenticate, by a password or an approval in the
//! browser for OAuth accounts, so a reset waits here between the commands
//! that drive it.

use super::{driver::CryptoError, security::Security};
use futures_util::StreamExt;
use matrix_sdk_crypto::{CrossSigningBootstrapRequests, types::requests::UploadSigningKeysRequest};
use meteor_dto::{ErrorCode, HubError, IdentityResetStep};
use meteor_net::{
    NetError,
    uiaa::{PasswordFailure, password_auth, supports_password_auth},
};
use ruma::api::client::{
    keys::{upload_signatures, upload_signing_keys},
    uiaa::{AuthData, AuthType, UiaaInfo},
};
use serde::Deserialize;
use std::{
    pin::pin,
    sync::{Arc, Mutex as StdMutex, MutexGuard, PoisonError},
    time::Duration,
};
use tokio::sync::{Notify, watch};

const RESET_FAILED: &str = "Failed to reset the encryption identity";
/// The server only tells that an approval is there when asked. Nothing can
/// be sooner, and nothing depends on it being this often.
const APPROVAL_POLL: Duration = Duration::from_millis(500);

/// What an upload carries over to the next one.
struct Upload {
    signing_keys: UploadSigningKeysRequest,
    signatures: upload_signatures::v3::Request,
}

struct PendingReset {
    upload: Upload,
    /// The latest challenge, whose session a password attempt must carry.
    /// `None` for a reset that is approved in the browser.
    uiaa: StdMutex<Option<UiaaInfo>>,
    oauth_session: Option<String>,
    /// Ends the approval wait's current attempt, either to start the next
    /// one or because the reset was abandoned.
    nudge: Notify,
    /// Whether the approval wait sends nothing until it is nudged, which lets
    /// tests see it go idle instead of guessing from elapsed time.
    idle: watch::Sender<bool>,
}

impl PendingReset {
    fn uiaa(&self) -> MutexGuard<'_, Option<UiaaInfo>> {
        self.uiaa.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// The reset side of [`Security`].
#[derive(Default)]
pub(super) struct ResetSide {
    pending: StdMutex<Option<Arc<PendingReset>>>,
}

impl ResetSide {
    fn pending(&self) -> MutexGuard<'_, Option<Arc<PendingReset>>> {
        self.pending.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn current(&self) -> Result<Arc<PendingReset>, HubError> {
        self.pending()
            .clone()
            .ok_or_else(|| HubError::not_found("No encryption identity reset is in progress"))
    }

    fn is_pending(&self, pending: &Arc<PendingReset>) -> bool {
        self.pending()
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, pending))
    }

    /// Takes `pending` out unless it was cancelled or replaced in the
    /// meantime, which the return value tells.
    fn take_if_pending(&self, pending: &Arc<PendingReset>) -> bool {
        let mut slot = self.pending();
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
}

#[derive(Deserialize)]
struct OAuthParams {
    url: String,
}

fn failed(error: impl std::fmt::Display) -> HubError {
    HubError::new(ErrorCode::Unknown, format!("{RESET_FAILED}: {error}"))
}

/// What a request for the approval tells.
enum Attempt {
    Approved,
    NotYet,
    /// A request never got an answer; the approval may still arrive.
    ConnectionFailed,
    Failed(NetError),
}

impl Security {
    /// Starts over, abandoning any reset still waiting for authentication: a
    /// reset that failed halfway may have left the identity inconsistent, and
    /// running it again is how that is repaired.
    pub async fn start_identity_reset(&self) -> Result<IdentityResetStep, HubError> {
        self.cancel_identity_reset();
        self.disable_and_delete_backup()
            .await
            .map_err(|error| error.to_hub(RESET_FAILED))?;
        self.disable_secret_storage()
            .await
            .map_err(|error| error.to_hub(RESET_FAILED))?;
        self.begin_upload().await
    }

    async fn begin_upload(&self) -> Result<IdentityResetStep, HubError> {
        let guard = self.driver.guard_between_syncs().await.map_err(failed)?;
        let CrossSigningBootstrapRequests {
            upload_signing_keys_req,
            upload_keys_req,
            upload_signatures_req,
        } = guard.bootstrap_cross_signing(true).await.map_err(failed)?;
        drop(guard);
        if let Some(request) = upload_keys_req {
            self.outgoing.send(request).await.map_err(failed)?;
        }
        let upload = Upload {
            signing_keys: upload_signing_keys_req,
            signatures: upload_signatures_req,
        };
        match self.upload_identity(&upload, None).await {
            Ok(()) => self.finish_upload(&upload).await,
            Err(error) => self.challenge(upload, error),
        }
    }

    fn challenge(&self, upload: Upload, error: NetError) -> Result<IdentityResetStep, HubError> {
        let Some(info) = error.uiaa().cloned() else {
            return Err(error.to_hub(RESET_FAILED));
        };
        let oauth = info.params::<OAuthParams>(&AuthType::OAuth).ok().flatten();
        let (step, uiaa, oauth_session) = if let Some(oauth) = oauth {
            let step = IdentityResetStep::OAuthApprovalRequired {
                approval_url: oauth.url,
            };
            (step, None, info.session.clone())
        } else if supports_password_auth(&info) {
            let step = IdentityResetStep::PasswordRequired {
                password_rejected: false,
            };
            (step, Some(info), None)
        } else {
            return Err(HubError::new(
                ErrorCode::Unsupported,
                "The homeserver asks for more than a password to reset the encryption identity",
            ));
        };
        *self.reset.pending() = Some(Arc::new(PendingReset {
            upload,
            uiaa: StdMutex::new(uiaa),
            oauth_session,
            nudge: Notify::new(),
            idle: watch::Sender::new(false),
        }));
        Ok(step)
    }

    async fn upload_identity(
        &self,
        upload: &Upload,
        auth: Option<AuthData>,
    ) -> Result<(), NetError> {
        let keys = &upload.signing_keys;
        let mut request = upload_signing_keys::v3::Request::new();
        request.auth = auth;
        request.master_key = keys.master_key.clone().map(|key| key.to_raw());
        request.self_signing_key = keys.self_signing_key.clone().map(|key| key.to_raw());
        request.user_signing_key = keys.user_signing_key.clone().map(|key| key.to_raw());
        self.net.send(request).await.map(|_| ())
    }

    async fn finish_upload(&self, upload: &Upload) -> Result<IdentityResetStep, HubError> {
        let response = self
            .net
            .send(upload.signatures.clone())
            .await
            .map_err(|error| error.to_hub(RESET_FAILED))?;
        if !response.failures.is_empty() {
            return Err(failed(CryptoError::SignaturesRefused(response.failures)));
        }
        self.finished().await
    }

    async fn finished(&self) -> Result<IdentityResetStep, HubError> {
        self.driver.update_own_verification().await;
        self.status_changed();
        Ok(IdentityResetStep::Done)
    }

    /// A reset started over because its keys were lost asks for the password
    /// again, which the user has already given.
    pub async fn submit_identity_reset_password(
        &self,
        password: String,
    ) -> Result<IdentityResetStep, HubError> {
        loop {
            let pending = self.reset.current()?;
            let step = if self.new_keys_kept().await {
                let uiaa = pending.uiaa().clone().ok_or_else(|| {
                    HubError::invalid("This identity reset is approved in the browser")
                })?;
                let user_id = self.driver.machine().user_id().to_owned();
                let auth = password_auth(&user_id, &uiaa, password.clone());
                match self.upload_identity(&pending.upload, Some(auth)).await {
                    Ok(()) => self.conclude(&pending).await?,
                    Err(error) => {
                        return match PasswordFailure::of(RESET_FAILED, &error) {
                            PasswordFailure::Incorrect(challenge)
                                if self.reset.is_pending(&pending) =>
                            {
                                *pending.uiaa() = Some(challenge);
                                Ok(IdentityResetStep::PasswordRequired {
                                    password_rejected: true,
                                })
                            }
                            failure => self.fail(&pending, failure.into_error(RESET_FAILED)),
                        };
                    }
                }
            } else {
                self.start_over(&pending).await?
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
    /// the reset is pending. A request cut off by the connection (as while
    /// the app is in the background) leaves the wait idle until
    /// [`Self::retry_identity_reset_approval`], so that a device without a
    /// network does not keep failing in a loop. A reset whose new keys were
    /// lost meanwhile is started over, which may need a new approval. An
    /// account that ends takes the wait with it.
    pub async fn await_identity_reset_approval(&self) -> Result<IdentityResetStep, HubError> {
        let pending = self.reset.current()?;
        if pending.uiaa().is_some() {
            return Err(HubError::invalid("This identity reset needs a password"));
        }
        // The approval completes the challenge's UIA session, which a request
        // only continues by naming it; without it the homeserver may take every
        // poll for a new request and keep asking for an approval.
        let auth = pending
            .oauth_session
            .clone()
            .map(AuthData::fallback_acknowledgement);
        let mut keys_lost = pin!(self.new_keys_lost());
        let account_ended = self.tasks.token();
        loop {
            pending.idle.send_replace(false);
            let attempt = tokio::select! {
                attempt = self.ask_for_approval(&pending, auth.clone()) => Some(attempt),
                () = pending.nudge.notified() => None,
                () = &mut keys_lost => return self.start_over(&pending).await,
                () = account_ended.cancelled() => return Ok(IdentityResetStep::Cancelled),
            };
            match attempt {
                Some(Attempt::Approved) => return self.conclude(&pending).await,
                Some(Attempt::NotYet) | None => {}
                Some(Attempt::ConnectionFailed) => {
                    pending.idle.send_replace(true);
                    tokio::select! {
                        () = pending.nudge.notified() => {}
                        () = &mut keys_lost => return self.start_over(&pending).await,
                        () = account_ended.cancelled() => return Ok(IdentityResetStep::Cancelled),
                    }
                }
                Some(Attempt::Failed(error)) => {
                    return self.fail(&pending, error.to_hub(RESET_FAILED));
                }
            }
            if !self.reset.is_pending(&pending) {
                return Ok(IdentityResetStep::Cancelled);
            }
        }
    }

    async fn ask_for_approval(&self, pending: &PendingReset, auth: Option<AuthData>) -> Attempt {
        match self.upload_identity(&pending.upload, auth).await {
            Ok(()) => Attempt::Approved,
            Err(error) if error.uiaa().is_some() => {
                tokio::time::sleep(APPROVAL_POLL).await;
                Attempt::NotYet
            }
            Err(error) if matches!(error.code(), ErrorCode::Network | ErrorCode::Timeout) => {
                Attempt::ConnectionFailed
            }
            Err(error) => Attempt::Failed(error),
        }
    }

    /// Makes the approval wait send the upload again at once, as when the
    /// user is back from the browser: the request in flight may hang on a
    /// connection cut while the app was suspended, or the wait may have gone
    /// idle.
    pub fn retry_identity_reset_approval(&self) {
        if let Ok(pending) = self.reset.current() {
            pending.nudge.notify_one();
        }
    }

    /// Returns once the approval wait sends nothing until it is nudged.
    #[cfg(test)]
    pub(super) async fn until_approval_wait_idle(&self) {
        let Ok(pending) = self.reset.current() else {
            panic!("no reset is waiting");
        };
        let mut idle = pending.idle.subscribe();
        let went_idle = idle.wait_for(|idle| *idle).await.is_ok();
        assert!(went_idle);
    }

    pub fn cancel_identity_reset(&self) {
        let pending = self.reset.pending().take();
        if let Some(pending) = pending {
            pending.nudge.notify_one();
        }
    }

    async fn conclude(&self, pending: &Arc<PendingReset>) -> Result<IdentityResetStep, HubError> {
        if !self.reset.is_pending(pending) {
            return Ok(IdentityResetStep::Cancelled);
        }
        if !self.new_keys_kept().await {
            return self.start_over(pending).await;
        }
        if !self.reset.take_if_pending(pending) {
            return Ok(IdentityResetStep::Cancelled);
        }
        self.finish_upload(&pending.upload).await
    }

    /// Whether this device still holds the private keys of the identity the
    /// reset uploads. While the homeserver waits for authentication it still
    /// serves the old identity, and a key query in that window makes the
    /// crypto store drop the new private keys as stale: after another of the
    /// user's devices signed in, or once the homeserver tells of the identity
    /// a previous reset uploaded.
    async fn new_keys_kept(&self) -> bool {
        self.driver
            .machine()
            .cross_signing_status()
            .await
            .is_complete()
    }

    /// Resolves once the new private keys are gone; uploading them then would
    /// only give the account an identity no device holds.
    async fn new_keys_lost(&self) {
        let machine = self.driver.machine();
        let mut updates = pin!(machine.store().user_identities_stream());
        while self.new_keys_kept().await {
            if updates.next().await.is_none() {
                return std::future::pending().await;
            }
        }
    }

    /// Replaces `pending`, whose new keys are gone, with a reset whose keys
    /// this device holds. The key query that dropped them has been answered
    /// by then; only a later change of the account's devices or identity can
    /// hit the next reset, which then starts over again.
    async fn start_over(&self, pending: &Arc<PendingReset>) -> Result<IdentityResetStep, HubError> {
        if !self.reset.take_if_pending(pending) {
            return Ok(IdentityResetStep::Cancelled);
        }
        Box::pin(self.start_identity_reset()).await
    }

    fn fail(
        &self,
        pending: &Arc<PendingReset>,
        error: HubError,
    ) -> Result<IdentityResetStep, HubError> {
        if !self.reset.take_if_pending(pending) {
            return Ok(IdentityResetStep::Cancelled);
        }
        Err(error)
    }
}
