//! What an account does once on the way up: making itself known to the server
//! and to other users.

use super::{
    driver::{CryptoDriver, CryptoError},
    outgoing::{OutgoingRequests, query_keys},
    pause,
};
use matrix_sdk_crypto::{CrossSigningBootstrapRequests, types::SecretsBundle};
use meteor_faults::crash_point;
use meteor_net::{Net, SendOptions};
use ruma::{
    api::client::{
        keys::{upload_signatures, upload_signing_keys},
        uiaa::AuthData,
    },
    encryption::CrossSigningKey,
    serde::Raw,
};
use std::collections::BTreeMap;

pub(super) const QUEUED_BEHIND_A_READ: &str = "crypto.own_verification.queued";
pub(super) const READ_THE_OWN_DEVICE: &str = "crypto.own_verification.read";

/// Whether the account's owner signed this device.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OwnVerification {
    Unknown,
    Verified,
    Unverified,
}

impl CryptoDriver {
    /// What makes another device of this account a verified one: the private
    /// cross-signing keys, and the key of the backup where there is one.
    /// `None` on a device that doesn't hold all of the former.
    pub async fn login_secrets(&self) -> Option<SecretsBundle> {
        self.machine().store().export_secrets_bundle().await.ok()
    }

    /// Takes over what a device of this account handed to the login, before
    /// this device's keys go up, so that they go up signed.
    pub async fn import_login_secrets(&self, secrets: &SecretsBundle) -> Result<(), CryptoError> {
        let guard = self.guard_between_syncs().await?;
        guard.store().import_secrets_bundle(secrets).await?;
        Ok(())
    }

    /// Puts the keys of a device that just signed in on the server, so that
    /// other devices see an encrypted device from the very first sync on.
    pub async fn upload_device_keys(&self, net: &Net) -> Result<(), CryptoError> {
        let guard = self.guard_between_syncs().await?;
        let Some((request_id, request)) = guard.upload_device_keys().await? else {
            return Ok(());
        };
        drop(guard);
        let response = net
            .send_with(request, SendOptions::until_cancelled())
            .await?;
        let guard = self.guard().await?;
        guard.mark_request_as_sent(&request_id, &response).await?;
        let (request_id, request) = guard.query_keys_for_users([guard.user_id()]);
        drop(guard);
        query_keys(self, net, &request_id, request.device_keys, None).await?;
        Ok(())
    }

    /// Reads off the store whether this device is verified, and whether this
    /// device trusts the identity that signed it.
    pub async fn update_own_verification(&self) {
        // One read after another, each published before the next starts: a
        // read that began before the identity became trusted would otherwise
        // publish after one that saw it, and the trust it took back would be
        // all a follower ever sees of it.
        let _serialized = match self.inner.own_reads.try_lock() {
            Ok(serialized) => serialized,
            Err(_) => {
                pause::at(QUEUED_BEHIND_A_READ).await;
                self.inner.own_reads.lock().await
            }
        };
        let machine = self.machine();
        let device = machine
            .get_device(machine.user_id(), machine.device_id(), None)
            .await;
        drop(machine);
        let (verification, trusted) = match device {
            Ok(Some(device)) if device.is_cross_signed_by_owner() => (
                OwnVerification::Verified,
                Some(device.is_cross_signing_trusted()),
            ),
            Ok(Some(_)) => (OwnVerification::Unverified, Some(false)),
            Ok(None) | Err(_) => (OwnVerification::Unknown, None),
        };
        pause::at(READ_THE_OWN_DEVICE).await;
        self.inner.verification.send_replace(verification);
        self.inner
            .own_trust
            .send_if_modified(|known| std::mem::replace(known, trusted) != trusted);
    }

    /// Creates a cross-signing identity for an account that has none, without
    /// which other users can't verify it, and finishes one that a crash or a
    /// failure left half uploaded. `auth` answers the server's user-interactive
    /// auth where a password is at hand. Without it, this relies on the server
    /// letting the first upload through, and a refusal is
    /// [`meteor_net::NetError::Uiaa`].
    pub async fn bootstrap_cross_signing_if_needed(
        &self,
        net: &Net,
        outgoing: &OutgoingRequests,
        auth: Option<AuthData>,
    ) -> Result<(), CryptoError> {
        // Asking the server rather than the machine: the machine saves a new
        // identity before it is uploaded, so what it knows says nothing about
        // how far the upload got.
        let machine = self.machine();
        let own_user = machine.user_id().to_owned();
        let (request_id, request) = machine.query_keys_for_users([&*own_user]);
        drop(machine);
        let known = query_keys(self, net, &request_id, request.device_keys, None).await?;

        match known.master_keys.get(&own_user) {
            Some(on_server) => self.finish_upload(net, outgoing, on_server).await,
            None => self.upload_identity(net, outgoing, auth).await,
        }
    }

    async fn upload_identity(
        &self,
        net: &Net,
        outgoing: &OutgoingRequests,
        auth: Option<AuthData>,
    ) -> Result<(), CryptoError> {
        let CrossSigningBootstrapRequests {
            upload_signing_keys_req,
            upload_keys_req,
            upload_signatures_req,
        } = self
            .guard_between_syncs()
            .await?
            .bootstrap_cross_signing(false)
            .await?;

        let mut upload = upload_signing_keys::v3::Request::new();
        upload.auth = auth;
        upload.master_key = upload_signing_keys_req.master_key.map(|key| key.to_raw());
        upload.self_signing_key = upload_signing_keys_req
            .self_signing_key
            .map(|key| key.to_raw());
        upload.user_signing_key = upload_signing_keys_req
            .user_signing_key
            .map(|key| key.to_raw());

        if let Some(request) = upload_keys_req {
            outgoing.send(request).await?;
        }
        net.send_with(upload, SendOptions::until_cancelled())
            .await?;
        crash_point!("crypto.bootstrap.keys.after");
        upload_signatures(net, upload_signatures_req).await?;
        self.learn_own_signature(net).await;
        Ok(())
    }

    /// The machine takes this device as signed only once the server says so,
    /// which sync would only tell with its next answer, as late as the end of
    /// a long poll. Only that earlier: should asking fail, sync still tells,
    /// and the bootstrap, whose uploads all went through, stays a success.
    async fn learn_own_signature(&self, net: &Net) {
        let machine = self.machine();
        let (request_id, request) = machine.query_keys_for_users([machine.user_id()]);
        drop(machine);
        if let Err(error) = query_keys(self, net, &request_id, request.device_keys, None).await {
            eprintln!("meteor: asking whether this device is signed now failed: {error}");
        }
    }

    /// The server has an identity. If it is the one this device holds the
    /// private keys of and this device isn't signed yet, the upload stopped
    /// half way. Any other identity is someone else's to deal with.
    async fn finish_upload(
        &self,
        net: &Net,
        outgoing: &OutgoingRequests,
        on_server: &Raw<CrossSigningKey>,
    ) -> Result<(), CryptoError> {
        let guard = self.guard_between_syncs().await?;
        // Checked first because without private keys, the machine would answer
        // the bootstrap below by making up new ones.
        let status = guard.cross_signing_status().await;
        if !status.has_master || !status.has_self_signing {
            return Ok(());
        }
        let own_device = guard
            .get_device(guard.user_id(), guard.device_id(), None)
            .await?;
        if own_device.is_some_and(|device| device.is_cross_signed_by_owner()) {
            return Ok(());
        }

        let CrossSigningBootstrapRequests {
            upload_signing_keys_req,
            upload_keys_req,
            upload_signatures_req,
        } = guard.bootstrap_cross_signing(false).await?;
        drop(guard);
        let local = upload_signing_keys_req.master_key.map(|key| key.to_raw());
        if !local.is_some_and(|local| same_key(&local, on_server)) {
            return Ok(());
        }

        if let Some(request) = upload_keys_req {
            outgoing.send(request).await?;
        }
        upload_signatures(net, upload_signatures_req).await?;
        self.learn_own_signature(net).await;
        Ok(())
    }
}

fn same_key(left: &Raw<CrossSigningKey>, right: &Raw<CrossSigningKey>) -> bool {
    let keys = |key: &Raw<CrossSigningKey>| key.get_field::<BTreeMap<String, String>>("keys");
    matches!((keys(left), keys(right)), (Ok(Some(left)), Ok(Some(right))) if left == right)
}

async fn upload_signatures(
    net: &Net,
    request: upload_signatures::v3::Request,
) -> Result<(), CryptoError> {
    let response = net
        .send_with(request, SendOptions::until_cancelled())
        .await?;
    if response.failures.is_empty() {
        Ok(())
    } else {
        Err(CryptoError::SignaturesRefused(response.failures))
    }
}
