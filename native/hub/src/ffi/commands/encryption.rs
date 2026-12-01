//! The commands of the encryption domain.

use super::Call;
use meteor_dto::HubResult;
use meteor_dto::{
    AcceptFlowArgs, FlowArgs, IdentityResetStep, KeyBackupStateData,
    OwnDeviceVerificationStatusData, PasswordArgs, RecoveryKeyArgs, RecoveryStateData, RoomArgs,
    RoomIdentityWarningsData, UserArgs, UserVerificationStatusData, UserVerificationStatusResponse,
    VerificationScanResultData, VerificationStatusResponse, VerifyDeviceArgs, VerifyUserArgs,
};
use meteor_matrix::{accounts::Account, crypto::Security, error::Context, ops};
use std::sync::Arc;

fn security(account: &Account) -> HubResult<Arc<Security>> {
    Ok(super::session_of(account)?.security.clone())
}

pub(super) async fn verification_status(call: Call<'_>) -> HubResult<VerificationStatusResponse> {
    match security(call.account()?) {
        Ok(security) => Ok(security.refreshed_status().await),
        Err(error) => Ok(VerificationStatusResponse {
            own_device_status: OwnDeviceVerificationStatusData::Unknown,
            recovery_state: RecoveryStateData::Unknown,
            key_backup_state: KeyBackupStateData::Unknown,
            devices: Vec::new(),
            flows: Vec::new(),
            error: Some(error.message),
        }),
    }
}

pub(super) async fn user_verification_status(
    call: Call<'_>,
    args: UserArgs,
) -> HubResult<UserVerificationStatusResponse> {
    match security(call.account()?) {
        Ok(security) => Ok(security.user_verification_status(&args.user_id).await),
        Err(error) => Ok(UserVerificationStatusResponse {
            user_id: args.user_id,
            status: UserVerificationStatusData::Unknown,
            error: Some(error.message),
        }),
    }
}

pub(super) async fn recover_with_key(call: Call<'_>, args: RecoveryKeyArgs) -> HubResult<()> {
    let security = security(call.account()?)?;
    Ok(security
        .recover(&args.recovery_key)
        .await
        .context("Recovery failed")?)
}

pub(super) async fn enable_backup(call: Call<'_>) -> HubResult<String> {
    let security = security(call.account()?)?;
    let key = security
        .enable_recovery()
        .await
        .context("Failed to enable backup")?;
    Ok(key)
}

pub(super) async fn reset_backup(call: Call<'_>) -> HubResult<String> {
    let security = security(call.account()?)?;
    let key = security
        .reset_recovery_key()
        .await
        .context("Failed to reset backup")?;
    Ok(key)
}

pub(super) async fn start_sas_verification(
    call: Call<'_>,
    args: VerifyDeviceArgs,
) -> HubResult<String> {
    let security = security(call.account()?)?;
    Ok(security
        .start_sas_verification(&args.device_id, args.can_scan_qr_code)
        .await?)
}

pub(super) async fn start_user_verification(
    call: Call<'_>,
    args: VerifyUserArgs,
) -> HubResult<String> {
    let account = call.account()?;
    let security = security(account)?;
    let direct_chat = ops::create_direct_chat(account, &args.user_id);
    Ok(security
        .start_user_verification(&args.user_id, args.can_scan_qr_code, direct_chat)
        .await?)
}

pub(super) async fn accept_sas_verification(call: Call<'_>, args: AcceptFlowArgs) -> HubResult<()> {
    let security = security(call.account()?)?;
    Ok(security
        .accept_verification(&args.user_id, &args.flow_id, args.can_scan_qr_code)
        .await?)
}

pub(super) async fn start_sas_comparison(call: Call<'_>, args: FlowArgs) -> HubResult<()> {
    let security = security(call.account()?)?;
    Ok(security
        .start_sas_comparison(&args.user_id, &args.flow_id)
        .await?)
}

pub(super) async fn cancel_sas_verification(call: Call<'_>, args: FlowArgs) -> HubResult<()> {
    let security = security(call.account()?)?;
    Ok(security
        .cancel_verification(&args.user_id, &args.flow_id)
        .await?)
}

pub(super) async fn confirm_sas_verification(call: Call<'_>, args: FlowArgs) -> HubResult<()> {
    let security = security(call.account()?)?;
    Ok(security.confirm_sas(&args.user_id, &args.flow_id).await?)
}

pub(super) async fn mismatch_sas_verification(call: Call<'_>, args: FlowArgs) -> HubResult<()> {
    let security = security(call.account()?)?;
    Ok(security
        .report_sas_mismatch(&args.user_id, &args.flow_id)
        .await?)
}

pub(super) async fn confirm_qr_verification(call: Call<'_>, args: FlowArgs) -> HubResult<()> {
    let security = security(call.account()?)?;
    Ok(security
        .confirm_qr_scanned(&args.user_id, &args.flow_id)
        .await?)
}

pub(super) async fn deny_qr_verification(call: Call<'_>, args: FlowArgs) -> HubResult<()> {
    let security = security(call.account()?)?;
    Ok(security
        .deny_qr_scanned(&args.user_id, &args.flow_id)
        .await?)
}

pub(super) async fn scan_qr_verification(
    call: Call<'_>,
    args: FlowArgs,
) -> HubResult<VerificationScanResultData> {
    let security = security(call.account()?)?;
    Ok(security
        .scan_qr_code(&args.user_id, &args.flow_id, &call.payload)
        .await?)
}

pub(super) async fn dismiss_sas_verification(call: Call<'_>, args: FlowArgs) -> HubResult<()> {
    security(call.account()?)?.dismiss_verification(&args.user_id, &args.flow_id);
    Ok(())
}

pub(super) async fn start_identity_reset(call: Call<'_>) -> HubResult<IdentityResetStep> {
    let security = security(call.account()?)?;
    Ok(security.start_identity_reset().await?)
}

pub(super) async fn submit_identity_reset_password(
    call: Call<'_>,
    args: PasswordArgs,
) -> HubResult<IdentityResetStep> {
    let security = security(call.account()?)?;
    Ok(security
        .submit_identity_reset_password(args.password)
        .await?)
}

pub(super) async fn await_identity_reset_approval(call: Call<'_>) -> HubResult<IdentityResetStep> {
    let security = security(call.account()?)?;
    Ok(security.await_identity_reset_approval().await?)
}

pub(super) async fn retry_identity_reset_approval(call: Call<'_>) -> HubResult<()> {
    security(call.account()?)?.retry_identity_reset_approval();
    Ok(())
}

pub(super) async fn cancel_identity_reset(call: Call<'_>) -> HubResult<()> {
    if let Some(session) = call.account()?.session() {
        session.security.cancel_identity_reset();
    }
    Ok(())
}

pub(super) async fn room_identity_warnings(
    call: Call<'_>,
    args: RoomArgs,
) -> HubResult<RoomIdentityWarningsData> {
    let security = security(call.account()?)?;
    Ok(security.room_identity_warnings(&args.room_id)?)
}

pub(super) async fn acknowledge_identity_change(call: Call<'_>, args: UserArgs) -> HubResult<()> {
    let security = security(call.account()?)?;
    Ok(security.acknowledge_identity_change(&args.user_id).await?)
}
