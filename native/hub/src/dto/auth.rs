use serde::Serialize;

pub struct LoginResponse {
    pub success: bool,
    pub error: Option<String>,
}

pub struct LogoutResponse {
    pub success: bool,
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
