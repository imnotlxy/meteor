//! What an account does once on the way up: making itself known to the server
//! and to other users.

use super::{
    driver::{CryptoDriver, CryptoError},
    outgoing::{OutgoingRequests, query_keys},
};
use matrix_sdk_crypto::CrossSigningBootstrapRequests;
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

/// Whether the account's owner signed this device.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OwnVerification {
    Unknown,
    Verified,
    Unverified,
}

impl CryptoDriver {
    /// Puts the keys of a device that just signed in on the server, so that
    /// other devices see an encrypted device from the very first sync on.
    pub async fn upload_device_keys(&self, net: &Net) -> Result<(), CryptoError> {
        let Some((request_id, request)) = self.guard().await?.upload_device_keys().await? else {
            return Ok(());
        };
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

    /// Reads off the store whether this device is verified.
    pub async fn update_own_verification(&self) {
        let machine = self.machine();
        let verification = match machine
            .get_device(machine.user_id(), machine.device_id(), None)
            .await
        {
            Ok(Some(device)) if device.is_cross_signed_by_owner() => OwnVerification::Verified,
            Ok(Some(_)) => OwnVerification::Unverified,
            Ok(None) | Err(_) => OwnVerification::Unknown,
        };
        self.inner.verification.send_replace(verification);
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
        } = self.guard().await?.bootstrap_cross_signing(false).await?;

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
        upload_signatures(net, upload_signatures_req).await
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
        let guard = self.guard().await?;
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
        upload_signatures(net, upload_signatures_req).await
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
