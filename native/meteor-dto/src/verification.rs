use crate::error::ErrorCode;
use serde::Serialize;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationStatusResponse {
    pub own_device_status: OwnDeviceVerificationStatusData,
    pub recovery_state: RecoveryStateData,
    pub key_backup_state: KeyBackupStateData,
    pub devices: Vec<VerificationDeviceData>,
    pub flows: Vec<VerificationFlowData>,
    pub error: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub enum OwnDeviceVerificationStatusData {
    Unknown,
    Verified,
    Unverified,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub enum RecoveryStateData {
    Unknown,
    Enabled,
    Disabled,
    Incomplete,
}

/// Mirrored by `KeyBackupState` in `lib/models/verification.dart`.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum KeyBackupStateData {
    /// The server could not be asked whether a backup exists.
    Unknown,
    /// This device holds the backup key and uploads to the backup.
    Active,
    /// The server holds a backup that this device has no key for.
    MissingKey,
    /// The server holds no backup.
    NotSetUp,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationDeviceData {
    pub device_id: String,
    pub display_name: Option<String>,
    pub is_current_device: bool,
    pub is_verified: bool,
    pub is_cross_signed: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UserVerificationStatusResponse {
    pub user_id: String,
    pub status: UserVerificationStatusData,
    pub error: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum UserVerificationStatusData {
    Unknown,
    Verified,
    Unverified,
    NoIdentity,
    /// The unverified identity changed since the user last accepted it.
    PinViolation,
    /// The identity changed after the user had verified it.
    VerificationViolation,
}

/// The members of a room whose identity changed without the user having
/// accepted the change yet.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RoomIdentityWarningsData {
    pub room_id: String,
    pub warnings: Vec<IdentityWarningData>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IdentityWarningData {
    pub user_id: String,
    pub display_name: String,
    pub kind: IdentityWarningKindData,
}

/// Users whose stored identity, or the user's trust in it, changed.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UserIdentitiesChangedData {
    pub user_ids: Vec<String>,
    /// The user's own identity changed, which can change whether any other
    /// identity counts as verified.
    pub own_identity_changed: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum IdentityWarningKindData {
    PinViolation,
    VerificationViolation,
}

/// One verification with another device or user, from the request until the
/// UI dismisses its outcome. Keyed by `(user_id, flow_id)`.
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationFlowData {
    pub user_id: String,
    /// Empty until the other side answers a request sent to all of a user's
    /// devices.
    pub device_id: String,
    pub flow_id: String,
    /// Whether this device sent the request.
    pub we_started: bool,
    pub is_self_verification: bool,
    pub state: VerificationFlowStateData,
    /// Whether the user can start the emoji comparison: we accepted the
    /// request and the other side has not started it, or we show a QR code
    /// and the other side can compare emoji as well.
    pub can_start: bool,
    /// Whether the user can scan the other device's QR code: this device
    /// said it can scan, the other one that it can show one, and nothing
    /// was scanned or compared yet.
    pub can_scan_qr_code: bool,
    /// Set from `ready_to_compare` on.
    pub emojis: Vec<VerificationEmojiData>,
    /// Set while `showing_qr_code`.
    pub qr_code: Option<VerificationQrCodeData>,
    /// Set once the flow is `cancelled`.
    pub cancellation: Option<VerificationCancellationData>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum VerificationFlowStateData {
    /// Waiting for the other side, or the user, to accept the request.
    Requested,
    /// Accepted; waiting for the emoji comparison to begin.
    Ready,
    /// Accepted, and this device shows a QR code for the other one to scan.
    ShowingQrCode,
    /// The other device scanned our QR code. The user still has to confirm
    /// that it shows the verification as successful.
    QrScanned,
    ReadyToCompare,
    /// We confirmed; waiting for the other side.
    Confirmed,
    Done,
    Cancelled,
}

/// Why a verification request or emoji comparison ended without success.
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationCancellationData {
    pub user_id: String,
    pub flow_id: String,
    pub is_self_verification: bool,
    pub cancelled_by_us: bool,
    pub code: VerificationCancelCodeData,
    pub reason: String,
}

/// Mirrors the Matrix `m.key.verification.cancel` codes. `Failed` marks flows
/// that stopped because of a local error rather than a cancel event.
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum VerificationCancelCodeData {
    User,
    Timeout,
    UnknownTransaction,
    UnknownMethod,
    UnexpectedMessage,
    KeyMismatch,
    UserMismatch,
    InvalidMessage,
    Accepted,
    MismatchedCommitment,
    MismatchedSas,
    Other,
    Failed,
    /// The user said the device that scanned our QR code did not show the
    /// verification as successful.
    ScanNotConfirmed,
}

/// What came of the user scanning the other device's QR code. Mirrored by
/// `QrScanResult` in `lib/models/verification.dart`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum VerificationScanResultData {
    /// The code is the other device's: the flow goes on, waiting for it to
    /// confirm.
    Scanned,
    /// The code is no Matrix verification code at all.
    NotVerificationCode,
    /// The code belongs to another verification, as an old one would.
    OtherVerification,
    /// The code shows keys other than those of the devices being verified,
    /// so the flow was cancelled.
    KeysMismatch,
    /// The flow can no longer take a scan: it moved on or ended.
    TooLate,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationEmojiData {
    pub symbol: String,
    pub description: String,
}

/// The modules of a QR code, without the quiet zone around it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationQrCodeData {
    /// Modules per side.
    pub size: usize,
    /// Row by row, `1` for a dark module and `0` for a light one.
    pub modules: String,
}

/// Outcome of downloading the keys of a room's undecryptable messages from key
/// backup. Mirrored by `RoomKeyDownload` in `lib/services/native/hub.dart`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum RoomKeyDownloadStatus {
    #[default]
    Complete,
    /// This device has no access to key backup; retrying cannot help until
    /// the user verifies it or enters the recovery key.
    BackupUnavailable,
    /// The backup does not contain some of the keys; retrying cannot help.
    KeysNotInBackup,
    Failed,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RoomKeyDownloadData {
    pub room_id: String,
    pub status: RoomKeyDownloadStatus,
    pub error_code: Option<ErrorCode>,
    /// The raw error, shown only with "Show more error messages".
    pub details: Option<String>,
}

/// Where an encryption identity reset stands after a command drove it.
#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum IdentityResetStep {
    Done,
    /// `password_rejected` once the homeserver turned a password down.
    #[serde(rename_all = "camelCase")]
    PasswordRequired {
        password_rejected: bool,
    },
    /// The user approves the reset at `approval_url`, then the UI waits for it.
    #[serde(rename = "oauthApprovalRequired", rename_all = "camelCase")]
    OAuthApprovalRequired {
        approval_url: String,
    },
    /// Cancelled while the command waited.
    Cancelled,
}
