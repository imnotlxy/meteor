//! Resetting the account's encryption identity: the key backup and secret
//! storage are deleted and new cross-signing keys are uploaded. The upload
//! usually needs the user to authenticate, by a password or an approval in the
//! browser for OAuth accounts, so a reset waits here between the commands
//! that drive it.
//!
//! Every step runs under [`Security::changing_secrets`], and an identity
//! the homeserver accepted only stays if this device still holds its private
//! keys then; otherwise another one replaces it in the same turn. Cancelling
//! hangs up on a request for the approval, which may never be answered. A
//! password that is already on its way is not taken back: if the homeserver
//! accepts the upload, the identity is replaced and the reset is finished.
//!
//! The homeserver may also accept a request that was hung up on, or whose
//! answer got lost, so the private keys of every identity made here stay in
//! the crypto store for as long as the account is on this device, see
//! [`super::kept_identities`].

use super::{driver::CryptoError, kept_identities, pause, security::Security};
use futures_util::StreamExt;
use matrix_sdk_crypto::{
    CrossSigningBootstrapRequests,
    types::{CrossSigningKey, requests::UploadSigningKeysRequest},
    vodozemac::{Ed25519PublicKey, Ed25519SecretKey},
};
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
use tokio::sync::{MutexGuard as ChangingSecrets, Notify, watch};

const RESET_FAILED: &str = "Failed to reset the encryption identity";
/// Where a reset has made its identity and not kept it yet.
pub(super) const IDENTITY_MADE: &str = "crypto.identity_reset.identity_made";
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

    /// Whoever waits on the reset that was pending until now finds out.
    fn replace(&self, pending: Option<Arc<PendingReset>>) {
        let replaced = std::mem::replace(&mut *self.pending(), pending);
        if let Some(replaced) = replaced {
            replaced.nudge.notify_one();
        }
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

pub(super) fn public_key(seed: Option<&str>) -> Option<Ed25519PublicKey> {
    let secret = Ed25519SecretKey::from_base64(seed?).ok()?;
    Some(secret.public_key())
}

/// Whether `seed` is the private half of `uploaded`.
pub(super) fn belongs_to(seed: Option<&str>, uploaded: Option<&CrossSigningKey>) -> bool {
    let uploaded = uploaded
        .and_then(CrossSigningKey::get_first_key_and_id)
        .map(|(_, key)| key);
    matches!((public_key(seed), uploaded), (Some(held), Some(uploaded)) if held == uploaded)
}

/// What a request for the approval tells.
enum Attempt<'a> {
    /// Comes with the turn the upload was sent in, for the reset to finish
    /// in the same one.
    Approved(ChangingSecrets<'a, ()>),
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
        let _changing = self.changing_secrets().await;
        self.reset_identity().await
    }

    /// Under [`Security::changing_secrets`]. An identity whose private keys
    /// were lost while it went up is replaced by another one right away.
    async fn reset_identity(&self) -> Result<IdentityResetStep, HubError> {
        loop {
            self.disable_and_delete_backup()
                .await
                .map_err(|error| error.to_hub(RESET_FAILED))?;
            self.disable_secret_storage()
                .await
                .map_err(|error| error.to_hub(RESET_FAILED))?;
            let upload = self.new_identity().await?;
            match self.upload_identity(&upload, None).await {
                Ok(()) if self.holds(&upload).await => return self.finish_upload(&upload).await,
                Ok(()) => {}
                Err(error) => return self.challenge(upload, error),
            }
        }
    }

    async fn new_identity(&self) -> Result<Upload, HubError> {
        let guard = self.driver.guard_between_syncs().await.map_err(failed)?;
        // A key query answered before the new identity is kept would drop
        // its private keys, as the homeserver still has another one.
        let settled = self.driver.identities_settled().await;
        let CrossSigningBootstrapRequests {
            upload_signing_keys_req,
            upload_keys_req,
            upload_signatures_req,
        } = guard.bootstrap_cross_signing(true).await.map_err(failed)?;
        pause::at(IDENTITY_MADE).await;
        kept_identities::keep_new_identity(&guard, &upload_signing_keys_req)
            .await
            .map_err(failed)?;
        drop(settled);
        drop(guard);
        if let Some(request) = upload_keys_req {
            self.outgoing.send(request).await.map_err(failed)?;
        }
        Ok(Upload {
            signing_keys: upload_signing_keys_req,
            signatures: upload_signatures_req,
        })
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
        self.reset.replace(Some(Arc::new(PendingReset {
            upload,
            uiaa: StdMutex::new(uiaa),
            oauth_session,
            nudge: Notify::new(),
            idle: watch::Sender::new(false),
        })));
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
        let _changing = self.changing_secrets().await;
        loop {
            let pending = self.reset.current()?;
            let step = if self.holds(&pending.upload).await {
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
        let mut keys_lost = pin!(self.new_keys_lost(&pending.upload));
        let account_ended = self.tasks.token();
        loop {
            pending.idle.send_replace(false);
            let attempt = tokio::select! {
                attempt = self.ask_for_approval(&pending, auth.clone()) => Some(attempt),
                () = pending.nudge.notified() => None,
                () = &mut keys_lost => return self.start_over_in_turn(&pending).await,
                () = account_ended.cancelled() => return Ok(IdentityResetStep::Cancelled),
            };
            match attempt {
                Some(Attempt::Approved(_changing)) => return self.conclude(&pending).await,
                Some(Attempt::NotYet) | None => {}
                Some(Attempt::ConnectionFailed) => {
                    pending.idle.send_replace(true);
                    tokio::select! {
                        () = pending.nudge.notified() => {}
                        () = &mut keys_lost => return self.start_over_in_turn(&pending).await,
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

    async fn ask_for_approval(
        &self,
        pending: &PendingReset,
        auth: Option<AuthData>,
    ) -> Attempt<'_> {
        let changing = self.changing_secrets().await;
        match self.upload_identity(&pending.upload, auth).await {
            Ok(()) => Attempt::Approved(changing),
            Err(error) if error.uiaa().is_some() => {
                drop(changing);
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
        self.reset.replace(None);
    }

    /// Goes on from an upload the homeserver accepted, which a reset
    /// cancelled in the meantime no longer undoes.
    async fn conclude(&self, pending: &Arc<PendingReset>) -> Result<IdentityResetStep, HubError> {
        if !self.holds(&pending.upload).await {
            return self.start_over(pending).await;
        }
        self.reset.take_if_pending(pending);
        self.finish_upload(&pending.upload).await
    }

    /// Whether the private keys this device holds are those of the identity
    /// `upload` carries, each of the three. While the homeserver waits for
    /// authentication it still serves the old identity, and a key query in
    /// that window makes the crypto store drop the new private keys as stale:
    /// after another of the user's devices signed in, or once the homeserver
    /// tells of the identity a previous reset uploaded. Recovering or a
    /// verification may then bring in the keys of the old identity, which
    /// are as complete as the lost ones were.
    async fn holds(&self, upload: &Upload) -> bool {
        let machine = self.driver.machine();
        let Ok(Some(held)) = machine.export_cross_signing_keys().await else {
            return false;
        };
        let uploaded = &upload.signing_keys;
        [
            (&held.master_key, &uploaded.master_key),
            (&held.self_signing_key, &uploaded.self_signing_key),
            (&held.user_signing_key, &uploaded.user_signing_key),
        ]
        .into_iter()
        .all(|(seed, uploaded)| belongs_to(seed.as_deref(), uploaded.as_ref()))
    }

    /// Resolves once the private keys of `upload` are gone; uploading it then
    /// would only give the account an identity no device holds.
    async fn new_keys_lost(&self, upload: &Upload) {
        let machine = self.driver.machine();
        let mut updates = pin!(machine.store().user_identities_stream());
        while self.holds(upload).await {
            if updates.next().await.is_none() {
                return std::future::pending().await;
            }
        }
    }

    /// Replaces `pending`, whose new keys are gone, with a reset whose keys
    /// this device holds, under [`Security::changing_secrets`]. The key query
    /// that dropped them has been answered by then; only a later change of
    /// the account's devices or identity can hit the next reset, which then
    /// starts over again.
    async fn start_over(&self, pending: &Arc<PendingReset>) -> Result<IdentityResetStep, HubError> {
        if !self.reset.take_if_pending(pending) {
            return Ok(IdentityResetStep::Cancelled);
        }
        Box::pin(self.reset_identity()).await
    }

    async fn start_over_in_turn(
        &self,
        pending: &Arc<PendingReset>,
    ) -> Result<IdentityResetStep, HubError> {
        let _changing = self.changing_secrets().await;
        self.start_over(pending).await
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
