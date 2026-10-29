//! Session (device) management: listing, renaming and logging out devices.

use crate::error::{HubError, HubResult};
use std::collections::HashMap;

use matrix_sdk::{
    AuthSession, Client,
    ruma::{
        DeviceId, OwnedDeviceId,
        api::client::{
            discovery::get_authorization_server_metadata::v1::{
                AccountManagementActionData, DeviceDeleteData,
            },
            uiaa::{AuthData, AuthType, MatrixUserIdentifier, Password, UiaaInfo, UserIdentifier},
        },
    },
};

use super::session::current_client;
use crate::dto::{DeleteDeviceOutcome, DeviceInfoData};

pub async fn list_devices() -> HubResult<Vec<DeviceInfoData>> {
    let client = current_client().await?;
    let user_id = client
        .user_id()
        .ok_or_else(|| "Missing user id".to_string())?;
    let current_device_id = client.device_id().map(|id| id.to_string());

    let server_devices = client
        .devices()
        .await
        .map_err(|e| HubError::sdk("Failed to load devices", &e))?
        .devices;

    let crypto_devices: HashMap<String, (bool, bool)> =
        match client.encryption().get_user_devices(user_id).await {
            Ok(devices) => devices
                .devices()
                .map(|device| {
                    (
                        device.device_id().to_string(),
                        (
                            device.is_verified(),
                            device.is_verified_with_cross_signing(),
                        ),
                    )
                })
                .collect(),
            Err(_) => HashMap::new(),
        };

    Ok(server_devices
        .into_iter()
        .map(|device| {
            let device_id = device.device_id.to_string();
            let crypto = crypto_devices.get(&device_id);
            DeviceInfoData {
                is_current_device: current_device_id.as_deref() == Some(device_id.as_str()),
                has_encryption_keys: crypto.is_some(),
                is_verified: crypto.is_some_and(|(verified, _)| *verified),
                is_cross_signed: crypto.is_some_and(|(_, cross_signed)| *cross_signed),
                device_id,
                display_name: device.display_name,
                last_seen_ip: device.last_seen_ip,
                last_seen_ts: device.last_seen_ts.map(|ts| ts.0.into()),
            }
        })
        .collect())
}

pub async fn rename_device(device_id: &str, display_name: &str) -> HubResult<()> {
    let client = current_client().await?;
    let parsed_device_id: &DeviceId = device_id.into();
    client
        .rename_device(parsed_device_id, display_name.trim())
        .await
        .map_err(|e| HubError::sdk("Failed to rename device", &e))?;
    Ok(())
}

/// Deletes another session. Without a password the server answers with a UIAA
/// challenge; the outcome tells the UI how to satisfy it and retry.
pub async fn delete_device(
    device_id: &str,
    password: Option<String>,
) -> HubResult<DeleteDeviceOutcome> {
    let client = current_client().await?;

    // OAuth-authenticated sessions are forbidden from `/delete_devices`
    // (plain 403, not a UIAA challenge); the server exposes an account
    // management page for this instead.
    if matches!(client.session(), Some(AuthSession::OAuth(_))) {
        return Ok(DeleteDeviceOutcome::AccountManagementRequired {
            url: account_management_delete_url(&client, device_id).await,
        });
    }

    let devices = [OwnedDeviceId::from(device_id)];
    let uiaa_info = match client.delete_devices(&devices, None).await {
        Ok(_) => return Ok(DeleteDeviceOutcome::Deleted),
        Err(error) => match error.as_uiaa_response() {
            Some(info) => info.clone(),
            None => return Err(format!("Failed to log out device: {error}").into()),
        },
    };

    let supports_password = supports_password_auth(&uiaa_info);

    match password {
        Some(password) if supports_password => {
            let auth = password_auth(&client, &uiaa_info, password)?;
            client
                .delete_devices(&devices, Some(auth))
                .await
                .map_err(|e| HubError::sdk("Failed to log out device", &e))?;
            Ok(DeleteDeviceOutcome::Deleted)
        }
        _ if supports_password => Ok(DeleteDeviceOutcome::PasswordRequired),
        _ => Ok(DeleteDeviceOutcome::AccountManagementRequired {
            url: account_management_delete_url(&client, device_id).await,
        }),
    }
}

/// Whether the server offers a UIAA flow that the account password alone can
/// complete.
pub(super) fn supports_password_auth(info: &UiaaInfo) -> bool {
    info.flows
        .iter()
        .any(|flow| flow.stages.iter().all(|stage| *stage == AuthType::Password))
}

pub(super) fn password_auth(
    client: &Client,
    info: &UiaaInfo,
    password: String,
) -> HubResult<AuthData> {
    let user_id = client
        .user_id()
        .ok_or_else(|| "Missing user id".to_string())?;
    let mut auth = Password::new(
        UserIdentifier::Matrix(MatrixUserIdentifier::new(user_id.to_string())),
        password,
    );
    auth.session = info.session.clone();
    Ok(AuthData::Password(auth))
}

async fn account_management_delete_url(client: &Client, device_id: &str) -> Option<String> {
    let metadata = client.oauth().server_metadata().await.ok()?;
    let parsed_device_id: &DeviceId = device_id.into();
    metadata
        .account_management_url_with_action(AccountManagementActionData::DeviceDelete(
            DeviceDeleteData::new(parsed_device_id),
        ))
        .map(|url| url.to_string())
}

#[cfg(test)]
mod password_auth_tests {
    use super::supports_password_auth;
    use matrix_sdk::ruma::api::client::uiaa::{AuthFlow, AuthType, UiaaInfo};

    #[test]
    fn accepts_a_password_only_flow() {
        let info = UiaaInfo::new(vec![
            AuthFlow::new(vec![AuthType::EmailIdentity]),
            AuthFlow::new(vec![AuthType::Password]),
        ]);

        assert!(supports_password_auth(&info));
    }

    #[test]
    fn rejects_flows_needing_more_than_a_password() {
        let info = UiaaInfo::new(vec![AuthFlow::new(vec![
            AuthType::Password,
            AuthType::EmailIdentity,
        ])]);

        assert!(!supports_password_auth(&info));
    }
}
