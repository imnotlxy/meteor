use serde::Serialize;

pub struct LoginResponse {
    pub success: bool,
    pub error: Option<String>,
}

pub struct LogoutResponse {
    pub success: bool,
}

/// Coarse state of the sync loop, shown in the room list header.
///
/// Steady-state `/sync` is a long poll that is always in flight, so `Updating`
/// cannot mean "a request is pending". It means the client has not yet received
/// a successful response since (re)starting or since the last failure, i.e. the
/// room list may still be stale.
#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum SyncState {
    Connecting,
    Updating,
    Idle,
}

/// Sync loop state reported to Dart. While `Connecting`, `error` is a short
/// cause for the header, `error_details` the full error chain, and
/// `retry_at_millis` the Unix time of the next attempt.
#[derive(Serialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct SyncStatusData {
    pub state: SyncState,
    pub error: Option<String>,
    pub error_details: Option<String>,
    pub retry_at_millis: Option<u64>,
}

impl SyncStatusData {
    pub const fn without_error(state: SyncState) -> Self {
        Self {
            state,
            error: None,
            error_details: None,
            retry_at_millis: None,
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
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

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SsoIdentityProvider {
    pub id: String,
    pub name: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OAuthLoginUrlResponse {
    pub success: bool,
    pub auth_url: Option<String>,
    /// On mobile platforms the in-app webview needs this to know which
    /// navigation URL to intercept as the OAuth redirect.
    pub redirect_uri: Option<String>,
    pub error: Option<String>,
}
