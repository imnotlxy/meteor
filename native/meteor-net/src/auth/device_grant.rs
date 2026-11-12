//! The OAuth 2.0 device authorization grant (RFC 8628): a device without a
//! browser of its own asks for a code, and someone approves that code where
//! they are signed in already. A QR code login is this grant, with the other
//! device opening the page.

use super::{
    UnfinishedLogin,
    oauth::{self, API_SCOPE, CLIENT_URI, DEVICE_SCOPE_PREFIX, Issued},
};
use crate::{
    error::{NetError, OAuthError, OAuthTokenError, TransportError},
    transport::Net,
};
use http::StatusCode;
use oauth2::{
    ClientId, DeviceAuthorizationUrl, DeviceCodeErrorResponse, DeviceCodeErrorResponseType, Scope,
    StandardDeviceAuthorizationResponse, TokenUrl, basic::BasicClient,
};
use oauth2_reqwest::ReqwestClient;
use ruma::{DeviceId, OwnedDeviceId};
use serde_json::json;
use tokio::time::Instant;
use url::Url;

const DEVICE_CODE_GRANT: &str = "urn:ietf:params:oauth:grant-type:device_code";

/// Whether the authorization server of `net`'s homeserver hands out device
/// codes, which is what its QR code login rests on.
pub async fn is_supported(net: &Net) -> Result<bool, NetError> {
    match oauth::server_metadata(net).await {
        Ok(metadata) => Ok(metadata.device_authorization_endpoint.is_some()),
        Err(OAuthError::NotSupported) => Ok(false),
        Err(error) => Err(error.into()),
    }
}

/// A code waiting to be approved.
pub struct DeviceGrant {
    client_id: String,
    device_id: OwnedDeviceId,
    token_endpoint: Url,
    revocation_endpoint: Url,
    response: StandardDeviceAuthorizationResponse,
    expires: Instant,
}

impl std::fmt::Debug for DeviceGrant {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("DeviceGrant")
            .field("client_id", &self.client_id)
            .field("device_id", &self.device_id)
            .finish_non_exhaustive()
    }
}

impl DeviceGrant {
    /// Registers Meteor for this grant and asks for a code.
    pub async fn request(net: &Net) -> Result<Self, NetError> {
        let metadata = oauth::server_metadata(net).await?;
        let (Some(registration_endpoint), Some(device_endpoint)) = (
            metadata.registration_endpoint.clone(),
            metadata.device_authorization_endpoint.clone(),
        ) else {
            return Err(OAuthError::NotSupported.into());
        };
        let client_id = register(net, registration_endpoint).await?;
        let device_id = DeviceId::new();
        let http = ReqwestClient::from(net.undirected_http().clone());
        let response = BasicClient::new(ClientId::new(client_id.clone()))
            .set_device_authorization_url(DeviceAuthorizationUrl::from_url(device_endpoint))
            .exchange_device_code()
            .add_scopes([
                Scope::new(API_SCOPE.to_owned()),
                Scope::new(format!("{DEVICE_SCOPE_PREFIX}{device_id}")),
            ])
            .request_async(&http)
            .await
            .map_err(|error| {
                OAuthError::DeviceAuthorization(oauth::token_error(error, oauth::server_error))
            })?;
        // The server counts from when it made the code, which the moment its
        // answer arrives is the closest to that this device knows.
        let expires = Instant::now() + response.expires_in();
        Ok(Self {
            client_id,
            device_id,
            token_endpoint: metadata.token_endpoint,
            revocation_endpoint: metadata.revocation_endpoint,
            response,
            expires,
        })
    }

    /// When the server stops taking the code, however much of the time until
    /// then went by before anyone asked for the tokens.
    pub fn expires(&self) -> Instant {
        self.expires
    }

    /// The device the session will be of.
    pub fn device_id(&self) -> &DeviceId {
        &self.device_id
    }

    /// What the user types where the code is approved, if the page asks.
    pub fn user_code(&self) -> &str {
        self.response.user_code().secret()
    }

    /// The page where the code is approved.
    pub fn verification_uri(&self) -> &str {
        self.response.verification_uri().as_str()
    }

    /// That page with the code filled in, if the server makes one.
    pub fn verification_uri_complete(&self) -> Option<&str> {
        self.response
            .verification_uri_complete()
            .map(|uri| uri.secret().as_str())
    }

    /// Asks for the tokens as often as the server allows, until the code is
    /// approved, refused, or as old as the server lets it get, whether or
    /// not the server is there to say so.
    pub async fn wait(self, net: &Net) -> Result<UnfinishedLogin, NetError> {
        let left = self.expires.saturating_duration_since(Instant::now());
        let http = ReqwestClient::from(net.undirected_http().clone());
        let client = BasicClient::new(ClientId::new(self.client_id.clone()))
            .set_token_uri(TokenUrl::from_url(self.token_endpoint));
        let asking = client
            .exchange_device_access_token(&self.response)
            .request_async(&http, tokio::time::sleep, Some(left));
        let response = tokio::time::timeout_at(self.expires, asking)
            .await
            .map_err(|_| OAuthError::DeviceCodeExpired)?
            .map_err(|error| oauth::token_error(error, device_error))
            .map_err(|error| match error {
                DeviceGrantEnd::Declined => OAuthError::Cancelled,
                DeviceGrantEnd::Expired => OAuthError::DeviceCodeExpired,
                DeviceGrantEnd::Other(error) => OAuthError::CodeExchange(error),
            })?;
        let issued = Issued {
            client_id: self.client_id,
            device_id: self.device_id,
            tokens: oauth::session_tokens(&response),
            revocation_endpoint: self.revocation_endpoint,
        };
        issued.into_login(net).await
    }
}

enum DeviceGrantEnd {
    Declined,
    Expired,
    Other(OAuthTokenError),
}

impl From<OAuthTokenError> for DeviceGrantEnd {
    fn from(error: OAuthTokenError) -> Self {
        Self::Other(error)
    }
}

fn device_error(response: &DeviceCodeErrorResponse) -> DeviceGrantEnd {
    match response.error() {
        DeviceCodeErrorResponseType::AccessDenied => DeviceGrantEnd::Declined,
        DeviceCodeErrorResponseType::ExpiredToken => DeviceGrantEnd::Expired,
        DeviceCodeErrorResponseType::Basic(kind) => {
            DeviceGrantEnd::Other(OAuthTokenError::Server {
                kind: kind.clone(),
                description: response.error_description().cloned().unwrap_or_default(),
            })
        }
        DeviceCodeErrorResponseType::AuthorizationPending
        | DeviceCodeErrorResponseType::SlowDown => DeviceGrantEnd::Other(
            OAuthTokenError::Unreadable("the authorization is still pending".to_owned()),
        ),
    }
}

/// A registration of its own: a client that also asks for the authorization
/// code grant needs a redirect URI, which this login has none of.
async fn register(net: &Net, registration_endpoint: Url) -> Result<String, OAuthError> {
    let metadata = json!({
        "token_endpoint_auth_method": "none",
        "grant_types": [DEVICE_CODE_GRANT, "refresh_token"],
        "application_type": "native",
        "client_uri": CLIENT_URI,
        "client_name": "Meteor",
    });
    let transport =
        |error: reqwest::Error| OAuthError::Registration(TransportError::from(error).into());
    let response = net
        .undirected_http()
        .post(registration_endpoint)
        .header(http::header::CONTENT_TYPE, "application/json")
        .body(metadata.to_string())
        .send()
        .await
        .map_err(transport)?;
    let status = response.status();
    let body = response.bytes().await.map_err(transport)?;
    if status.as_u16() >= StatusCode::BAD_REQUEST.as_u16() {
        return Err(OAuthError::Registration(oauth::failed_answer(&body)));
    }
    #[derive(serde::Deserialize)]
    struct Registered {
        client_id: String,
    }
    serde_json::from_slice::<Registered>(&body)
        .map(|registered| registered.client_id)
        .map_err(|error| OAuthError::Registration(OAuthTokenError::Unreadable(error.to_string())))
}

#[cfg(test)]
#[path = "device_grant_tests.rs"]
mod tests;
