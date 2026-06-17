use super::{DartSignal, Deserialize, RustSignal, Serialize, SignalPiece};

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

#[derive(Deserialize, DartSignal)]
pub struct ProbeLoginTypesRequest {
    pub server_name_or_url: String,
}

#[derive(Serialize, RustSignal)]
pub struct ProbeLoginTypesResponse {
    pub success: bool,
    pub homeserver_url: String,
    pub supports_password: bool,
    pub supports_sso: bool,
    /// When true, OAuth 2.0 aware clients must only offer the SSO flow and
    /// suppress the password form even if the server also supports it.
    pub sso_oauth_aware_preferred: bool,
    pub sso_identity_providers: Vec<SsoIdentityProvider>,
    pub error: Option<String>,
}

#[derive(Serialize, SignalPiece)]
pub struct SsoIdentityProvider {
    pub id: String,
    pub name: String,
}

#[derive(Deserialize, DartSignal)]
pub struct OAuthLoginRequest {
    pub server_name_or_url: String,
}

#[derive(Serialize, RustSignal)]
pub struct OAuthLoginUrlResponse {
    pub success: bool,
    pub auth_url: Option<String>,
    /// On mobile platforms the in-app webview needs this to know which
    /// navigation URL to intercept as the OAuth redirect.
    pub redirect_uri: Option<String>,
    pub error: Option<String>,
}

#[derive(Deserialize, DartSignal)]
pub struct OAuthAbortLoginRequest;

/// Sent by Dart on mobile platforms when the in-app webview's navigation
/// delegate intercepts the OAuth redirect URL.
#[derive(Deserialize, DartSignal)]
pub struct OAuthRedirectRequest {
    pub redirect_url: String,
}
