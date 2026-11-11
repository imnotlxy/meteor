//! The commands of the encryption domain.

use super::{
    Call, CommandResult, Routed,
    support::{UnitResultExt, parse, unit},
};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{
    ErrorCode, HubError, KeyBackupStateData, OwnDeviceVerificationStatusData, RecoveryStateData,
    UserVerificationStatusData, UserVerificationStatusResponse, VerificationStatusResponse,
};
use meteor_matrix::{accounts::Account, crypto::Security, ops};
use serde::Deserialize;
use std::sync::Arc;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FlowArgs {
    user_id: String,
    flow_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UserArgs {
    user_id: String,
}

/// Whether the UI found a camera to scan the other device's QR code with.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VerifyDeviceArgs {
    device_id: String,
    #[serde(default)]
    can_scan_qr_code: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VerifyUserArgs {
    user_id: String,
    #[serde(default)]
    can_scan_qr_code: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AcceptFlowArgs {
    user_id: String,
    flow_id: String,
    #[serde(default)]
    can_scan_qr_code: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomArgs {
    room_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RecoveryKeyArgs {
    recovery_key: String,
}

#[derive(Deserialize)]
struct PasswordArgs {
    password: String,
}

fn security(account: &Arc<Account>) -> Result<Arc<Security>, HubError> {
    let session = account
        .session()
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "The account is not running"))?;
    Ok(session.security.clone())
}

fn text(text: String) -> CommandResult {
    CommandOutput::json(&text)
}

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "verification_status" => Ok(Box::pin(async move {
            match security(call.account()?) {
                Ok(security) => CommandOutput::json(&security.refreshed_status().await),
                Err(error) => CommandOutput::json(&VerificationStatusResponse {
                    own_device_status: OwnDeviceVerificationStatusData::Unknown,
                    recovery_state: RecoveryStateData::Unknown,
                    key_backup_state: KeyBackupStateData::Unknown,
                    devices: Vec::new(),
                    flows: Vec::new(),
                    error: Some(error.message),
                }),
            }
        })),
        "user_verification_status" => Ok(Box::pin(async move {
            let args: UserArgs = parse(call.args)?;
            match security(call.account()?) {
                Ok(security) => {
                    CommandOutput::json(&security.user_verification_status(&args.user_id).await)
                }
                Err(error) => CommandOutput::json(&UserVerificationStatusResponse {
                    user_id: args.user_id,
                    status: UserVerificationStatusData::Unknown,
                    error: Some(error.message),
                }),
            }
        })),
        "recover_with_key" => Ok(Box::pin(async move {
            let args: RecoveryKeyArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            security
                .recover(&args.recovery_key)
                .await
                .map_err(|error| error.to_hub("Recovery failed"))
                .unit()
        })),
        "enable_backup" => Ok(Box::pin(async move {
            let security = security(call.account()?)?;
            let key = security
                .enable_recovery()
                .await
                .map_err(|error| error.to_hub("Failed to enable backup"))?;
            text(key)
        })),
        "reset_backup" => Ok(Box::pin(async move {
            let security = security(call.account()?)?;
            let key = security
                .reset_recovery_key()
                .await
                .map_err(|error| error.to_hub("Failed to reset backup"))?;
            text(key)
        })),
        "start_sas_verification" => Ok(Box::pin(async move {
            let args: VerifyDeviceArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            text(
                security
                    .start_sas_verification(&args.device_id, args.can_scan_qr_code)
                    .await?,
            )
        })),
        "start_user_verification" => Ok(Box::pin(async move {
            let args: VerifyUserArgs = parse(call.args)?;
            let account = call.account()?;
            let security = security(account)?;
            let direct_chat = ops::create_direct_chat(account, &args.user_id);
            text(
                security
                    .start_user_verification(&args.user_id, args.can_scan_qr_code, direct_chat)
                    .await?,
            )
        })),
        "accept_sas_verification" => Ok(Box::pin(async move {
            let args: AcceptFlowArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            security
                .accept_verification(&args.user_id, &args.flow_id, args.can_scan_qr_code)
                .await
                .unit()
        })),
        "start_sas_comparison" => Ok(Box::pin(async move {
            let args: FlowArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            security
                .start_sas_comparison(&args.user_id, &args.flow_id)
                .await
                .unit()
        })),
        "cancel_sas_verification" => Ok(Box::pin(async move {
            let args: FlowArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            security
                .cancel_verification(&args.user_id, &args.flow_id)
                .await
                .unit()
        })),
        "confirm_sas_verification" => Ok(Box::pin(async move {
            let args: FlowArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            security
                .confirm_sas(&args.user_id, &args.flow_id)
                .await
                .unit()
        })),
        "mismatch_sas_verification" => Ok(Box::pin(async move {
            let args: FlowArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            security
                .report_sas_mismatch(&args.user_id, &args.flow_id)
                .await
                .unit()
        })),
        "confirm_qr_verification" => Ok(Box::pin(async move {
            let args: FlowArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            security
                .confirm_qr_scanned(&args.user_id, &args.flow_id)
                .await
                .unit()
        })),
        "deny_qr_verification" => Ok(Box::pin(async move {
            let args: FlowArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            security
                .deny_qr_scanned(&args.user_id, &args.flow_id)
                .await
                .unit()
        })),
        "scan_qr_verification" => Ok(Box::pin(async move {
            let args: FlowArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            CommandOutput::json(
                &security
                    .scan_qr_code(&args.user_id, &args.flow_id, &call.payload)
                    .await?,
            )
        })),
        "dismiss_sas_verification" => Ok(Box::pin(async move {
            let args: FlowArgs = parse(call.args)?;
            security(call.account()?)?.dismiss_verification(&args.user_id, &args.flow_id);
            unit()
        })),
        "start_identity_reset" => Ok(Box::pin(async move {
            let security = security(call.account()?)?;
            CommandOutput::json(&security.start_identity_reset().await?)
        })),
        "submit_identity_reset_password" => Ok(Box::pin(async move {
            let args: PasswordArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            CommandOutput::json(
                &security
                    .submit_identity_reset_password(args.password)
                    .await?,
            )
        })),
        "await_identity_reset_approval" => Ok(Box::pin(async move {
            let security = security(call.account()?)?;
            CommandOutput::json(&security.await_identity_reset_approval().await?)
        })),
        "retry_identity_reset_approval" => Ok(Box::pin(async move {
            security(call.account()?)?.retry_identity_reset_approval();
            unit()
        })),
        "cancel_identity_reset" => Ok(Box::pin(async move {
            if let Some(session) = call.account()?.session() {
                session.security.cancel_identity_reset();
            }
            unit()
        })),
        "room_identity_warnings" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            CommandOutput::json(&security.room_identity_warnings(&args.room_id)?)
        })),
        "acknowledge_identity_change" => Ok(Box::pin(async move {
            let args: UserArgs = parse(call.args)?;
            let security = security(call.account()?)?;
            security
                .acknowledge_identity_change(&args.user_id)
                .await
                .unit()
        })),
        _ => Err(call),
    }
}
