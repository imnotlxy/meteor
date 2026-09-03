//! Encryption recovery and SAS verification flows.

use std::sync::Arc;

use futures_util::StreamExt;
use matrix_sdk::{
    Client, Room,
    encryption::{
        VerificationState,
        recovery::RecoveryState,
        verification::{SasState, SasVerification, VerificationRequest},
    },
    ruma::{
        DeviceId, UserId,
        events::{
            key::verification::{
                VerificationMethod, accept::SyncKeyVerificationAcceptEvent,
                key::SyncKeyVerificationKeyEvent, ready::SyncKeyVerificationReadyEvent,
                request::ToDeviceKeyVerificationRequestEvent, start::SyncKeyVerificationStartEvent,
            },
            room::message::{MessageType, SyncRoomMessageEvent},
        },
    },
};
use once_cell::sync::Lazy;
use tokio::{spawn, sync::RwLock, time::Duration};
use tokio_util::sync::CancellationToken;

use super::{
    rooms::push_room_list_update_for_client,
    session::current_client,
    timeline::{retry_active_timeline_decryption, spawn_active_timeline_decryption_retry},
};
use crate::dto::{
    EnableBackupResponse, OwnDeviceVerificationStatusData, PendingSasVerificationRequestData,
    RecoverWithKeyResponse, RecoveryStateData, ResetBackupResponse, SasVerificationData,
    SasVerificationStateData, UserVerificationStatusData, UserVerificationStatusResponse,
    VerificationDeviceData, VerificationEmojiData, VerificationStatusResponse,
};

#[derive(Clone)]
struct PendingSasVerificationRequest {
    user_id: String,
    device_id: String,
    we_started: bool,
    request: VerificationRequest,
}

#[derive(Clone)]
struct ActiveSasVerification {
    user_id: String,
    device_id: String,
    sas: SasVerification,
}

static PENDING_SAS_REQUEST: Lazy<RwLock<Option<PendingSasVerificationRequest>>> =
    Lazy::new(|| RwLock::new(None));
static ACTIVE_SAS: Lazy<RwLock<Option<ActiveSasVerification>>> = Lazy::new(|| RwLock::new(None));

pub(super) async fn clear_verification_state() {
    *PENDING_SAS_REQUEST.write().await = None;
    *ACTIVE_SAS.write().await = None;
}

pub(super) fn register_verification_handlers(client: &Client) {
    register_verification_request_handler(client);
    register_room_verification_request_handler(client);
    register_room_verification_ready_handler(client);
    register_room_verification_start_handler(client);
    register_room_verification_accept_handler(client);
    register_room_verification_key_handler(client);
}

fn register_verification_request_handler(client: &Client) {
    client.add_event_handler(
        |event: ToDeviceKeyVerificationRequestEvent, client: Client| async move {
            spawn(async move {
                if let Err(error) = store_incoming_sas_verification_request(client, event).await {
                    send_verification_status_error(error).await;
                }
            });
        },
    );
}

fn register_room_verification_request_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncRoomMessageEvent, _room: Room, client: Client| async move {
            spawn(async move {
                if let Err(error) =
                    store_incoming_room_sas_verification_request(client, event).await
                {
                    send_verification_status_error(error).await;
                }
            });
        },
    );
}

fn register_room_verification_ready_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncKeyVerificationReadyEvent, client: Client| async move {
            spawn(async move {
                if let Err(error) = start_ready_sas_verification(client, event).await {
                    send_verification_status_error(error).await;
                }
            });
        },
    );
}

fn register_room_verification_start_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncKeyVerificationStartEvent, client: Client| async move {
            spawn(async move {
                if let Err(error) = accept_started_room_sas_verification(client, event).await {
                    send_verification_status_error(error).await;
                }
            });
        },
    );
}

fn register_room_verification_accept_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncKeyVerificationAcceptEvent, client: Client| async move {
            spawn(async move {
                if let Some(event) = event.as_original() {
                    let user_id = event.sender.to_owned();
                    let flow_id = event.content.relates_to.event_id.as_str().to_owned();
                    let _ = activate_room_sas_from_event(client, user_id, flow_id, "accept").await;
                }
            });
        },
    );
}

fn register_room_verification_key_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncKeyVerificationKeyEvent, client: Client| async move {
            spawn(async move {
                if let Some(event) = event.as_original() {
                    let user_id = event.sender.to_owned();
                    let flow_id = event.content.relates_to.event_id.as_str().to_owned();
                    let _ = activate_room_sas_from_event(client, user_id, flow_id, "key").await;
                }
            });
        },
    );
}

async fn activate_room_sas_from_event(
    client: Client,
    user_id: matrix_sdk::ruma::OwnedUserId,
    flow_id: String,
    event_type: &'static str,
) -> Result<(), String> {
    let Some(own_user_id) = client.user_id() else {
        return Ok(());
    };
    if user_id.as_str() == own_user_id.as_str() {
        return Ok(());
    }

    let sas = wait_for_sas_verification(&client, &user_id, &flow_id)
        .await
        .ok_or_else(|| {
            format!(
                "Room SAS verification for {event_type} event was not found: user={user_id} flow_id={flow_id}"
            )
        })?;

    accept_sas_if_needed(&sas).await?;

    let device_id = sas.other_device().device_id().to_string();
    set_active_sas_verification(user_id.to_string(), device_id, sas).await;
    Ok(())
}

async fn store_incoming_sas_verification_request(
    client: Client,
    event: ToDeviceKeyVerificationRequestEvent,
) -> Result<(), String> {
    let request = client
        .encryption()
        .get_verification_request(&event.sender, &event.content.transaction_id)
        .await
        .ok_or_else(|| "Incoming verification request was not found".to_string())?;

    if !request.is_self_verification() {
        return Ok(());
    }

    store_pending_sas_verification_request(
        event.sender.to_string(),
        event.content.from_device.to_string(),
        false,
        request,
    )
    .await;
    Ok(())
}

async fn store_incoming_room_sas_verification_request(
    client: Client,
    event: SyncRoomMessageEvent,
) -> Result<(), String> {
    let Some(event) = event.as_original() else {
        return Ok(());
    };
    let MessageType::VerificationRequest(content) = &event.content.msgtype else {
        return Ok(());
    };

    let Some(own_user_id) = client.user_id() else {
        return Ok(());
    };
    if content.to.as_str() != own_user_id.as_str() || event.sender.as_str() == own_user_id.as_str()
    {
        return Ok(());
    }

    let request = wait_for_verification_request(&client, &event.sender, event.event_id.as_str())
        .await
        .ok_or_else(|| "Incoming in-chat verification request was not found".to_string())?;

    store_pending_sas_verification_request(
        event.sender.to_string(),
        content.from_device.to_string(),
        false,
        request,
    )
    .await;
    Ok(())
}

async fn start_ready_sas_verification(
    client: Client,
    event: SyncKeyVerificationReadyEvent,
) -> Result<(), String> {
    let Some(event) = event.as_original() else {
        return Ok(());
    };
    let Some(own_user_id) = client.user_id() else {
        return Ok(());
    };
    if event.sender.as_str() == own_user_id.as_str() {
        return Ok(());
    }

    let flow_id = event.content.relates_to.event_id.as_str();

    let Some(request) = wait_for_verification_request(&client, &event.sender, flow_id).await else {
        return Ok(());
    };

    if !request.we_started() || !request.is_ready() || has_active_sas().await {
        return Ok(());
    }

    let sas = start_sas_verification_flow(&request).await?;
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = None;
    drop(pending_guard);

    let device_id = sas.other_device().device_id().to_string();
    set_active_sas_verification(event.sender.to_string(), device_id, sas).await;
    Ok(())
}

async fn accept_started_room_sas_verification(
    client: Client,
    event: SyncKeyVerificationStartEvent,
) -> Result<(), String> {
    let Some(event) = event.as_original() else {
        return Ok(());
    };
    let Some(own_user_id) = client.user_id() else {
        return Ok(());
    };
    if event.sender.as_str() == own_user_id.as_str() || has_active_sas().await {
        return Ok(());
    }

    let flow_id = event.content.relates_to.event_id.as_str();

    let Some(sas) = wait_for_sas_verification(&client, &event.sender, flow_id).await else {
        return Ok(());
    };
    accept_sas_if_needed(&sas).await?;

    let device_id = sas.other_device().device_id().to_string();
    set_active_sas_verification(event.sender.to_string(), device_id, sas).await;
    Ok(())
}

async fn wait_for_sas_verification(
    client: &Client,
    user_id: &UserId,
    flow_id: &str,
) -> Option<SasVerification> {
    for _ in 0..10 {
        if let Some(sas) = client
            .encryption()
            .get_verification(user_id, flow_id)
            .await
            .and_then(|verification| verification.sas())
        {
            return Some(sas);
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    None
}

async fn wait_for_verification_request(
    client: &Client,
    user_id: &UserId,
    flow_id: &str,
) -> Option<VerificationRequest> {
    for _ in 0..10 {
        if let Some(request) = client
            .encryption()
            .get_verification_request(user_id, flow_id)
            .await
        {
            return Some(request);
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    None
}

async fn store_pending_sas_verification_request(
    user_id: String,
    device_id: String,
    we_started: bool,
    request: VerificationRequest,
) {
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = Some(PendingSasVerificationRequest {
        user_id,
        device_id,
        we_started,
        request,
    });
    drop(pending_guard);

    crate::ffi::events::verification_status(&current_verification_status().await);
}

pub(super) fn spawn_recovery_state_listener(client: Arc<Client>, cancel: CancellationToken) {
    tokio::spawn(async move {
        let mut recovery_state_stream = client.encryption().recovery().state_stream();
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                state = recovery_state_stream.next() => {
                    let Some(state) = state else {
                        break;
                    };
                    if matches!(state, RecoveryState::Enabled) {
                        retry_active_timeline_decryption().await;
                        push_room_list_update_for_client(&client).await;
                    }
                }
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
            devices: Vec::new(),
            pending_sas_request: None,
            active_sas: None,
            error: Some(error),
        },
    }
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
            error: Some(error),
        },
    }
}

async fn build_user_verification_status(
    user_id: &str,
) -> Result<UserVerificationStatusData, String> {
    let client = current_client().await?;
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;

    let parsed_user_id = UserId::parse(user_id).map_err(|e| format!("Invalid user id: {e}"))?;
    let Some(identity) = client
        .encryption()
        .request_user_identity(&parsed_user_id)
        .await
        .map_err(|e| format!("Failed to load user identity: {e}"))?
    else {
        return Ok(UserVerificationStatusData::NoIdentity);
    };

    if identity.is_verified() {
        Ok(UserVerificationStatusData::Verified)
    } else {
        Ok(UserVerificationStatusData::Unverified)
    }
}

async fn build_verification_status() -> Result<VerificationStatusResponse, String> {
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

    let user_id = client
        .user_id()
        .ok_or_else(|| "Missing user id".to_string())?;
    let current_device_id = client.device_id().map(|id| id.to_string());
    let user_devices = client
        .encryption()
        .get_user_devices(user_id)
        .await
        .map_err(|e| format!("Failed to load devices: {}", e))?;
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

    let pending_sas_request = current_pending_sas_request().await;
    let active_sas = current_active_sas().await;

    Ok(VerificationStatusResponse {
        own_device_status,
        recovery_state,
        devices,
        pending_sas_request,
        active_sas,
        error: None,
    })
}

pub async fn recover_with_key(recovery_key: String) -> RecoverWithKeyResponse {
    let client = match current_client().await {
        Ok(client) => client,
        Err(error) => {
            return RecoverWithKeyResponse {
                success: false,
                error: Some(error),
            };
        }
    };

    match client
        .encryption()
        .recovery()
        .recover(recovery_key.trim())
        .await
    {
        Ok(()) => {
            spawn_active_timeline_decryption_retry();
            crate::ffi::events::verification_status(&current_verification_status().await);
            RecoverWithKeyResponse {
                success: true,
                error: None,
            }
        }
        Err(e) => RecoverWithKeyResponse {
            success: false,
            error: Some(format!("Recovery failed: {}", e)),
        },
    }
}

pub async fn enable_backup() -> EnableBackupResponse {
    let client = match current_client().await {
        Ok(client) => client,
        Err(error) => {
            return EnableBackupResponse {
                success: false,
                recovery_key: None,
                error: Some(error),
            };
        }
    };

    match client.encryption().recovery().enable().await {
        Ok(recovery_key) => {
            crate::ffi::events::verification_status(&current_verification_status().await);
            EnableBackupResponse {
                success: true,
                recovery_key: Some(recovery_key.to_string()),
                error: None,
            }
        }
        Err(e) => EnableBackupResponse {
            success: false,
            recovery_key: None,
            error: Some(format!("Failed to enable backup: {}", e)),
        },
    }
}

pub async fn reset_backup() -> ResetBackupResponse {
    let client = match current_client().await {
        Ok(client) => client,
        Err(error) => {
            return ResetBackupResponse {
                success: false,
                recovery_key: None,
                error: Some(error),
            };
        }
    };

    match client.encryption().recovery().reset_key().await {
        Ok(recovery_key) => {
            crate::ffi::events::verification_status(&current_verification_status().await);
            ResetBackupResponse {
                success: true,
                recovery_key: Some(recovery_key.to_string()),
                error: None,
            }
        }
        Err(e) => ResetBackupResponse {
            success: false,
            recovery_key: None,
            error: Some(format!("Failed to reset backup: {}", e)),
        },
    }
}

pub async fn start_sas_verification(device_id: String) -> Result<(), String> {
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = None;
    drop(pending_guard);
    let client = current_client().await?;
    let user_id = client
        .user_id()
        .ok_or_else(|| "Missing user id".to_string())?;
    let parsed_device_id: &DeviceId = device_id.as_str().into();
    let Some(device) = client
        .encryption()
        .get_device(user_id, parsed_device_id)
        .await
        .map_err(|e| format!("Failed to load device: {}", e))?
    else {
        return Err("Device not found".to_string());
    };

    let request = device
        .request_verification()
        .await
        .map_err(|e| format!("Failed to request verification: {}", e))?;
    let user_id = user_id.to_string();
    spawn(async move {
        match wait_for_sas(request).await {
            Ok(sas) => {
                set_active_sas_verification(user_id, device_id, sas).await;
            }
            Err(error) => send_verification_status_error(error).await,
        }
    });

    Ok(())
}

pub async fn start_user_verification(user_id: String) -> Result<(), String> {
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = None;
    drop(pending_guard);

    let client = current_client().await?;
    let parsed_user_id =
        UserId::parse(user_id.as_str()).map_err(|e| format!("Invalid user id: {e}"))?;
    let Some(identity) = client
        .encryption()
        .request_user_identity(&parsed_user_id)
        .await
        .map_err(|e| format!("Failed to load user identity: {e}"))?
    else {
        return Err("This user does not have an encryption identity".to_string());
    };

    let request = identity
        .request_verification_with_methods(vec![VerificationMethod::SasV1])
        .await
        .map_err(|e| format!("Failed to request verification: {e}"))?;

    store_pending_sas_verification_request(user_id.clone(), String::new(), true, request.clone())
        .await;

    spawn(async move {
        match wait_for_sas(request).await {
            Ok(sas) => {
                let device_id = sas.other_device().device_id().to_string();
                set_active_sas_verification(user_id, device_id, sas).await;
            }
            Err(error) => {
                if !has_active_sas().await {
                    send_verification_status_error(error).await;
                }
            }
        }
    });

    Ok(())
}

pub async fn accept_pending_sas_verification() -> Result<(), String> {
    let pending_request = {
        let mut pending_guard = PENDING_SAS_REQUEST.write().await;
        pending_guard.take()
    };
    let Some(pending_request) = pending_request else {
        return Err("No incoming emoji verification request".to_string());
    };

    pending_request
        .request
        .accept_with_methods(vec![VerificationMethod::SasV1])
        .await
        .map_err(|e| format!("Failed to accept verification request: {e}"))?;

    crate::ffi::events::verification_status(&current_verification_status().await);

    spawn(async move {
        match wait_for_sas(pending_request.request).await {
            Ok(sas) => {
                set_active_sas_verification(
                    pending_request.user_id,
                    pending_request.device_id,
                    sas,
                )
                .await;
            }
            Err(error) => send_verification_status_error(error).await,
        }
    });

    Ok(())
}

async fn send_verification_status_error(error: String) {
    let mut status = current_verification_status().await;
    status.error = Some(error);
    crate::ffi::events::verification_status(&status);
}

async fn wait_for_sas(
    request: matrix_sdk::encryption::verification::VerificationRequest,
) -> Result<SasVerification, String> {
    if let Some(sas) = sas_from_request_state(&request, request.state()).await? {
        return Ok(sas);
    }

    let mut changes = request.changes();
    while let Some(state) = changes.next().await {
        if let Some(sas) = sas_from_request_state(&request, state).await? {
            return Ok(sas);
        }
    }

    Err("Verification request ended unexpectedly".to_string())
}

async fn sas_from_request_state(
    request: &VerificationRequest,
    state: matrix_sdk::encryption::verification::VerificationRequestState,
) -> Result<Option<SasVerification>, String> {
    match state {
        matrix_sdk::encryption::verification::VerificationRequestState::Ready { .. }
            if request.we_started() =>
        {
            start_sas_verification_flow(request).await.map(Some)
        }
        matrix_sdk::encryption::verification::VerificationRequestState::Transitioned {
            verification,
        } => {
            let sas = verification.sas().ok_or_else(|| {
                "The other device chose an unsupported verification method".to_string()
            })?;
            accept_sas_if_needed(&sas).await?;
            Ok(Some(sas))
        }
        matrix_sdk::encryption::verification::VerificationRequestState::Cancelled(info) => {
            Err(format!("Verification cancelled: {}", info.reason()))
        }
        matrix_sdk::encryption::verification::VerificationRequestState::Done => {
            Err("Verification finished before emoji comparison".to_string())
        }
        _ => Ok(None),
    }
}

async fn start_sas_verification_flow(
    request: &VerificationRequest,
) -> Result<SasVerification, String> {
    request
        .start_sas()
        .await
        .map_err(|e| format!("Failed to start emoji verification: {}", e))?
        .ok_or_else(|| "Emoji verification is not available".to_string())
}

async fn accept_sas_if_needed(sas: &SasVerification) -> Result<(), String> {
    if matches!(sas.state(), SasState::Started { .. })
        || matches!(sas.state(), SasState::Created { .. }) && !sas.we_started()
    {
        sas.accept()
            .await
            .map_err(|e| format!("Failed to accept emoji verification: {e}"))?;
    }

    Ok(())
}

async fn set_active_sas_verification(user_id: String, device_id: String, sas: SasVerification) {
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = None;
    drop(pending_guard);

    let mut sas_guard = ACTIVE_SAS.write().await;
    if let Some(active_sas) = sas_guard.as_ref()
        && active_sas.user_id == user_id
        && active_sas.device_id == device_id
        && sas_state_rank(&sas.state()) < sas_state_rank(&active_sas.sas.state())
    {
        return;
    }
    *sas_guard = Some(ActiveSasVerification {
        user_id,
        device_id,
        sas: sas.clone(),
    });
    drop(sas_guard);

    spawn_sas_state_listener(sas);
    crate::ffi::events::verification_status(&current_verification_status().await);
}

fn sas_state_rank(state: &SasState) -> u8 {
    match state {
        SasState::Created { .. } => 0,
        SasState::Started { .. } => 1,
        SasState::Accepted { .. } => 2,
        SasState::KeysExchanged { .. } => 3,
        SasState::Confirmed => 4,
        SasState::Done { .. } => 5,
        SasState::Cancelled(_) => 6,
    }
}

fn spawn_sas_state_listener(sas: SasVerification) {
    spawn(async move {
        let mut changes = sas.changes();
        while let Some(state) = changes.next().await {
            crate::ffi::events::verification_status(&current_verification_status().await);
            if matches!(state, SasState::Done { .. } | SasState::Cancelled(_)) {
                break;
            }
        }
    });
}

pub async fn poll_sas_verification() {
    crate::ffi::events::verification_status(&current_verification_status().await);
}

pub async fn confirm_sas_verification() -> Result<(), String> {
    let active_sas = {
        let sas_guard = ACTIVE_SAS.read().await;
        sas_guard.as_ref().cloned()
    };
    let Some(active_sas) = active_sas else {
        return Err("No active emoji verification".to_string());
    };

    active_sas
        .sas
        .confirm()
        .await
        .map_err(|e| format!("Failed to confirm verification: {}", e))?;

    crate::ffi::events::verification_status(&current_verification_status().await);
    Ok(())
}

async fn has_active_sas() -> bool {
    let sas_guard = ACTIVE_SAS.read().await;
    sas_guard.is_some()
}

pub async fn cancel_sas_verification() {
    let pending_request = {
        let mut pending_guard = PENDING_SAS_REQUEST.write().await;
        pending_guard.take()
    };
    if let Some(pending_request) = pending_request {
        let _ = pending_request.request.cancel().await;
    }

    let active_sas = {
        let mut sas_guard = ACTIVE_SAS.write().await;
        sas_guard.take()
    };

    if let Some(active_sas) = active_sas {
        let _ = active_sas.sas.cancel().await;
    }
    crate::ffi::events::verification_status(&current_verification_status().await);
}

async fn current_pending_sas_request() -> Option<PendingSasVerificationRequestData> {
    let pending_request = {
        let pending_guard = PENDING_SAS_REQUEST.read().await;
        pending_guard.as_ref().cloned()
    }?;

    if pending_request.request.is_done() || pending_request.request.is_cancelled() {
        let mut pending_guard = PENDING_SAS_REQUEST.write().await;
        *pending_guard = None;
        return None;
    }

    Some(PendingSasVerificationRequestData {
        user_id: pending_request.user_id,
        device_id: pending_request.device_id,
        we_started: pending_request.we_started,
    })
}

async fn current_active_sas() -> Option<SasVerificationData> {
    let active_sas = {
        let sas_guard = ACTIVE_SAS.read().await;
        sas_guard.as_ref().cloned()
    }?;

    let _ = accept_sas_if_needed(&active_sas.sas).await;

    let state = if active_sas.sas.is_done() {
        let mut sas_guard = ACTIVE_SAS.write().await;
        *sas_guard = None;
        spawn_active_timeline_decryption_retry();
        SasVerificationStateData::Done
    } else if active_sas.sas.is_cancelled() {
        let mut sas_guard = ACTIVE_SAS.write().await;
        *sas_guard = None;
        SasVerificationStateData::Cancelled
    } else {
        match active_sas.sas.state() {
            SasState::Created { .. } | SasState::Started { .. } => {
                SasVerificationStateData::Requested
            }
            SasState::Accepted { .. } => SasVerificationStateData::Accepted,
            SasState::KeysExchanged { .. } => SasVerificationStateData::ReadyToCompare,
            SasState::Confirmed => SasVerificationStateData::Confirmed,
            SasState::Done { .. } => SasVerificationStateData::Done,
            SasState::Cancelled(_) => SasVerificationStateData::Cancelled,
        }
    };

    let we_started = active_sas.sas.we_started();
    let is_self_verification = active_sas.sas.is_self_verification();
    let emojis = active_sas
        .sas
        .emoji()
        .map(|emojis| {
            emojis
                .iter()
                .map(|emoji| VerificationEmojiData {
                    symbol: emoji.symbol.to_owned(),
                    description: emoji.description.to_owned(),
                })
                .collect()
        })
        .unwrap_or_default();

    Some(SasVerificationData {
        user_id: active_sas.user_id,
        device_id: active_sas.device_id,
        state,
        emojis,
        we_started,
        is_self_verification,
    })
}
