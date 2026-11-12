//! The identities resets made, kept for as long as the account is on this
//! device. A request that uploads one may be hung up on, or lose its answer,
//! and still be accepted later, when this device holds the keys of another
//! reset or none at all: the account would have an identity nobody has the
//! private keys of. So each identity stays in the crypto store from before
//! its first upload, and the one the homeserver turns out to have is taken
//! up again.
//!
//! Nothing tells that a request hung up on will never arrive, and neither
//! that the homeserver gets to requests in the order they were sent: it may
//! take an identity after a later one of this device, or after one from
//! elsewhere. So none is let go of before the crypto store goes, with the
//! account.
//!
//! What the homeserver has is only what a key query answered, never what
//! the machine stores as the own identity, which a reset replaces before
//! anything is uploaded.

use super::{
    driver::{CryptoError, CryptoGuard},
    identity_reset::belongs_to,
    pause,
    secret_storage::sign_own_device,
    security::Security,
    security_error::SecurityError,
};
use matrix_sdk_crypto::{
    OlmMachine, store::types::CrossSigningKeyExport, types::requests::UploadSigningKeysRequest,
    vodozemac::Ed25519PublicKey,
};
use ruma::{UserId, api::client::keys::get_keys};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use tokio::sync::watch;
use zeroize::Zeroize;

const KEPT_IDENTITIES: &str = "meteor.identity_reset.kept";
/// Where the account has nothing to settle before a key query tells more.
pub(super) const NOTHING_TO_SETTLE: &str = "crypto.kept_identities.nothing_to_settle";

/// The private keys of one identity, as the machine exports them.
#[derive(Serialize, Deserialize)]
struct KeptIdentity {
    master_key: String,
    self_signing_key: String,
    user_signing_key: String,
}

impl Drop for KeptIdentity {
    fn drop(&mut self) {
        self.master_key.zeroize();
        self.self_signing_key.zeroize();
        self.user_signing_key.zeroize();
    }
}

impl KeptIdentity {
    fn of(export: CrossSigningKeyExport) -> Option<Self> {
        Some(Self {
            master_key: export.master_key.clone()?,
            self_signing_key: export.self_signing_key.clone()?,
            user_signing_key: export.user_signing_key.clone()?,
        })
    }

    fn export(&self) -> CrossSigningKeyExport {
        let mut export = CrossSigningKeyExport::default();
        export.master_key = Some(self.master_key.clone());
        export.self_signing_key = Some(self.self_signing_key.clone());
        export.user_signing_key = Some(self.user_signing_key.clone());
        export
    }

    fn master_key(&self) -> Option<Ed25519PublicKey> {
        super::identity_reset::public_key(Some(&self.master_key))
    }

    fn is_private_half_of(&self, upload: &UploadSigningKeysRequest) -> bool {
        [
            (&self.master_key, &upload.master_key),
            (&self.self_signing_key, &upload.self_signing_key),
            (&self.user_signing_key, &upload.user_signing_key),
        ]
        .into_iter()
        .all(|(seed, uploaded)| belongs_to(Some(seed), uploaded.as_ref()))
    }

    async fn is_held_by(&self, machine: &OlmMachine) -> bool {
        let Ok(Some(held)) = machine.export_cross_signing_keys().await else {
            return false;
        };
        held.master_key.as_deref() == Some(&*self.master_key)
            && held.self_signing_key.as_deref() == Some(&*self.self_signing_key)
            && held.user_signing_key.as_deref() == Some(&*self.user_signing_key)
    }
}

/// Oldest first.
#[derive(Default, Serialize, Deserialize)]
#[serde(transparent)]
struct KeptIdentities(Vec<KeptIdentity>);

impl KeptIdentities {
    async fn read(machine: &OlmMachine) -> Result<Self, CryptoError> {
        let stored = machine.store().get_custom_value(KEPT_IDENTITIES).await?;
        Ok(match stored {
            Some(bytes) => serde_json::from_slice(&bytes)?,
            None => Self::default(),
        })
    }

    async fn write(&self, guard: &CryptoGuard) -> Result<(), CryptoError> {
        let mut bytes = serde_json::to_vec(self)?;
        let written = guard
            .store()
            .set_custom_value(KEPT_IDENTITIES, bytes.clone())
            .await;
        bytes.zeroize();
        Ok(written?)
    }

    fn with_master_key(&self, master_key: Ed25519PublicKey) -> Option<&KeptIdentity> {
        self.0
            .iter()
            .find(|kept| kept.master_key() == Some(master_key))
    }
}

/// The master key a key query answered for `user`, `None` for an account
/// without an identity.
pub(super) fn master_key_of(
    response: &get_keys::v3::Response,
    user: &UserId,
) -> Option<Ed25519PublicKey> {
    let keys = response
        .master_keys
        .get(user)?
        .get_field::<BTreeMap<String, String>>("keys")
        .ok()??;
    Ed25519PublicKey::from_base64(keys.values().next()?).ok()
}

/// Keeps the identity `guard`'s machine just made, which `upload` is to
/// take to the homeserver. One the machine no longer holds all of must not
/// go up: nothing would be left to take it up again with.
pub(super) async fn keep_new_identity(
    guard: &CryptoGuard,
    upload: &UploadSigningKeysRequest,
) -> Result<(), CryptoError> {
    let identity = guard
        .export_cross_signing_keys()
        .await?
        .and_then(KeptIdentity::of)
        .filter(|identity| identity.is_private_half_of(upload))
        .ok_or(CryptoError::NewIdentityNotHeld)?;
    let mut kept = KeptIdentities::read(guard).await?;
    kept.0.push(identity);
    kept.write(guard).await
}

/// Makes an identity the way a reset does, up to its upload.
#[cfg(test)]
pub(crate) async fn new_identity_kept(driver: &super::driver::CryptoDriver) {
    let guard = match driver.guard_between_syncs().await {
        Ok(guard) => guard,
        Err(error) => panic!("the crypto store is not this device's: {error}"),
    };
    let made = match guard.bootstrap_cross_signing(true).await {
        Ok(made) => made,
        Err(error) => panic!("the identity was not made: {error}"),
    };
    let kept = keep_new_identity(&guard, &made.upload_signing_keys_req).await;
    assert!(kept.is_ok(), "{kept:?}");
}

/// Whether the identity with the master key `master_key`, in base64, is
/// kept.
#[cfg(test)]
pub(super) async fn keeps(machine: &OlmMachine, master_key: &str) -> bool {
    let master_key = Ed25519PublicKey::from_base64(master_key).ok();
    match KeptIdentities::read(machine).await {
        Ok(kept) => kept.0.iter().any(|kept| kept.master_key() == master_key),
        Err(error) => panic!("the kept identities are unreadable: {error}"),
    }
}

#[cfg(test)]
pub(crate) async fn kept_identities(machine: &OlmMachine) -> usize {
    match KeptIdentities::read(machine).await {
        Ok(kept) => kept.0.len(),
        Err(error) => panic!("the kept identities are unreadable: {error}"),
    }
}

impl Security {
    /// Takes up again the kept identity the homeserver last said the
    /// account has, where this device no longer holds its keys or is not
    /// signed by it.
    ///
    /// A reset still pending finds its keys gone when another identity got
    /// in, and starts over as with any other loss. Without one the account
    /// stays with the identity the user approved in the browser, as after a
    /// reset that ran to its end.
    pub(super) async fn settle_kept_identities(&self) -> Result<(), SecurityError> {
        let Some(Some(on_server)) = self.own_master_key_on_server() else {
            return Ok(());
        };
        let _changing = self.secret_changes().lock().await;
        let kept = KeptIdentities::read(&self.driver.machine()).await?;
        let Some(identity) = kept.with_master_key(on_server) else {
            return Ok(());
        };
        if self.take_up(identity, on_server).await? {
            self.status_changed();
        }
        Ok(())
    }

    /// Whether anything had to be done for this device to hold `identity`
    /// and be signed by it.
    async fn take_up(
        &self,
        identity: &KeptIdentity,
        on_server: Ed25519PublicKey,
    ) -> Result<bool, SecurityError> {
        let own_user = self.driver.machine().user_id().to_owned();
        let held = identity.is_held_by(&self.driver.machine()).await;
        if !held {
            // The machine only takes keys that fit the identity it stores,
            // which may be the one of a reset made since the key query.
            self.outgoing.query_users([&*own_user].into_iter()).await?;
            // An answer that tells of another one settles in its own turn.
            if self.own_master_key_on_server() != Some(Some(on_server)) {
                return Ok(false);
            }
            let guard = self.driver.guard().await?;
            guard.import_cross_signing_keys(identity.export()).await?;
        }
        let signed = self.own_device_is_signed().await?;
        if !signed {
            sign_own_device(self, self.driver.guard().await?).await?;
        }
        let taken_up = !held || !signed;
        if taken_up {
            // Also publishes what became of this device's verification.
            self.outgoing.query_users([&*own_user].into_iter()).await?;
        }
        Ok(taken_up)
    }

    async fn own_device_is_signed(&self) -> Result<bool, SecurityError> {
        let guard = self.driver.guard().await?;
        let own_device = guard
            .get_device(guard.user_id(), guard.device_id(), None)
            .await?;
        Ok(own_device.is_some_and(|device| device.is_cross_signed_by_owner()))
    }

    /// Runs until the account ends.
    pub(super) async fn keep_kept_identities_settled(&self) {
        let mut answers = self.own_master_keys_on_server();
        // The homeserver may have taken one in while the app was not running.
        if let Err(error) = self.ask_for_own_identity_if_any_is_kept().await {
            eprintln!("meteor: asking for the own identity failed: {error}");
        }
        loop {
            if !matches!(answers.has_changed(), Ok(true)) {
                pause::at(NOTHING_TO_SETTLE).await;
            }
            if answers.changed().await.is_err() {
                return;
            }
            self.settle_what_was_answered(&mut answers).await;
        }
    }

    /// Settles until the homeserver tells of no other identity than the one
    /// just settled. The key queries of settling are no news, and neither a
    /// failure nor an identity that could not be taken up is tried again
    /// before a key query made for something else answers: after a sync
    /// told of changed devices, or for what the user does.
    async fn settle_what_was_answered(
        &self,
        answers: &mut watch::Receiver<Option<Option<Ed25519PublicKey>>>,
    ) {
        loop {
            let settling = *answers.borrow_and_update();
            if let Err(error) = self.settle_kept_identities().await {
                eprintln!("meteor: settling the kept identities failed: {error}");
            }
            if *answers.borrow_and_update() == settling {
                return;
            }
        }
    }

    async fn ask_for_own_identity_if_any_is_kept(&self) -> Result<(), SecurityError> {
        let machine = self.driver.machine();
        if KeptIdentities::read(&machine).await?.0.is_empty() {
            return Ok(());
        }
        let own_user = machine.user_id().to_owned();
        drop(machine);
        self.outgoing.query_users([&*own_user].into_iter()).await?;
        Ok(())
    }
}
