//! Encryption recovery and SAS verification flows.

use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
};

use futures_util::StreamExt;
use matrix_sdk::{
    Client, Room,
    encryption::{
        VerificationState,
        recovery::RecoveryState,
        verification::{
            CancelInfo, SasState, SasVerification, VerificationRequest, VerificationRequestState,
        },
    },
    ruma::{
        DeviceId, OwnedUserId, UserId,
        events::{
            key::verification::{
                VerificationMethod, accept::SyncKeyVerificationAcceptEvent, cancel::CancelCode,
                key::SyncKeyVerificationKeyEvent, request::ToDeviceKeyVerificationRequestEvent,
                start::SyncKeyVerificationStartEvent,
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
    VerificationCancelCodeData, VerificationCancellationData, VerificationDeviceData,
    VerificationEmojiData, VerificationStatusResponse,
};

#[derive(Clone)]
struct PendingSasVerificationRequest {
    user_id: String,
    device_id: String,
    flow_id: String,
    we_started: bool,
    request: VerificationRequest,
}

#[derive(Clone)]
struct ActiveSasVerification {
    user_id: String,
    device_id: String,
    flow_id: String,
    sas: SasVerification,
}

/// Requests are keyed by `(user_id, flow_id)`, so several users (or devices)
/// can ask for verification at once without overwriting each other.
static PENDING_SAS_REQUESTS: Lazy<RwLock<Vec<PendingSasVerificationRequest>>> =
    Lazy::new(|| RwLock::new(Vec::new()));
static ACTIVE_SAS: Lazy<RwLock<Option<ActiveSasVerification>>> = Lazy::new(|| RwLock::new(None));
/// The request, its SAS and local failures can all observe the end of the same
/// flow; this keeps `verification_cancelled` to one event per flow.
static REPORTED_CANCELLATIONS: Lazy<Mutex<HashSet<(String, String)>>> =
    Lazy::new(|| Mutex::new(HashSet::new()));

pub(super) async fn clear_verification_state() {
    PENDING_SAS_REQUESTS.write().await.clear();
    *ACTIVE_SAS.write().await = None;
    reported_cancellations().clear();
}

fn reported_cancellations() -> std::sync::MutexGuard<'static, HashSet<(String, String)>> {
    REPORTED_CANCELLATIONS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub(super) fn register_verification_handlers(client: &Client) {
    register_verification_request_handler(client);
    register_room_verification_request_handler(client);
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

fn register_room_verification_start_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncKeyVerificationStartEvent, client: Client| async move {
            spawn(async move {
                if let Some(event) = event.as_original() {
                    let user_id = event.sender.to_owned();
                    let flow_id = event.content.relates_to.event_id.as_str().to_owned();
                    activate_room_sas_from_event(client, user_id, flow_id, true).await;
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
                    activate_room_sas_from_event(client, user_id, flow_id, false).await;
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
                    activate_room_sas_from_event(client, user_id, flow_id, false).await;
                }
            });
        },
    );
}

/// Picks up in-room SAS flows from their events. Flows that are not ours (for
/// example two other members verifying each other in a shared room) are never
/// found by the SDK and are ignored.
async fn activate_room_sas_from_event(
    client: Client,
    user_id: OwnedUserId,
    flow_id: String,
    is_start_event: bool,
) {
    let Some(own_user_id) = client.user_id() else {
        return;
    };
    if user_id.as_str() == own_user_id.as_str() {
        return;
    }
    if is_start_event && has_active_sas().await {
        return;
    }

    let Some(sas) = wait_for_sas_verification(&client, &user_id, &flow_id).await else {
        return;
    };

    if let Err(error) = accept_sas_if_needed(&sas).await {
        report_verification_failure(user_id.as_str(), &flow_id, false, error).await;
        let _ = sas.cancel().await;
        return;
    }

    let device_id = sas.other_device().device_id().to_string();
    set_active_sas_verification(user_id.to_string(), device_id, flow_id, sas).await;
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

    store_pending_sas_verification_request(PendingSasVerificationRequest {
        user_id: event.sender.to_string(),
        device_id: event.content.from_device.to_string(),
        flow_id: event.content.transaction_id.to_string(),
        we_started: false,
        request,
    })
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

    store_pending_sas_verification_request(PendingSasVerificationRequest {
        user_id: event.sender.to_string(),
        device_id: content.from_device.to_string(),
        flow_id: event.event_id.to_string(),
        we_started: false,
        request,
    })
    .await;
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

async fn store_pending_sas_verification_request(pending: PendingSasVerificationRequest) {
    if pending.request.is_done() || pending.request.is_cancelled() {
        return;
    }

    let is_new = {
        let mut pending_guard = PENDING_SAS_REQUESTS.write().await;
        let existing = pending_guard.iter_mut().find(|existing| {
            existing.user_id == pending.user_id && existing.flow_id == pending.flow_id
        });
        match existing {
            Some(existing) => {
                *existing = pending.clone();
                false
            }
            None => {
                pending_guard.push(pending.clone());
                true
            }
        }
    };

    if is_new {
        spawn_verification_request_listener(pending.user_id, pending.flow_id, pending.request);
    }
    crate::ffi::events::verification_status(&current_verification_status().await);
}

async fn remove_pending_sas_verification_request(
    user_id: &str,
    flow_id: &str,
) -> Option<PendingSasVerificationRequest> {
    let mut pending_guard = PENDING_SAS_REQUESTS.write().await;
    let index = pending_guard
        .iter()
        .position(|pending| pending.user_id == user_id && pending.flow_id == flow_id)?;
    Some(pending_guard.remove(index))
}

async fn find_pending_sas_verification_request(
    user_id: &str,
    flow_id: &str,
) -> Option<PendingSasVerificationRequest> {
    let pending_guard = PENDING_SAS_REQUESTS.read().await;
    pending_guard
        .iter()
        .find(|pending| pending.user_id == user_id && pending.flow_id == flow_id)
        .cloned()
}

/// Reports the end of a request (declined, cancelled by either side, timed
/// out, accepted elsewhere) and drops it from the pending list, whether or not
/// the UI is currently showing it.
fn spawn_verification_request_listener(
    user_id: String,
    flow_id: String,
    request: VerificationRequest,
) {
    spawn(async move {
        let mut changes = request.changes();
        let mut state = Some(request.state());
        while let Some(current_state) = state {
            match current_state {
                VerificationRequestState::Cancelled(info) => {
                    report_verification_cancellation(
                        &user_id,
                        &flow_id,
                        request.is_self_verification(),
                        &info,
                    );
                    break;
                }
                VerificationRequestState::Done => break,
                _ => {}
            }
            state = changes.next().await;
        }

        if remove_pending_sas_verification_request(&user_id, &flow_id)
            .await
            .is_some()
        {
            crate::ffi::events::verification_status(&current_verification_status().await);
        }
    });
}

fn report_verification_cancellation(
    user_id: &str,
    flow_id: &str,
    is_self_verification: bool,
    info: &CancelInfo,
) {
    emit_verification_cancellation(VerificationCancellationData {
        user_id: user_id.to_owned(),
        flow_id: flow_id.to_owned(),
        is_self_verification,
        cancelled_by_us: info.cancelled_by_us(),
        code: cancel_code_data(info.cancel_code()),
        reason: info.reason().to_owned(),
    });
}

/// Reports a flow that could not continue because of a local error, so the UI
/// leaves its waiting state instead of waiting for events that never come.
async fn report_verification_failure(
    user_id: &str,
    flow_id: &str,
    is_self_verification: bool,
    error: String,
) {
    remove_pending_sas_verification_request(user_id, flow_id).await;
    emit_verification_cancellation(VerificationCancellationData {
        user_id: user_id.to_owned(),
        flow_id: flow_id.to_owned(),
        is_self_verification,
        cancelled_by_us: true,
        code: VerificationCancelCodeData::Failed,
        reason: error,
    });
    crate::ffi::events::verification_status(&current_verification_status().await);
}

fn emit_verification_cancellation(cancellation: VerificationCancellationData) {
    let key = (cancellation.user_id.clone(), cancellation.flow_id.clone());
    if !reported_cancellations().insert(key) {
        return;
    }
    crate::ffi::events::verification_cancelled(&cancellation);
}

fn cancel_code_data(code: &CancelCode) -> VerificationCancelCodeData {
    match code {
        CancelCode::User => VerificationCancelCodeData::User,
        CancelCode::Timeout => VerificationCancelCodeData::Timeout,
        CancelCode::UnknownTransaction => VerificationCancelCodeData::UnknownTransaction,
        CancelCode::UnknownMethod => VerificationCancelCodeData::UnknownMethod,
        CancelCode::UnexpectedMessage => VerificationCancelCodeData::UnexpectedMessage,
        CancelCode::KeyMismatch => VerificationCancelCodeData::KeyMismatch,
        CancelCode::UserMismatch => VerificationCancelCodeData::UserMismatch,
        CancelCode::InvalidMessage => VerificationCancelCodeData::InvalidMessage,
        CancelCode::Accepted => VerificationCancelCodeData::Accepted,
        CancelCode::MismatchedCommitment => VerificationCancelCodeData::MismatchedCommitment,
        CancelCode::MismatchedSas => VerificationCancelCodeData::MismatchedSas,
        _ => VerificationCancelCodeData::Other,
    }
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
            pending_sas_requests: Vec::new(),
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

    let pending_sas_requests = current_pending_sas_requests().await;
    let active_sas = current_active_sas().await;

    Ok(VerificationStatusResponse {
        own_device_status,
        recovery_state,
        devices,
        pending_sas_requests,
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
    spawn_verification_request_listener(
        user_id.clone(),
        request.flow_id().to_owned(),
        request.clone(),
    );
    spawn_sas_from_request(user_id, request);

    Ok(())
}

pub async fn start_user_verification(user_id: String) -> Result<(), String> {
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

    store_pending_sas_verification_request(PendingSasVerificationRequest {
        user_id: user_id.clone(),
        device_id: String::new(),
        flow_id: request.flow_id().to_owned(),
        we_started: true,
        request: request.clone(),
    })
    .await;
    spawn_sas_from_request(user_id, request);

    Ok(())
}

pub async fn accept_pending_sas_verification(
    user_id: String,
    flow_id: String,
) -> Result<(), String> {
    let Some(pending_request) = find_pending_sas_verification_request(&user_id, &flow_id).await
    else {
        return Err("The verification request is no longer active".to_string());
    };

    pending_request
        .request
        .accept_with_methods(vec![VerificationMethod::SasV1])
        .await
        .map_err(|e| format!("Failed to accept verification request: {e}"))?;

    remove_pending_sas_verification_request(&user_id, &flow_id).await;
    crate::ffi::events::verification_status(&current_verification_status().await);
    spawn_sas_from_request(user_id, pending_request.request);

    Ok(())
}

pub async fn cancel_pending_sas_verification(user_id: String, flow_id: String) {
    if let Some(pending_request) = remove_pending_sas_verification_request(&user_id, &flow_id).await
    {
        let _ = pending_request.request.cancel().await;
    }
    crate::ffi::events::verification_status(&current_verification_status().await);
}

/// Follows a request until it turns into an emoji comparison. Cancellations
/// are reported by the request listener; anything else that stops the flow is
/// reported here and the request is cancelled so the other side stops waiting.
fn spawn_sas_from_request(user_id: String, request: VerificationRequest) {
    spawn(async move {
        let flow_id = request.flow_id().to_owned();
        match wait_for_sas(&request).await {
            Ok(Some(sas)) => {
                let device_id = sas.other_device().device_id().to_string();
                set_active_sas_verification(user_id, device_id, flow_id, sas).await;
            }
            Ok(None) => {}
            Err(error) => {
                if has_active_sas_for_flow(&user_id, &flow_id).await {
                    return;
                }
                report_verification_failure(
                    &user_id,
                    &flow_id,
                    request.is_self_verification(),
                    error,
                )
                .await;
                let _ = request.cancel().await;
            }
        }
    });
}

async fn send_verification_status_error(error: String) {
    let mut status = current_verification_status().await;
    status.error = Some(error);
    crate::ffi::events::verification_status(&status);
}

/// Resolves to `None` when the request ended without an emoji comparison
/// (cancelled, or finished with another method).
async fn wait_for_sas(request: &VerificationRequest) -> Result<Option<SasVerification>, String> {
    let mut changes = request.changes();
    let mut state = Some(request.state());
    while let Some(current_state) = state {
        match current_state {
            VerificationRequestState::Ready { .. } if request.we_started() => {
                return start_sas_verification_flow(request).await.map(Some);
            }
            VerificationRequestState::Transitioned { verification } => {
                let sas = verification.sas().ok_or_else(|| {
                    "The other device chose an unsupported verification method".to_string()
                })?;
                accept_sas_if_needed(&sas).await?;
                return Ok(Some(sas));
            }
            VerificationRequestState::Cancelled(_) | VerificationRequestState::Done => {
                return Ok(None);
            }
            _ => {}
        }
        state = changes.next().await;
    }

    Err("Verification request ended unexpectedly".to_string())
}

async fn start_sas_verification_flow(
    request: &VerificationRequest,
) -> Result<SasVerification, String> {
    request
        .start_sas()
        .await
        .map_err(|e| format!("Failed to start emoji verification: {}", e))?
        .ok_or_else(|| "The other device does not support emoji verification".to_string())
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

async fn set_active_sas_verification(
    user_id: String,
    device_id: String,
    flow_id: String,
    sas: SasVerification,
) {
    remove_pending_sas_verification_request(&user_id, &flow_id).await;

    let mut sas_guard = ACTIVE_SAS.write().await;
    if let Some(active_sas) = sas_guard.as_ref()
        && active_sas.user_id == user_id
        && active_sas.flow_id == flow_id
        && sas_state_rank(&sas.state()) < sas_state_rank(&active_sas.sas.state())
    {
        return;
    }
    *sas_guard = Some(ActiveSasVerification {
        user_id: user_id.clone(),
        device_id,
        flow_id: flow_id.clone(),
        sas: sas.clone(),
    });
    drop(sas_guard);

    spawn_sas_state_listener(user_id, flow_id, sas);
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

fn spawn_sas_state_listener(user_id: String, flow_id: String, sas: SasVerification) {
    spawn(async move {
        let mut changes = sas.changes();
        while let Some(state) = changes.next().await {
            if let SasState::Cancelled(info) = &state {
                report_verification_cancellation(
                    &user_id,
                    &flow_id,
                    sas.is_self_verification(),
                    info,
                );
            }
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

async fn current_active_sas_verification() -> Result<ActiveSasVerification, String> {
    let sas_guard = ACTIVE_SAS.read().await;
    sas_guard
        .as_ref()
        .cloned()
        .ok_or_else(|| "No active emoji verification".to_string())
}

pub async fn confirm_sas_verification() -> Result<(), String> {
    let active_sas = current_active_sas_verification().await?;

    active_sas
        .sas
        .confirm()
        .await
        .map_err(|e| format!("Failed to confirm verification: {}", e))?;

    crate::ffi::events::verification_status(&current_verification_status().await);
    Ok(())
}

pub async fn mismatch_sas_verification() -> Result<(), String> {
    let active_sas = current_active_sas_verification().await?;

    active_sas
        .sas
        .mismatch()
        .await
        .map_err(|e| format!("Failed to report mismatching emoji: {}", e))?;

    crate::ffi::events::verification_status(&current_verification_status().await);
    Ok(())
}

async fn has_active_sas() -> bool {
    let sas_guard = ACTIVE_SAS.read().await;
    sas_guard.is_some()
}

async fn has_active_sas_for_flow(user_id: &str, flow_id: &str) -> bool {
    let sas_guard = ACTIVE_SAS.read().await;
    sas_guard
        .as_ref()
        .is_some_and(|active_sas| active_sas.user_id == user_id && active_sas.flow_id == flow_id)
}

pub async fn cancel_sas_verification() {
    let active_sas = {
        let mut sas_guard = ACTIVE_SAS.write().await;
        sas_guard.take()
    };

    if let Some(active_sas) = active_sas {
        let _ = active_sas.sas.cancel().await;
    }
    crate::ffi::events::verification_status(&current_verification_status().await);
}

async fn current_pending_sas_requests() -> Vec<PendingSasVerificationRequestData> {
    let pending_requests = {
        let mut pending_guard = PENDING_SAS_REQUESTS.write().await;
        pending_guard
            .retain(|pending| !pending.request.is_done() && !pending.request.is_cancelled());
        pending_guard.clone()
    };

    pending_requests
        .into_iter()
        .map(|pending| PendingSasVerificationRequestData {
            user_id: pending.user_id,
            device_id: pending.device_id,
            flow_id: pending.flow_id,
            we_started: pending.we_started,
        })
        .collect()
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
        drop(sas_guard);
        if let Some(info) = active_sas.sas.cancel_info() {
            report_verification_cancellation(
                &active_sas.user_id,
                &active_sas.flow_id,
                active_sas.sas.is_self_verification(),
                &info,
            );
        }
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
        flow_id: active_sas.flow_id,
        state,
        emojis,
        we_started,
        is_self_verification,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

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
