use super::{DartSignal, Deserialize, RustSignal, Serialize, SignalPiece};

#[derive(Deserialize, DartSignal)]
pub struct RequestVerificationStatus;

#[derive(Serialize, RustSignal)]
pub struct VerificationStatusResponse {
    pub own_device_status: OwnDeviceVerificationStatusData,
    pub recovery_state: RecoveryStateData,
    pub devices: Vec<VerificationDeviceData>,
    pub pending_sas_request: Option<PendingSasVerificationRequestData>,
    pub active_sas: Option<SasVerificationData>,
    pub error: Option<String>,
}

#[derive(Serialize, SignalPiece)]
pub enum OwnDeviceVerificationStatusData {
    Unknown,
    Verified,
    Unverified,
}

#[derive(Serialize, SignalPiece)]
pub enum RecoveryStateData {
    Unknown,
    Enabled,
    Disabled,
    Incomplete,
}

#[derive(Serialize, SignalPiece)]
pub struct VerificationDeviceData {
    pub device_id: String,
    pub display_name: Option<String>,
    pub is_current_device: bool,
    pub is_verified: bool,
    pub is_cross_signed: bool,
}

#[derive(Deserialize, DartSignal)]
pub struct RequestUserVerificationStatus {
    pub user_id: String,
}

#[derive(Serialize, RustSignal)]
pub struct UserVerificationStatusResponse {
    pub user_id: String,
    pub status: UserVerificationStatusData,
    pub error: Option<String>,
}

#[derive(Serialize, SignalPiece)]
pub enum UserVerificationStatusData {
    Unknown,
    Verified,
    Unverified,
    NoIdentity,
}

#[derive(Serialize, SignalPiece)]
pub struct PendingSasVerificationRequestData {
    pub user_id: String,
    pub device_id: String,
    pub we_started: bool,
}

#[derive(Serialize, SignalPiece)]
pub struct SasVerificationData {
    pub user_id: String,
    pub device_id: String,
    pub state: SasVerificationStateData,
    pub emojis: Vec<VerificationEmojiData>,
    pub we_started: bool,
    pub is_self_verification: bool,
}

#[derive(Serialize, SignalPiece)]
pub enum SasVerificationStateData {
    Requested,
    Accepted,
    ReadyToCompare,
    Confirmed,
    Done,
    Cancelled,
}

#[derive(Serialize, SignalPiece)]
pub struct VerificationEmojiData {
    pub symbol: String,
    pub description: String,
}

#[derive(Deserialize, DartSignal)]
pub struct RecoverWithKeyRequest {
    pub recovery_key: String,
}

#[derive(Serialize, RustSignal)]
pub struct RecoverWithKeyResponse {
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct EnableBackupRequest;

#[derive(Serialize, RustSignal)]
pub struct EnableBackupResponse {
    pub success: bool,
    pub recovery_key: Option<String>,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct ResetBackupRequest;

#[derive(Serialize, RustSignal)]
pub struct ResetBackupResponse {
    pub success: bool,
    pub recovery_key: Option<String>,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct StartSasVerificationRequest {
    pub device_id: String,
}

#[derive(Serialize, RustSignal)]
pub struct StartSasVerificationResponse {
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct StartUserVerificationRequest {
    pub user_id: String,
}

#[derive(Serialize, RustSignal)]
pub struct StartUserVerificationResponse {
    pub user_id: String,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct AcceptSasVerificationRequest;

#[derive(Serialize, RustSignal)]
pub struct AcceptSasVerificationResponse {
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct PollSasVerificationRequest;

#[derive(Deserialize, DartSignal)]
pub struct ConfirmSasVerificationRequest;

#[derive(Serialize, RustSignal)]
pub struct ConfirmSasVerificationResponse {
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct CancelSasVerificationRequest;
