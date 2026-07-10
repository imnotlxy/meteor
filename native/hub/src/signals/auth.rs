use super::{DartSignal, Deserialize, RustSignal, Serialize};

#[derive(Deserialize, DartSignal)]
pub struct StorageConfigRequest {
    pub data_dir: String,
}

#[derive(Deserialize, DartSignal)]
pub struct LoginRequest {
    pub homeserver_url: String,
    pub username: String,
    pub password: String,
}

#[derive(Serialize, RustSignal)]
pub struct LoginResponse {
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct LogoutRequest;

#[derive(Serialize, RustSignal)]
pub struct LogoutResponse {
    pub success: bool,
}

#[derive(Serialize, RustSignal)]
pub struct SessionRestoreResponse {
    pub restored: bool,
}
