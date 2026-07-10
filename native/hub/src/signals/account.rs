use super::{DartSignal, DartSignalBinary, Deserialize, RustSignal, Serialize};

#[derive(Deserialize, DartSignal)]
pub struct RequestAccountInfo;

#[derive(Deserialize, DartSignal)]
pub struct RequestAccountAvatar {
    pub avatar_url: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Deserialize, DartSignalBinary)]
pub struct UpdateAccountProfileRequest {
    pub display_name: Option<String>,
    pub update_avatar: bool,
    pub avatar_content_type: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct RequestIgnoredUsers;

#[derive(Deserialize, DartSignal)]
pub struct SetUserIgnoredRequest {
    pub user_id: String,
    pub ignored: bool,
}

#[derive(Serialize, RustSignal)]
pub struct AccountInfoResponse {
    pub matrix_id: Option<String>,
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct AccountAvatarResponse {
    pub avatar_url: String,
    pub success: bool,
    pub bytes: Option<Vec<u8>>,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct UpdateAccountProfileResponse {
    pub success: bool,
    pub error: Option<String>,
    pub matrix_id: Option<String>,
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct IgnoredUsersResponse {
    pub user_ids: Vec<String>,
    pub success: bool,
    pub error: Option<String>,
}

#[derive(Serialize, RustSignal)]
pub struct SetUserIgnoredResponse {
    pub user_id: String,
    pub ignored: bool,
    pub success: bool,
    pub error: Option<String>,
}
