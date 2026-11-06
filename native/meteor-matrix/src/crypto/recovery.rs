//! Recovery: the state of secret storage and turning it on, as the settings
//! page shows it. Being enabled means that a new device can get everything
//! from the server with the recovery key alone.

use super::{
    account_data::{BACKUP_DISABLED, KEY_BACKUP},
    secret_storage::{self, SecretStore},
    security::Security,
    security_error::SecurityError,
};
use meteor_dto::RecoveryStateData;
use ruma::events::GlobalAccountDataEventType;
use serde::Deserialize;
use serde_json::json;
use tokio::sync::{Mutex, Notify, watch};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum RecoveryState {
    #[default]
    Unknown,
    Enabled,
    Disabled,
    Incomplete,
}

impl From<RecoveryState> for RecoveryStateData {
    fn from(state: RecoveryState) -> Self {
        match state {
            RecoveryState::Unknown => Self::Unknown,
            RecoveryState::Enabled => Self::Enabled,
            RecoveryState::Disabled => Self::Disabled,
            RecoveryState::Incomplete => Self::Incomplete,
        }
    }
}

/// The recovery side of [`Security`].
pub(super) struct RecoverySide {
    pub(super) state: watch::Sender<RecoveryState>,
    pub(super) recheck: Notify,
    /// Held by what writes secret storage: the writes are read-modify-write.
    pub(super) modifying: Mutex<()>,
}

impl Default for RecoverySide {
    fn default() -> Self {
        Self {
            state: watch::Sender::new(RecoveryState::Unknown),
            recheck: Notify::new(),
            modifying: Mutex::default(),
        }
    }
}

#[derive(Deserialize)]
struct KeyBackupContent {
    enabled: bool,
}

#[derive(Deserialize)]
struct BackupDisabledContent {
    disabled: bool,
}

impl Security {
    pub fn recovery_state(&self) -> RecoveryState {
        *self.recovery.state.borrow()
    }

    pub fn recovery_states(&self) -> watch::Receiver<RecoveryState> {
        self.recovery.state.subscribe()
    }

    /// Gets the state looked at again, which something may have changed.
    pub(crate) fn recheck_recovery(&self) {
        self.recovery.recheck.notify_one();
    }

    async fn backups_marked_as_disabled(&self) -> Result<bool, SecurityError> {
        let data = self.account_data();
        let key_backup = data
            .fetch(GlobalAccountDataEventType::from(KEY_BACKUP))
            .await?;
        if let Some(raw) = key_backup {
            let content = raw.deserialize_as_unchecked::<KeyBackupContent>();
            return Ok(content.is_ok_and(|content| !content.enabled));
        }
        let disabled = data
            .fetch(GlobalAccountDataEventType::from(BACKUP_DISABLED))
            .await?;
        Ok(disabled.is_some_and(|raw| {
            raw.deserialize_as_unchecked::<BackupDisabledContent>()
                .is_ok_and(|content| content.disabled)
        }))
    }

    async fn all_known_secrets_available(&self) -> Result<bool, SecurityError> {
        let status = self.driver.machine().cross_signing_status().await;
        if !status.is_complete() {
            return Ok(false);
        }
        if self.backup_is_enabled().await {
            return Ok(true);
        }
        self.backups_marked_as_disabled().await
    }

    async fn check_recovery_state(&self) -> Result<RecoveryState, SecurityError> {
        if !secret_storage::is_enabled(&self.account_data()).await? {
            return Ok(RecoveryState::Disabled);
        }
        Ok(match self.all_known_secrets_available().await? {
            true => RecoveryState::Enabled,
            false => RecoveryState::Incomplete,
        })
    }

    pub(super) async fn update_recovery_state(&self) -> Result<(), SecurityError> {
        let state = self.check_recovery_state().await?;
        self.recovery.state.send_if_modified(|current| {
            let changed = *current != state;
            *current = state;
            changed
        });
        Ok(())
    }

    async fn mark_backup_as_enabled(&self) -> Result<(), SecurityError> {
        let data = self.account_data();
        data.set(
            GlobalAccountDataEventType::from(KEY_BACKUP),
            &json!({ "enabled": true }),
        )
        .await?;
        data.set(
            GlobalAccountDataEventType::from(BACKUP_DISABLED),
            &json!({ "disabled": false }),
        )
        .await?;
        Ok(())
    }

    /// Sets up a backup and secret storage. Returns the new recovery key.
    pub async fn enable_recovery(&self) -> Result<String, SecurityError> {
        let _modifying = self.recovery.modifying.lock().await;
        if !self.backup_is_enabled().await {
            if self.refresh_backup_existence().await? {
                return Err(SecurityError::BackupExistsOnServer);
            }
            self.mark_backup_as_enabled().await?;
            self.create_backup().await?;
        }
        let store = SecretStore::create(self.account_data(), self).await?;
        self.wake_backup_upload();
        self.finish_recovery_change(store).await
    }

    /// Replaces the recovery key. Returns the new one.
    pub async fn reset_recovery_key(&self) -> Result<String, SecurityError> {
        let _modifying = self.recovery.modifying.lock().await;
        let store = SecretStore::create(self.account_data(), self).await?;
        self.finish_recovery_change(store).await
    }

    async fn finish_recovery_change(&self, store: SecretStore) -> Result<String, SecurityError> {
        self.update_recovery_state().await?;
        self.status_changed();
        Ok(store.recovery_key())
    }

    /// Takes in what secret storage holds for `recovery_key`.
    pub async fn recover(&self, recovery_key: &str) -> Result<(), SecurityError> {
        let store = SecretStore::open(self.account_data(), recovery_key.trim()).await?;
        store.import_secrets(self).await?;
        self.update_recovery_state().await?;
        self.status_changed();
        Ok(())
    }

    /// Turns secret storage off, as the first step of resetting the identity.
    pub(super) async fn disable_secret_storage(&self) -> Result<(), SecurityError> {
        self.account_data()
            .set(
                GlobalAccountDataEventType::SecretStorageDefaultKey,
                &json!({}),
            )
            .await?;
        self.update_recovery_state().await
    }
}
