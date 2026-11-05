//! Encryption recovery, the verification status snapshot, and SAS
//! verification flows (see [`sas`]).

mod sas;

use crate::client::session::lifecycle::own_user_id;
use crate::client::session::registry;
use crate::client::session::registry::Session;
use std::sync::Arc;

use crate::client::session::tasks::SessionTasks;
use futures_util::StreamExt;
use matrix_sdk::{
    Client,
    encryption::{
        VerificationState,
        recovery::{RecoveryError, RecoveryState},
        secret_storage::SecretStorageError,
    },
    ruma::UserId,
};

use crate::client::encryption::key_backup::{key_backup_state, refresh_key_backup};
use crate::client::{
    encryption::identity_warnings::stored_identity_status,
    rooms::list::push_room_list_update_for_client,
    session::lifecycle::current_client,
    timeline::{retry_active_timeline_decryption, spawn_active_timeline_decryption_retry},
};
use crate::dto::{
    KeyBackupStateData, OwnDeviceVerificationStatusData, RecoveryStateData,
    UserVerificationStatusData, UserVerificationStatusResponse, VerificationDeviceData,
    VerificationStatusResponse,
};
use crate::error::{HubError, HubResult};
pub use sas::{
    accept_sas_verification, cancel_sas_verification, confirm_sas_verification,
    dismiss_sas_verification, mismatch_sas_verification, start_sas_comparison,
    start_sas_verification, start_user_verification,
};
use sas::{clear_sas_flows, register_sas_request_handlers};
pub(in crate::client) use sas::{current_sas_flows, report_verification_failure};

pub(in crate::client) async fn clear_verification_state(ended: &Session) {
    super::identity_reset::clear_identity_reset(ended).await;
    clear_sas_flows(ended);
}

pub(in crate::client) fn register_verification_handlers(client: &Client) {
    register_sas_request_handlers(client);
}

pub(super) async fn emit_verification_status() {
    crate::ffi::events::verification_status(
        &registry::running(),
        &current_verification_status().await,
    );
    #[cfg(test)]
    STATUS_EMISSIONS.send_modify(|emissions| *emissions += 1);
}

/// Counts the status events, so tests can wait for the next one. Shared by
/// every session, since tests wait across a switch.
#[cfg(test)]
static STATUS_EMISSIONS: once_cell::sync::Lazy<tokio::sync::watch::Sender<u64>> =
    once_cell::sync::Lazy::new(|| tokio::sync::watch::Sender::new(0));

pub(in crate::client) fn spawn_recovery_state_listener(client: Arc<Client>, tasks: &SessionTasks) {
    tasks.spawn(async move {
        let mut recovery_state_stream = client.encryption().recovery().state_stream();
        while let Some(state) = recovery_state_stream.next().await {
            if matches!(state, RecoveryState::Enabled) {
                retry_active_timeline_decryption().await;
                push_room_list_update_for_client(&client).await;
            }
        }
    });
}

pub async fn current_verification_status() -> VerificationStatusResponse {
    match build_verification_status().await {
        Ok(response) => response,
        Err(error) => VerificationStatusResponse {
            own_device_status: OwnDeviceVerificationStatusData::Unknown,
            recovery_state: RecoveryStateData::Unknown,
            key_backup_state: KeyBackupStateData::Unknown,
            devices: Vec::new(),
            flows: Vec::new(),
            error: Some(error.message),
        },
    }
}

/// For the user looking at the status: another device may have created or
/// deleted the backup without this one noticing.
pub async fn refreshed_verification_status() -> VerificationStatusResponse {
    if let Ok(client) = current_client().await {
        refresh_key_backup(&client).await;
    }
    current_verification_status().await
}

pub async fn user_verification_status(user_id: String) -> UserVerificationStatusResponse {
    match build_user_verification_status(&user_id).await {
        Ok(status) => UserVerificationStatusResponse {
            user_id,
            status,
            error: None,
        },
        Err(error) => UserVerificationStatusResponse {
            user_id,
            status: UserVerificationStatusData::Unknown,
            error: Some(error.message),
        },
    }
}

async fn build_user_verification_status(user_id: &str) -> HubResult<UserVerificationStatusData> {
    let client = current_client().await?;
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;

    let parsed_user_id =
        UserId::parse(user_id).map_err(|e| HubError::invalid(format!("Invalid user id: {e}")))?;
    let Some(identity) = client
        .encryption()
        .request_user_identity(&parsed_user_id)
        .await
        .map_err(|e| HubError::sdk("Failed to load user identity", &e))?
    else {
        return Ok(UserVerificationStatusData::NoIdentity);
    };

    if let Some(room) = client.rooms().into_iter().next() {
        return Ok(stored_identity_status(&room, &parsed_user_id).await);
    }
    Ok(if identity.is_verified() {
        UserVerificationStatusData::Verified
    } else if identity.has_verification_violation() {
        UserVerificationStatusData::VerificationViolation
    } else {
        // Pin violations can only be read through a room.
        UserVerificationStatusData::Unverified
    })
}

async fn build_verification_status() -> HubResult<VerificationStatusResponse> {
    let client = current_client().await?;
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;

    let own_device_status = match client.encryption().verification_state().get() {
        VerificationState::Unknown => OwnDeviceVerificationStatusData::Unknown,
        VerificationState::Verified => OwnDeviceVerificationStatusData::Verified,
        VerificationState::Unverified => OwnDeviceVerificationStatusData::Unverified,
    };

    let recovery_state = match client.encryption().recovery().state() {
        RecoveryState::Enabled => RecoveryStateData::Enabled,
        RecoveryState::Disabled => RecoveryStateData::Disabled,
        RecoveryState::Incomplete => RecoveryStateData::Incomplete,
        _ => RecoveryStateData::Unknown,
    };

    let user_id = own_user_id(&client)?;
    let current_device_id = client.device_id().map(|id| id.to_string());
    let user_devices = client
        .encryption()
        .get_user_devices(user_id)
        .await
        .map_err(|e| HubError::sdk("Failed to load devices", &e))?;
    let devices = user_devices
        .devices()
        .map(|device| {
            let device_id = device.device_id().to_string();
            VerificationDeviceData {
                is_current_device: current_device_id.as_deref() == Some(device_id.as_str()),
                device_id,
                display_name: device.display_name().map(str::to_owned),
                is_verified: device.is_verified(),
                is_cross_signed: device.is_verified_with_cross_signing(),
            }
        })
        .collect();

    Ok(VerificationStatusResponse {
        own_device_status,
        recovery_state,
        key_backup_state: key_backup_state(&client).await,
        devices,
        flows: current_sas_flows(),
        error: None,
    })
}

pub async fn recover_with_key(recovery_key: String) -> HubResult<()> {
    let client = current_client().await?;
    client
        .encryption()
        .recovery()
        .recover(recovery_key.trim())
        .await
        .map_err(|error| match error {
            RecoveryError::SecretStorage(SecretStorageError::SecretStorageKey(_)) => {
                HubError::invalid(format!("Recovery key rejected: {error}"))
            }
            _ => HubError::sdk("Recovery failed", &error),
        })?;
    spawn_active_timeline_decryption_retry();
    emit_verification_status().await;
    Ok(())
}

/// Returns the new recovery key.
pub async fn enable_backup() -> HubResult<String> {
    let client = current_client().await?;
    let recovery_key = client
        .encryption()
        .recovery()
        .enable()
        .await
        .map_err(|error| HubError::sdk("Failed to enable backup", &error))?;
    emit_verification_status().await;
    Ok(recovery_key)
}

/// Returns the new recovery key.
pub async fn reset_backup() -> HubResult<String> {
    let client = current_client().await?;
    let recovery_key = client
        .encryption()
        .recovery()
        .reset_key()
        .await
        .map_err(|error| HubError::sdk("Failed to reset backup", &error))?;
    emit_verification_status().await;
    Ok(recovery_key)
}

#[cfg(test)]
mod tests {
    use super::sas::{cancel_code_data, our_cancel_code_data};
    use crate::dto::VerificationCancelCodeData;
    use matrix_sdk::ruma::events::key::verification::cancel::CancelCode;

    #[test]
    fn maps_sas_mismatch_and_user_cancel_codes() {
        assert!(matches!(
            cancel_code_data(&CancelCode::MismatchedSas),
            VerificationCancelCodeData::MismatchedSas
        ));
        assert!(matches!(
            cancel_code_data(&CancelCode::User),
            VerificationCancelCodeData::User
        ));
        assert!(matches!(
            cancel_code_data(&CancelCode::Timeout),
            VerificationCancelCodeData::Timeout
        ));
    }

    #[test]
    fn shows_an_unreported_mismatch_we_sent_as_a_key_mismatch() {
        assert!(matches!(
            our_cancel_code_data(&CancelCode::MismatchedSas, true, false),
            VerificationCancelCodeData::KeyMismatch
        ));
        assert!(matches!(
            our_cancel_code_data(&CancelCode::MismatchedSas, true, true),
            VerificationCancelCodeData::MismatchedSas
        ));
        assert!(matches!(
            our_cancel_code_data(&CancelCode::MismatchedSas, false, false),
            VerificationCancelCodeData::MismatchedSas
        ));
    }

    #[test]
    fn maps_unknown_cancel_codes_to_other() {
        let custom = CancelCode::from("org.example.custom");
        assert!(matches!(
            cancel_code_data(&custom),
            VerificationCancelCodeData::Other
        ));
    }

    #[test]
    fn serializes_cancel_codes_in_camel_case() {
        let json = serde_json::to_string(&VerificationCancelCodeData::MismatchedSas).ok();
        assert_eq!(json.as_deref(), Some("\"mismatchedSas\""));
    }
}

#[cfg(test)]
mod backup_live_tests;
#[cfg(test)]
mod glare_tests;
#[cfg(test)]
pub(in crate::client) mod live_tests;
