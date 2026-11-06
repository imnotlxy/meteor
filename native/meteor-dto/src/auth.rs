use crate::error::{ErrorCode, HubError};
use serde::{Deserialize, Serialize};

pub struct LoginResponse {
    pub success: bool,
    pub error: Option<HubError>,
}

/// Coarse state of the sliding sync service, shown in the room list header.
///
/// Steady-state sync is a long poll that is always in flight, so `Updating`
/// cannot mean "a request is pending". It means the room list has not caught
/// up since (re)starting or since the last failure, i.e. it may still be
/// stale. `Connecting` means the server is unreachable or sync is restarting.
#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum SyncState {
    Connecting,
    Updating,
    Idle,
}

/// Sync state reported to Dart. While `Connecting`, `error_code` is why sync
/// fails (if known), `error_details` the full error chain, and
/// `retry_at_millis` the Unix time of the next attempt when one is scheduled;
/// it is absent while the server is polled continuously in offline mode.
/// `persistent` marks errors that automatic retries cannot fix (e.g. a server
/// without sliding sync), so the UI keeps them visible instead of treating
/// them as a passing connection problem.
#[derive(Serialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct SyncStatusData {
    pub state: SyncState,
    /// Why sync fails, for the app to put into words.
    pub error_code: Option<ErrorCode>,
    /// The raw English error, for those who asked for more error messages.
    pub error_details: Option<String>,
    pub retry_at_millis: Option<u64>,
    pub persistent: bool,
}

impl SyncStatusData {
    pub const fn without_error(state: SyncState) -> Self {
        Self {
            state,
            error_code: None,
            error_details: None,
            retry_at_millis: None,
            persistent: false,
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
    /// Whether SSO goes through OAuth 2.0 rather than `m.login.sso`.
    pub supports_oauth: bool,
    /// When true, OAuth 2.0 aware clients must only offer the SSO flow and
    /// suppress the password form even if the server also supports it.
    pub sso_oauth_aware_preferred: bool,
    pub sso_identity_providers: Vec<SsoIdentityProvider>,
    /// Returned to Dart as the command error instead.
    #[serde(skip)]
    pub error: Option<HubError>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SsoIdentityProvider {
    pub id: String,
    pub name: String,
    /// An `mxc://` URI, for `sso_provider_icon`.
    pub icon: Option<String>,
}

/// Where a browser login goes.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BrowserLoginUrl {
    /// Names the attempt to abort or complete, and which `login_completed`
    /// event is its outcome.
    pub attempt: u64,
    pub auth_url: String,
    /// On mobile platforms the in-app webview needs this to know which
    /// navigation URL to intercept as the redirect.
    pub redirect_uri: Option<String>,
}

/// What the browser shows once it came back, in the language of the app.
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BrowserLoginPage {
    pub finishing_title: String,
    pub success_title: String,
    pub success_message: String,
    pub failure_title: String,
    pub failure_message: String,
}
