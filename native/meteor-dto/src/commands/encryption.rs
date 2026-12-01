//! The arguments of the encryption commands.

use crate::Dart;
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FlowArgs {
    pub user_id: String,
    pub flow_id: String,
}

/// Whether the UI found a camera to scan the other device's QR code with.
#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct VerifyDeviceArgs {
    pub device_id: String,
    #[serde(default)]
    #[dart(default = "false")]
    pub can_scan_qr_code: bool,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct VerifyUserArgs {
    pub user_id: String,
    #[serde(default)]
    #[dart(default = "false")]
    pub can_scan_qr_code: bool,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AcceptFlowArgs {
    pub user_id: String,
    pub flow_id: String,
    #[serde(default)]
    #[dart(default = "false")]
    pub can_scan_qr_code: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RecoveryKeyArgs {
    pub recovery_key: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PasswordArgs {
    pub password: String,
}
