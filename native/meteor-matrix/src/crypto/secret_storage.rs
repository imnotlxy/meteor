//! Secret storage (4S): the private keys of the account, encrypted with the
//! recovery key and kept in account data, which is how a new device gets them
//! without another device being online.

use super::{
    account_data::AccountData,
    driver::{CryptoError, CryptoGuard},
    security::Security,
    security_error::SecurityError,
};
use matrix_sdk_crypto::{secret_storage::SecretStorageKey, store::types::CrossSigningKeyExport};
use ruma::{
    events::{
        EventContentFromType, GlobalAccountDataEventType,
        secret::request::SecretName,
        secret_storage::{
            default_key::SecretStorageDefaultKeyEventContent, key::SecretStorageKeyEventContent,
            secret::SecretEventContent,
        },
    },
    serde::Raw,
};
use serde::Deserialize;
use zeroize::Zeroize;

#[derive(Deserialize)]
struct DefaultKey {
    key: String,
}

/// Secret storage has no way to be deleted, so an empty default key event is
/// how it is turned off. Anything unreadable counts the same.
pub(super) async fn is_enabled(data: &AccountData) -> Result<bool, SecurityError> {
    let event = data
        .fetch(GlobalAccountDataEventType::SecretStorageDefaultKey)
        .await?;
    Ok(event.is_some_and(|raw| raw.deserialize_as_unchecked::<DefaultKey>().is_ok()))
}

/// Secret storage opened with its key.
pub(super) struct SecretStore {
    data: AccountData,
    key: SecretStorageKey,
}

impl SecretStore {
    /// `recovery_key` is the key or the passphrase it came from.
    pub(super) async fn open(data: AccountData, recovery_key: &str) -> Result<Self, SecurityError> {
        let default_key = data
            .fetch(GlobalAccountDataEventType::SecretStorageDefaultKey)
            .await?
            .ok_or(SecurityError::MissingKeyInfo)?
            .deserialize_as_unchecked::<DefaultKey>()
            .map_err(|_| SecurityError::MissingKeyInfo)?;
        let event_type = GlobalAccountDataEventType::SecretStorageKey(default_key.key);
        let description = data
            .fetch(event_type.clone())
            .await?
            .ok_or(SecurityError::MissingKeyInfo)?;
        let content =
            SecretStorageKeyEventContent::from_parts(&event_type.to_string(), description.json())?;
        let key = SecretStorageKey::from_account_data(recovery_key, content)?;
        Ok(Self { data, key })
    }

    /// Makes a new key the default one, after everything this device holds
    /// has moved under it: other devices must not find a default key that
    /// opens nothing.
    pub(super) async fn create(
        data: AccountData,
        security: &Security,
    ) -> Result<Self, SecurityError> {
        let key = SecretStorageKey::new();
        data.set(key.event_type(), key.event_content()).await?;
        let store = Self { data, key };
        store.export_secrets(security).await?;
        let default_key = SecretStorageDefaultKeyEventContent::new(store.key.key_id().to_owned());
        store
            .data
            .set(
                GlobalAccountDataEventType::SecretStorageDefaultKey,
                &default_key,
            )
            .await?;
        Ok(store)
    }

    pub(super) fn recovery_key(&self) -> String {
        self.key.to_base58()
    }

    async fn secret(&self, name: &SecretName) -> Result<Option<String>, SecurityError> {
        let event_type = GlobalAccountDataEventType::from(name.clone());
        let fetched = self.data.fetch(event_type).await;
        let fetched = fetched.map_err(|source| SecurityError::Fetch {
            name: name.clone(),
            source: Box::new(source),
        })?;
        let Some(raw) = fetched else {
            return Ok(None);
        };
        let mut content = raw
            .deserialize_as_unchecked::<SecretEventContent>()
            .map_err(|error| import_failure(name, error))?;
        let Some(encrypted) = content.encrypted.remove(self.key.key_id()) else {
            return Ok(None);
        };
        let encrypted = encrypted
            .deserialize_as()
            .map_err(|error| import_failure(name, error))?;
        let decrypted = self
            .key
            .decrypt(&encrypted, name)
            .map_err(|error| import_failure(name, error))?;
        let secret = String::from_utf8(decrypted).map_err(|error| import_failure(name, error))?;
        Ok(Some(secret))
    }

    /// Adds this key's copy of the secret to those other keys may have made.
    async fn put_secret(&self, name: &SecretName, secret: &str) -> Result<(), SecurityError> {
        let event_type = GlobalAccountDataEventType::from(name.clone());
        let existing = self.data.fetch(event_type.clone()).await?;
        let mut content = existing
            .and_then(|raw| raw.deserialize_as_unchecked::<SecretEventContent>().ok())
            .unwrap_or_else(|| SecretEventContent::new(Default::default()));
        let encrypted = self.key.encrypt(secret.as_bytes().to_vec(), name);
        content
            .encrypted
            .insert(self.key.key_id().to_owned(), Raw::new(&encrypted)?.cast());
        self.data.set(event_type, &content).await?;
        Ok(())
    }

    async fn cross_signing_keys(&self) -> Result<CrossSigningKeyExport, SecurityError> {
        let mut export = CrossSigningKeyExport::default();
        export.master_key = self.secret(&SecretName::CrossSigningMasterKey).await?;
        export.self_signing_key = self.secret(&SecretName::CrossSigningSelfSigningKey).await?;
        export.user_signing_key = self.secret(&SecretName::CrossSigningUserSigningKey).await?;
        Ok(export)
    }

    /// Takes in what secret storage holds, which verifies this device.
    pub(super) async fn import_secrets(&self, security: &Security) -> Result<(), SecurityError> {
        let export = self.cross_signing_keys().await?;
        let own_user = security.driver.machine().user_id().to_owned();
        security
            .outgoing
            .query_users([&*own_user].into_iter())
            .await?;
        let guard = security.driver.guard().await?;
        let status = guard.import_cross_signing_keys(export).await?;
        if status.has_self_signing {
            sign_own_device(security, guard).await?;
            security
                .outgoing
                .query_users([&*own_user].into_iter())
                .await?;
        }
        security.driver.update_own_verification().await;
        self.enable_backup_with_stored_key(security).await
    }

    async fn enable_backup_with_stored_key(
        &self,
        security: &Security,
    ) -> Result<(), SecurityError> {
        match self.secret(&SecretName::RecoveryKey).await {
            Ok(Some(mut secret)) => {
                let enabled = security.enable_backup_with_key(&secret).await;
                secret.zeroize();
                enabled.map(|_| ())
            }
            Ok(None) => Ok(()),
            Err(_) => Err(SecurityError::MissingBackupKey),
        }
    }

    /// Puts what this device holds into secret storage.
    pub(super) async fn export_secrets(&self, security: &Security) -> Result<(), SecurityError> {
        let machine = security.driver.machine();
        if let Some(keys) = machine.export_cross_signing_keys().await? {
            let secrets = [
                (SecretName::CrossSigningMasterKey, &keys.master_key),
                (
                    SecretName::CrossSigningUserSigningKey,
                    &keys.user_signing_key,
                ),
                (
                    SecretName::CrossSigningSelfSigningKey,
                    &keys.self_signing_key,
                ),
            ];
            for (name, secret) in secrets {
                if let Some(secret) = secret {
                    self.put_secret(&name, secret).await?;
                }
            }
        }
        let backup_keys = machine.backup_machine().get_backup_keys().await?;
        if let Some(key) = backup_keys.decryption_key {
            let mut secret = key.to_base64();
            let stored = self.put_secret(&SecretName::RecoveryKey, &secret).await;
            secret.zeroize();
            stored?;
        }
        Ok(())
    }
}

fn import_failure(name: &SecretName, error: impl std::fmt::Display) -> SecurityError {
    SecurityError::Import {
        name: name.clone(),
        reason: error.to_string(),
    }
}

pub(super) async fn sign_own_device(
    security: &Security,
    guard: CryptoGuard,
) -> Result<(), SecurityError> {
    let device = guard
        .get_device(guard.user_id(), guard.device_id(), None)
        .await?;
    let Some(device) = device else {
        return Ok(());
    };
    let request = device
        .verify()
        .await
        .map_err(|error| SecurityError::Import {
            name: SecretName::CrossSigningSelfSigningKey,
            reason: error.to_string(),
        })?;
    drop(guard);
    let response = security.net.send(request).await?;
    if !response.failures.is_empty() {
        return Err(CryptoError::SignaturesRefused(response.failures).into());
    }
    Ok(())
}
