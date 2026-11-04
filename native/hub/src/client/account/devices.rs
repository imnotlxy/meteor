//! Session (device) management: listing, renaming and logging out devices.

use crate::client::session::lifecycle::own_user_id;
use crate::error::{HubError, HubResult};
use std::collections::HashMap;

use matrix_sdk::{
    AuthSession, Client,
    ruma::{
        DeviceId, OwnedDeviceId,
        api::client::discovery::get_authorization_server_metadata::v1::{
            AccountManagementActionData, DeviceDeleteData,
        },
    },
};

use crate::client::{
    account::uiaa::{password_auth, password_error, supports_password_auth},
    session::lifecycle::current_client,
};
use crate::dto::{DeleteDeviceOutcome, DeviceInfoData};

pub async fn list_devices() -> HubResult<Vec<DeviceInfoData>> {
    let client = current_client().await?;
    let user_id = own_user_id(&client)?;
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
            None => return Err(HubError::sdk("Failed to log out device", &error)),
        },
    };

    let supports_password = supports_password_auth(&uiaa_info);

    match password {
        Some(password) if supports_password => {
            let auth = password_auth(&client, &uiaa_info, password)?;
            client
                .delete_devices(&devices, Some(auth))
                .await
                .map_err(|error| password_error("Failed to log out device", &error))?;
            Ok(DeleteDeviceOutcome::Deleted)
        }
        _ if supports_password => Ok(DeleteDeviceOutcome::PasswordRequired),
        _ => Ok(DeleteDeviceOutcome::AccountManagementRequired {
            url: account_management_delete_url(&client, device_id).await,
        }),
    }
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
mod tests {
    use super::delete_device;
    use crate::{
        client::{
            session::lifecycle::{MAIN_SESSION_TESTS, replace_client_for_tests},
            testing::homeserver::{Route, routed_client},
        },
        dto::DeleteDeviceOutcome,
        error::{ErrorCode, HubResult},
    };
    use serde_json::{Value, json};
    use std::{
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
        time::Duration,
    };

    fn challenge(extra: Value) -> Route {
        let mut body = json!({
            "flows": [{ "stages": ["m.login.password"] }],
            "params": {},
            "session": "uiaa-session",
        });
        if let (Some(body), Some(extra)) = (body.as_object_mut(), extra.as_object()) {
            body.extend(extra.clone());
        }
        Route {
            status: "401 Unauthorized",
            body: body.to_string(),
            delay: Duration::ZERO,
        }
    }

    /// Signs out another device with a password, the homeserver answering the
    /// attempt that carries it with `answer`.
    async fn delete_with_password(answer: fn() -> Route) -> HubResult<DeleteDeviceOutcome> {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let attempts = AtomicUsize::new(0);
        let (client, _) = routed_client("!devices:localhost", move |line| {
            line.contains("/delete_devices").then(|| {
                match attempts.fetch_add(1, Ordering::SeqCst) {
                    0 => challenge(json!({})),
                    _ => answer(),
                }
            })
        })
        .await;
        replace_client_for_tests(Some(Arc::new(client))).await;
        let outcome = delete_device("OTHER", Some("password".to_owned())).await;
        replace_client_for_tests(None).await;
        outcome
    }

    fn code(result: HubResult<DeleteDeviceOutcome>) -> ErrorCode {
        match result {
            Err(error) => error.code,
            Ok(outcome) => panic!("the device was signed out: {outcome:?}"),
        }
    }

    #[tokio::test]
    async fn a_wrong_password_is_reported_as_such() {
        let outcome = delete_with_password(|| {
            challenge(json!({ "errcode": "M_FORBIDDEN", "error": "Invalid password" }))
        })
        .await;
        assert_eq!(code(outcome), ErrorCode::IncorrectPassword);
    }

    /// Used to be reported like any rejected request, which the UI showed as
    /// nothing at all.
    #[tokio::test]
    async fn a_stage_after_the_password_is_not_a_wrong_password() {
        let outcome = delete_with_password(|| {
            challenge(json!({
                "flows": [{ "stages": ["m.login.password", "m.login.email.identity"] }],
                "completed": ["m.login.password"],
            }))
        })
        .await;
        assert_eq!(code(outcome), ErrorCode::Unsupported);
    }

    #[tokio::test]
    async fn an_accepted_password_signs_the_device_out() {
        let outcome = delete_with_password(|| Route::ok(json!({}))).await;
        assert!(
            matches!(outcome, Ok(DeleteDeviceOutcome::Deleted)),
            "{outcome:?}"
        );
    }
}
