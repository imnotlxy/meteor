//! Session (device) management: listing, renaming and logging out devices.

use super::{
    account_data::ask,
    account_profile::uses_oauth,
    rooms_create::{own_user, session_of, while_running},
};
use crate::accounts::Account;
use crate::runtime::Session;
use meteor_dto::{DeleteDeviceOutcome, DeviceInfoData, HubError};
use meteor_net::{
    SendOptions,
    auth::device_delete_url,
    uiaa::{password_auth, password_error, supports_password_auth},
};
use ruma::{
    OwnedDeviceId,
    api::client::{
        device::{delete_devices, get_devices, update_device},
        uiaa::AuthData,
    },
};
use std::collections::HashMap;

const DELETE_FAILURE: &str = "Failed to log out device";

pub async fn list_devices(account: &Account) -> Result<Vec<DeviceInfoData>, HubError> {
    let session = session_of(account)?;
    let request = get_devices::v3::Request::new();
    let server_devices = ask(account, &session, request, "Failed to load devices")
        .await?
        .devices;
    let current_device = session.net.meta().map(|meta| meta.device_id.clone());
    let crypto_devices = crypto_devices(&session).await?;

    Ok(server_devices
        .into_iter()
        .map(|device| {
            let crypto = crypto_devices.get(&device.device_id);
            DeviceInfoData {
                is_current_device: current_device.as_ref() == Some(&device.device_id),
                has_encryption_keys: crypto.is_some(),
                is_verified: crypto.is_some_and(|(verified, _)| *verified),
                is_cross_signed: crypto.is_some_and(|(_, cross_signed)| *cross_signed),
                device_id: device.device_id.to_string(),
                display_name: device.display_name,
                last_seen_ip: device.last_seen_ip,
                last_seen_ts: device.last_seen_ts.map(|ts| ts.0.into()),
            }
        })
        .collect())
}

/// What the machine knows of the own devices: whether each is verified, and
/// whether that is through cross-signing. Nothing known is no failure, the
/// devices just show as unverified.
async fn crypto_devices(
    session: &Session,
) -> Result<HashMap<OwnedDeviceId, (bool, bool)>, HubError> {
    let user_id = own_user(session)?;
    let machine = session.crypto.machine();
    let Ok(devices) = machine.get_user_devices(&user_id, None).await else {
        return Ok(HashMap::new());
    };
    Ok(devices
        .devices()
        .map(|device| {
            (
                device.device_id().to_owned(),
                (device.is_verified(), device.is_cross_signing_trusted()),
            )
        })
        .collect())
}

pub async fn rename_device(
    account: &Account,
    device_id: &str,
    display_name: &str,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let mut request = update_device::v3::Request::new(OwnedDeviceId::from(device_id));
    request.display_name = Some(display_name.trim().to_owned());
    ask(account, &session, request, "Failed to rename device")
        .await
        .map(|_| ())
}

/// Deletes another session. Without a password the server answers with a UIAA
/// challenge; the outcome tells the UI how to satisfy it and retry.
pub async fn delete_device(
    account: &Account,
    device_id: &str,
    password: Option<String>,
) -> Result<DeleteDeviceOutcome, HubError> {
    let session = session_of(account)?;

    // OAuth-authenticated sessions are forbidden from `/delete_devices`
    // (plain 403, not a UIAA challenge); the server exposes an account
    // management page for this instead.
    if uses_oauth(account) {
        return Ok(DeleteDeviceOutcome::AccountManagementRequired {
            url: delete_url(&session, device_id).await,
        });
    }

    let challenge = match send_delete(account, &session, device_id, None).await? {
        Ok(()) => return Ok(DeleteDeviceOutcome::Deleted),
        Err(error) => match error.uiaa() {
            Some(challenge) => challenge.clone(),
            None => return Err(error.to_hub(DELETE_FAILURE)),
        },
    };

    let supports_password = supports_password_auth(&challenge);
    match password {
        Some(password) if supports_password => {
            let auth = password_auth(&own_user(&session)?, &challenge, password);
            send_delete(account, &session, device_id, Some(auth))
                .await?
                .map_err(|error| password_error(DELETE_FAILURE, &error))?;
            Ok(DeleteDeviceOutcome::Deleted)
        }
        _ if supports_password => Ok(DeleteDeviceOutcome::PasswordRequired),
        _ => Ok(DeleteDeviceOutcome::AccountManagementRequired {
            url: delete_url(&session, device_id).await,
        }),
    }
}

async fn send_delete(
    account: &Account,
    session: &Session,
    device_id: &str,
    auth: Option<AuthData>,
) -> Result<Result<(), meteor_net::NetError>, HubError> {
    let mut request = delete_devices::v3::Request::new(vec![OwnedDeviceId::from(device_id)]);
    request.auth = auth;
    let options = SendOptions::waiting_out_rate_limits();
    let sent = while_running(account, session.net.send_with(request, options)).await?;
    Ok(sent.map(|_| ()))
}

async fn delete_url(session: &Session, device_id: &str) -> Option<String> {
    device_delete_url(&session.net, &OwnedDeviceId::from(device_id)).await
}

#[cfg(test)]
#[path = "account_devices_tests.rs"]
mod tests;
