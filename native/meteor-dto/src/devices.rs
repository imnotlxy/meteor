use crate::Dart;
use serde::Serialize;

/// A session of the current account, merging the server device list with the
/// local crypto store's verification knowledge.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfoData {
    pub device_id: String,
    pub display_name: Option<String>,
    pub last_seen_ip: Option<String>,
    /// Milliseconds since the Unix epoch.
    #[dart(name = "lastSeenAt", reads_as = "DateTime")]
    pub last_seen_ts: Option<u64>,
    pub is_current_device: bool,
    /// False for devices that never uploaded encryption keys; such devices
    /// cannot be verified.
    pub has_encryption_keys: bool,
    pub is_verified: bool,
    pub is_cross_signed: bool,
}

/// Outcome of a `delete_device` attempt. Deleting a device needs
/// user-interactive auth, so the first attempt may ask the UI to collect a
/// password or to redirect the user to the OAuth account management page.
#[derive(Debug, Serialize, Dart)]
#[serde(rename_all = "camelCase", tag = "kind")]
#[dart(prefix = "Device")]
pub enum DeleteDeviceOutcome {
    Deleted,
    PasswordRequired,
    #[serde(rename_all = "camelCase")]
    AccountManagementRequired {
        url: Option<String>,
    },
}
