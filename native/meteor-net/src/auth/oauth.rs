//! OAuth 2.0 against the homeserver's authorization server.

use crate::{
    auth::{LoggedIn, SessionEnding, UnfinishedLogin, device_display_name},
    error::{NetError, OAuthError, OAuthTokenError, TransportError},
    retry::SendOptions,
    session::{SessionMeta, SessionTokens, StoredAuthSession, TokenExpiry, UserSession},
    transport::Net,
};
use http::StatusCode;
use oauth2::{
    AuthUrl, AuthorizationCode, ClientId, CsrfToken, ErrorResponse, HttpClientError,
    PkceCodeChallenge, PkceCodeVerifier, RedirectUrl, RefreshToken, RequestTokenError, Scope,
    StandardErrorResponse, TokenResponse, TokenUrl,
    basic::{BasicClient, BasicErrorResponseType, BasicTokenResponse},
};
use oauth2_reqwest::ReqwestClient;
use ruma::{
    DeviceId, OwnedDeviceId,
    api::client::{
        account::whoami,
        device::update_device,
        discovery::get_authorization_server_metadata::{
            self,
            v1::{
                AccountManagementActionData, AuthorizationServerMetadata, DeviceDeleteData, Prompt,
            },
        },
    },
};
use serde_json::json;
use std::{borrow::Cow, fmt};
use url::Url;

pub(crate) const CLIENT_URI: &str = "https://github.com/imnotlxy/meteor";
pub(crate) const API_SCOPE: &str = "urn:matrix:org.matrix.msc2967.client:api:*";
pub(crate) const DEVICE_SCOPE_PREFIX: &str = "urn:matrix:org.matrix.msc2967.client:device:";

/// What the user goes to the authorization server for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OAuthIntent {
    SignIn,
    /// The server starts at its registration, and the account made there is
    /// signed in to like any other.
    CreateAccount,
}

/// What the authorization server said to go to, and how to come back.
#[derive(Debug)]
pub(crate) struct Authorization {
    pub url: Url,
    pub state: CsrfToken,
    pub grant: PendingGrant,
}

/// What exchanging the code the browser comes back with takes.
pub(crate) struct PendingGrant {
    client_id: String,
    device_id: OwnedDeviceId,
    redirect_uri: Url,
    verifier: PkceCodeVerifier,
    token_endpoint: Url,
    /// Known up front, as a login that failed halfway may have failed because
    /// the homeserver that names this endpoint is gone.
    revocation_endpoint: Url,
}

impl fmt::Debug for PendingGrant {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("PendingGrant")
            .field("client_id", &self.client_id)
            .finish_non_exhaustive()
    }
}

/// The metadata of the homeserver's authorization server.
pub(crate) async fn server_metadata(net: &Net) -> Result<AuthorizationServerMetadata, OAuthError> {
    let request = get_authorization_server_metadata::v1::Request::new();
    let response = net
        .send_as(request, SendOptions::default(), None)
        .await
        .map_err(|error| match &error {
            NetError::Api(api) if api.is_endpoint_not_implemented() => OAuthError::NotSupported,
            _ => OAuthError::Metadata(Box::new(error)),
        })?;
    let metadata = response
        .metadata
        .deserialize()
        .map_err(|error| OAuthError::InvalidMetadata(error.to_string()))?;
    // A homeserver on plain HTTP is a development setup, whose authorization
    // server is on plain HTTP too.
    let validated = if net.homeserver().scheme() == "http" {
        metadata.insecure_validate_urls()
    } else {
        metadata.validate_urls()
    };
    validated.map_err(|error| OAuthError::InvalidMetadata(error.to_string()))?;
    Ok(metadata)
}

/// Whether the authorization server takes users who come for a new account
/// to its registration.
pub(crate) fn offers_registration(metadata: &AuthorizationServerMetadata) -> bool {
    metadata
        .prompt_values_supported
        .iter()
        .any(|prompt| matches!(prompt, Prompt::Create))
}

/// The page of the authorization server where the account is managed, if the
/// server can be asked and names one.
pub async fn account_management_url(net: &Net) -> Option<Url> {
    server_metadata(net).await.ok()?.account_management_uri
}

/// The page where the user signs `device_id` out, if there is one.
pub async fn device_delete_url(net: &Net, device_id: &DeviceId) -> Option<String> {
    let metadata = server_metadata(net).await.ok()?;
    metadata
        .account_management_url_with_action(AccountManagementActionData::DeviceDelete(
            DeviceDeleteData::new(device_id),
        ))
        .map(|url| url.to_string())
}

/// Registers Meteor and puts together the address that starts the login.
pub(crate) async fn authorize(
    net: &Net,
    redirect_uri: &Url,
    intent: OAuthIntent,
) -> Result<Authorization, OAuthError> {
    let metadata = server_metadata(net).await?;
    let creates_account = intent == OAuthIntent::CreateAccount;
    // A server that does not know the prompt would show its login instead.
    if creates_account && !offers_registration(&metadata) {
        return Err(OAuthError::RegistrationNotOffered);
    }
    let registration_endpoint = metadata
        .registration_endpoint
        .clone()
        .ok_or(OAuthError::NotSupported)?;
    let client_id = register(net, registration_endpoint, redirect_uri).await?;

    let device_id = DeviceId::new();
    let (challenge, verifier) = PkceCodeChallenge::new_random_sha256();
    let client = BasicClient::new(ClientId::new(client_id.clone()))
        .set_auth_uri(AuthUrl::from_url(metadata.authorization_endpoint));
    let mut request = client
        .authorize_url(CsrfToken::new_random)
        .add_scopes([
            Scope::new(API_SCOPE.to_owned()),
            Scope::new(format!("{DEVICE_SCOPE_PREFIX}{device_id}")),
        ])
        .set_redirect_uri(Cow::Owned(RedirectUrl::from_url(redirect_uri.clone())))
        .set_pkce_challenge(challenge);
    if creates_account {
        request = request.add_extra_param("prompt", Prompt::Create.as_str());
    }
    let (url, state) = request.url();
    Ok(Authorization {
        url,
        state,
        grant: PendingGrant {
            client_id,
            device_id,
            redirect_uri: redirect_uri.clone(),
            verifier,
            token_endpoint: metadata.token_endpoint,
            revocation_endpoint: metadata.revocation_endpoint,
        },
    })
}

async fn register(
    net: &Net,
    registration_endpoint: Url,
    redirect_uri: &Url,
) -> Result<String, OAuthError> {
    // RFC 8252 §7.3: loopback redirect URIs are registered without a port,
    // and the authorization server must accept any port at authorization time.
    // Some servers reject registration if a port is given. The app's own
    // scheme has none to begin with.
    let mut registered_redirect_uri = redirect_uri.clone();
    let _ = registered_redirect_uri.set_port(None);

    let metadata = json!({
        "redirect_uris": [registered_redirect_uri],
        "token_endpoint_auth_method": "none",
        "grant_types": ["authorization_code", "refresh_token"],
        "response_types": ["code"],
        "application_type": "native",
        "client_uri": CLIENT_URI,
        "client_name": "Meteor",
    });
    let response = net
        .undirected_http()
        .post(registration_endpoint)
        .header(http::header::CONTENT_TYPE, "application/json")
        .body(metadata.to_string())
        .send()
        .await
        .map_err(|error| OAuthError::Registration(TransportError::from(error).into()))?;
    let status = response.status();
    let body = response
        .bytes()
        .await
        .map_err(|error| OAuthError::Registration(TransportError::from(error).into()))?;
    if status.as_u16() >= StatusCode::BAD_REQUEST.as_u16() {
        return Err(OAuthError::Registration(failed_answer(&body)));
    }
    #[derive(serde::Deserialize)]
    struct Registered {
        client_id: String,
    }
    serde_json::from_slice::<Registered>(&body)
        .map(|registered| registered.client_id)
        .map_err(|error| OAuthError::Registration(OAuthTokenError::Unreadable(error.to_string())))
}

pub(crate) fn failed_answer(body: &[u8]) -> OAuthTokenError {
    if body.is_empty() {
        return OAuthTokenError::Unreadable("server returned an empty error response".to_owned());
    }
    match serde_json::from_slice::<StandardErrorResponse<BasicErrorResponseType>>(body) {
        Ok(response) => server_error(&response),
        Err(error) => OAuthTokenError::Unreadable(error.to_string()),
    }
}

pub(crate) fn server_error(
    response: &StandardErrorResponse<BasicErrorResponseType>,
) -> OAuthTokenError {
    OAuthTokenError::Server {
        kind: response.error().clone(),
        description: response.error_description().cloned().unwrap_or_default(),
    }
}

pub(crate) fn token_error<T: ErrorResponse, E: From<OAuthTokenError>>(
    error: RequestTokenError<HttpClientError<reqwest::Error>, T>,
    server: impl FnOnce(&T) -> E,
) -> E {
    match error {
        RequestTokenError::ServerResponse(response) => server(&response),
        RequestTokenError::Request(HttpClientError::Reqwest(error)) => {
            OAuthTokenError::Transport((*error).into()).into()
        }
        RequestTokenError::Request(error) => OAuthTokenError::Unreadable(error.to_string()).into(),
        RequestTokenError::Parse(error, _) => OAuthTokenError::Unreadable(error.to_string()).into(),
        RequestTokenError::Other(message) => OAuthTokenError::Unreadable(message).into(),
    }
}

pub(crate) fn session_tokens(response: &BasicTokenResponse) -> SessionTokens {
    SessionTokens {
        access_token: response.access_token().secret().clone(),
        refresh_token: response.refresh_token().map(|token| token.secret().clone()),
        access_token_expiry: response.expires_in().map(TokenExpiry::starting_now),
    }
}

/// Tells the browser's answer to `state`'s login from a refusal, and gets the
/// code out of it.
pub(crate) fn code_in(redirect: &Url, state: &CsrfToken) -> Result<String, OAuthError> {
    let value_of = |wanted: &str| {
        redirect
            .query_pairs()
            .find_map(|(name, value)| (name == wanted).then(|| value.into_owned()))
    };
    if value_of("state").as_deref() != Some(state.secret().as_str()) {
        return Err(OAuthError::InvalidRedirect);
    }
    if let Some(code) = value_of("code") {
        return Ok(code);
    }
    match value_of("error").as_deref() {
        Some("access_denied") => Err(OAuthError::Cancelled),
        Some(error) => Err(OAuthError::Denied {
            error: error.to_owned(),
            description: value_of("error_description"),
        }),
        None => Err(OAuthError::InvalidRedirect),
    }
}

/// Exchanges `code` for a session, and names the device: OAuth has no initial
/// device name, and the authorization server names it after the client at
/// most. A failed rename leaves that name and must not fail the login.
///
/// From the moment the server issued tokens, every way out of here ends the
/// session they belong to, unless the caller gets to keep it.
pub(crate) async fn finish(
    net: &Net,
    grant: PendingGrant,
    code: String,
) -> Result<UnfinishedLogin, NetError> {
    let PendingGrant {
        client_id,
        device_id,
        redirect_uri,
        verifier,
        token_endpoint,
        revocation_endpoint,
    } = grant;
    let http = ReqwestClient::from(net.undirected_http().clone());
    let response = BasicClient::new(ClientId::new(client_id.clone()))
        .set_token_uri(TokenUrl::from_url(token_endpoint))
        .exchange_code(AuthorizationCode::new(code))
        .set_pkce_verifier(verifier)
        .set_redirect_uri(Cow::Owned(RedirectUrl::from_url(redirect_uri)))
        .request_async(&http)
        .await
        .map_err(|error| OAuthError::CodeExchange(token_error(error, server_error)))?;
    let issued = Issued {
        client_id,
        device_id,
        tokens: session_tokens(&response),
        revocation_endpoint,
    };
    issued.into_login(net).await
}

/// Tokens the authorization server just issued, for whichever grant.
pub(crate) struct Issued {
    pub client_id: String,
    pub device_id: OwnedDeviceId,
    pub tokens: SessionTokens,
    pub revocation_endpoint: Url,
}

impl Issued {
    /// Asks the homeserver whose session this is, and names the device. Every
    /// way out of here ends the session, unless the caller gets to keep it.
    pub(crate) async fn into_login(self, net: &Net) -> Result<UnfinishedLogin, NetError> {
        let Self {
            client_id,
            device_id,
            tokens,
            revocation_endpoint,
        } = self;
        let ending = SessionEnding::oauth(
            net.clone(),
            revocation_endpoint,
            client_id.clone(),
            tokens.access_token.clone(),
        );

        let whoami = net
            .send_as(
                whoami::v3::Request::new(),
                SendOptions::default(),
                Some(&tokens.access_token),
            )
            .await;
        let whoami = match whoami {
            Ok(whoami) => whoami,
            Err(error) => {
                ending.end().await;
                return Err(error);
            }
        };
        let mut rename = update_device::v3::Request::new(device_id.clone());
        rename.display_name = Some(device_display_name());
        let renamed = net
            .send_as(rename, SendOptions::default(), Some(&tokens.access_token))
            .await;
        if let Err(error) = renamed {
            eprintln!("meteor: naming the new OAuth session failed: {error}");
        }
        let login = LoggedIn {
            homeserver_url: net.homeserver().to_string(),
            session: StoredAuthSession::OAuth {
                client_id,
                user_session: UserSession {
                    meta: SessionMeta {
                        user_id: whoami.user_id,
                        device_id,
                    },
                    tokens,
                },
            },
        };
        Ok(UnfinishedLogin { login, ending })
    }
}

/// Where [`refresh`] spends a refresh token.
pub(crate) async fn token_endpoint(net: &Net) -> Result<Url, OAuthError> {
    Ok(server_metadata(net).await?.token_endpoint)
}

/// Spends `refresh_token` at `token_endpoint`.
pub(crate) async fn refresh(
    net: &Net,
    client_id: &str,
    token_endpoint: Url,
    refresh_token: String,
) -> Result<SessionTokens, OAuthError> {
    let http = ReqwestClient::from(net.undirected_http().clone());
    let response = BasicClient::new(ClientId::new(client_id.to_owned()))
        .set_token_uri(TokenUrl::from_url(token_endpoint))
        .exchange_refresh_token(&RefreshToken::new(refresh_token))
        .request_async(&http)
        .await
        .map_err(|error| OAuthError::Refresh(token_error(error, server_error)))?;
    Ok(session_tokens(&response))
}

/// Revokes `access_token`, which ends its session. By hand, as the `oauth2`
/// crate refuses to revoke over the plain HTTP of a development setup, and a
/// login dropped there would stay on the server.
pub(crate) async fn revoke(net: &Net, client_id: &str, access_token: &str) -> Result<(), NetError> {
    let metadata = server_metadata(net).await?;
    revoke_at(net, metadata.revocation_endpoint, client_id, access_token).await
}

pub(crate) async fn revoke_at(
    net: &Net,
    revocation_endpoint: Url,
    client_id: &str,
    access_token: &str,
) -> Result<(), NetError> {
    let form = url::form_urlencoded::Serializer::new(String::new())
        .append_pair("token", access_token)
        .append_pair("token_type_hint", "access_token")
        .append_pair("client_id", client_id)
        .finish();
    let response = net
        .undirected_http()
        .post(revocation_endpoint)
        .header(
            http::header::CONTENT_TYPE,
            "application/x-www-form-urlencoded",
        )
        .body(form)
        .send()
        .await
        .map_err(|error| OAuthError::Revocation(TransportError::from(error).into()))?;
    // A redirect isn't followed, so it says nothing about the token.
    if response.status().is_success() {
        return Ok(());
    }
    let body = response
        .bytes()
        .await
        .map_err(|error| OAuthError::Revocation(TransportError::from(error).into()))?;
    Err(OAuthError::Revocation(failed_answer(&body)).into())
}
