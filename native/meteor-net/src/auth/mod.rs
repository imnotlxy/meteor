//! Signing in. A login ends in a [`LoggedIn`], which is no session until the
//! caller stored it and made it a [`Net`], so a login that ends in failure
//! leaves nothing behind.

mod browser;
mod callback;
pub mod device_grant;
pub(crate) mod oauth;
pub mod rendezvous;
mod sso;

pub use browser::{
    APP_REDIRECT_URI, BrowserLoginHost, BrowserLogins, Installing, System, WayBack, WaysBack,
    app_redirect_uri, sso_provider_icon,
};
pub use oauth::{OAuthIntent, account_management_url, device_delete_url};

use crate::{
    discovery::{Found, ServerDiscovery},
    error::NetError,
    retry::SendOptions,
    session::{SessionMeta, SessionTokens, StoredAuthSession, TokenExpiry, UserSession},
    transport::{Net, SLIDING_SYNC_UNSUPPORTED},
};
use meteor_dto::{ErrorCode, HubError, HubResult};
use ruma::{
    OwnedDeviceId, UserId,
    api::client::{
        session::{
            login::{
                self,
                v3::{LoginInfo, Password},
            },
            logout,
        },
        uiaa::{MatrixUserIdentifier, UserIdentifier},
    },
};
use url::Url;

/// A login the server accepted.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LoggedIn {
    pub homeserver_url: String,
    pub session: StoredAuthSession,
}

/// What ends a session on the server that nobody took up, on every way out:
/// a failed step, a cancelled one and a dropped future alike. Otherwise the
/// server keeps a session that no client holds a token for.
pub(crate) struct SessionEnding(Option<Ending>);

enum Ending {
    Matrix {
        net: Net,
        access_token: String,
    },
    OAuth {
        net: Net,
        revocation_endpoint: Url,
        client_id: String,
        access_token: String,
    },
}

impl Ending {
    async fn run(self) {
        let ended = match self {
            Self::Matrix { net, access_token } => logout(&net, &access_token).await,
            Self::OAuth {
                net,
                revocation_endpoint,
                client_id,
                access_token,
            } => oauth::revoke_at(&net, revocation_endpoint, &client_id, &access_token).await,
        };
        if let Err(error) = ended {
            eprintln!("meteor: ending the session of a dropped login failed: {error}");
        }
    }
}

impl SessionEnding {
    fn matrix(net: Net, access_token: String) -> Self {
        Self(Some(Ending::Matrix { net, access_token }))
    }

    pub(crate) fn oauth(
        net: Net,
        revocation_endpoint: Url,
        client_id: String,
        access_token: String,
    ) -> Self {
        Self(Some(Ending::OAuth {
            net,
            revocation_endpoint,
            client_id,
            access_token,
        }))
    }

    pub(crate) async fn end(mut self) {
        if let Some(ending) = self.0.take() {
            ending.run().await;
        }
    }

    /// Someone took the session up.
    fn keep(mut self) {
        self.0 = None;
    }
}

impl Drop for SessionEnding {
    fn drop(&mut self) {
        let Some(ending) = self.0.take() else {
            return;
        };
        match tokio::runtime::Handle::try_current() {
            Ok(runtime) => drop(runtime.spawn(ending.run())),
            Err(_) => eprintln!("meteor: a dropped login outlived its runtime"),
        }
    }
}

/// A login the server accepted and nobody took up yet.
pub struct UnfinishedLogin {
    pub(crate) login: LoggedIn,
    pub(crate) ending: SessionEnding,
}

impl UnfinishedLogin {
    pub fn login(&self) -> &LoggedIn {
        &self.login
    }

    /// Someone stored the login, so its session stays.
    pub fn taken_up(self) {
        self.ending.keep();
    }

    /// Ends the session on the server.
    pub async fn give_up(self) {
        self.ending.end().await;
    }
}

/// The ways of signing in to one homeserver.
#[derive(Clone, Debug)]
pub struct AuthFlow {
    net: Net,
}

impl AuthFlow {
    /// At a known homeserver URL.
    pub fn at(homeserver_url: &str) -> HubResult<Self> {
        let url = Url::parse(homeserver_url)
            .map_err(|error| HubError::invalid(format!("Invalid homeserver URL: {error}")))?;
        let net =
            Net::anonymous(url).map_err(|error| error.to_hub("Failed to set up the client"))?;
        Ok(Self { net })
    }

    /// At what the user entered, which may be a server name. Nobody is
    /// there to ask whether an HTTPS lookup may end at plain HTTP, so it may
    /// not: the login page asks before it, see [`crate::probe_login_types`].
    /// Refuses before a single request goes to the plain HTTP homeserver.
    pub async fn discover(server_name_or_url: &str) -> HubResult<Self> {
        let found = Found::at(server_name_or_url).await?;
        if found.downgraded {
            return Err(HubError::new(
                ErrorCode::InsecureDiscovery,
                format!(
                    "{server_name_or_url} was looked up over HTTPS but names {} without it",
                    found.homeserver
                ),
            ));
        }
        let discovery = ServerDiscovery::checked(server_name_or_url, found).await?;
        Ok(Self::found(discovery))
    }

    pub(crate) fn found(discovery: ServerDiscovery) -> Self {
        Self { net: discovery.net }
    }

    pub fn net(&self) -> &Net {
        &self.net
    }

    /// Meteor syncs with nothing else, so a server without it is no use.
    pub async fn ensure_sliding_sync_supported(&self) -> HubResult<()> {
        let supported = self
            .net
            .supports_sliding_sync()
            .await
            .map_err(|error| error.to_hub_server_address("Failed to query server versions"))?;
        if supported {
            Ok(())
        } else {
            Err(HubError::new(
                ErrorCode::Unsupported,
                SLIDING_SYNC_UNSUPPORTED,
            ))
        }
    }

    /// A bare username goes out as the localpart of `m.id.user`, which the
    /// homeserver completes with its own server name: the client cannot know
    /// that name, since the host of the client API URL often differs from it
    /// (e.g. matrix.org is served from matrix-client.matrix.org).
    ///
    /// Asks for no refresh token, and refuses a server that hands one out
    /// anyway: such a server insists on them, and signing the session out
    /// again leaves nothing behind.
    pub async fn password_login(
        &self,
        username: &str,
        password: &str,
        device_id: Option<&str>,
    ) -> HubResult<LoggedIn> {
        validate_login_username(username)?;
        self.ensure_sliding_sync_supported().await?;
        let identifier = UserIdentifier::Matrix(MatrixUserIdentifier::new(username.to_owned()));
        let mut request = login::v3::Request::new(LoginInfo::Password(Password::new(
            identifier,
            password.to_owned(),
        )));
        request.initial_device_display_name = Some(device_display_name());
        request.device_id = device_id.map(OwnedDeviceId::from);
        let response = self
            .net
            .send_as(request, SendOptions::default(), None)
            .await
            .map_err(|error| error.to_hub_login("Login failed"))?;
        self.accept_without_refresh_token(response).await
    }

    /// Ends the session of a login nobody wants any more on the server.
    pub async fn sign_out(&self, login: &LoggedIn) -> Result<(), NetError> {
        let token = login.session.tokens().access_token.as_str();
        match &login.session {
            StoredAuthSession::Matrix(_) => logout(&self.net, token).await,
            StoredAuthSession::OAuth { client_id, .. } => {
                oauth::revoke(&self.net, client_id, token).await
            }
        }
    }

    pub(crate) async fn accept_without_refresh_token(
        &self,
        response: login::v3::Response,
    ) -> HubResult<LoggedIn> {
        let login = self.logged_in(response);
        if login.session.tokens().refresh_token.is_none() {
            return Ok(login);
        }
        if let Err(error) = self.sign_out(&login).await {
            eprintln!("meteor: ending the session of a refused login failed: {error}");
        }
        Err(HubError::new(
            ErrorCode::RefreshTokensRequired,
            "The homeserver issued a refresh token for a password login",
        ))
    }

    fn logged_in(&self, response: login::v3::Response) -> LoggedIn {
        let named = response
            .well_known
            .as_ref()
            .and_then(|well_known| Url::parse(&well_known.homeserver.base_url).ok());
        let homeserver = session_homeserver(self.net.homeserver(), named);
        LoggedIn {
            homeserver_url: homeserver.to_string(),
            session: StoredAuthSession::Matrix(UserSession {
                meta: SessionMeta {
                    user_id: response.user_id,
                    device_id: response.device_id,
                },
                tokens: SessionTokens {
                    access_token: response.access_token,
                    refresh_token: response.refresh_token,
                    access_token_expiry: response.expires_in.map(TokenExpiry::starting_now),
                },
            }),
        }
    }
}

/// The homeserver may name another address for the session, but only one
/// with HTTPS: plain HTTP is for the user to decide on before signing in,
/// and nobody is asked here, not even after a login on this machine.
fn session_homeserver(signed_in_at: &Url, named: Option<Url>) -> Url {
    named
        .filter(|named| named.scheme() == "https")
        .unwrap_or_else(|| signed_in_at.clone())
}

async fn logout(net: &Net, access_token: &str) -> Result<(), NetError> {
    let request = logout::v3::Request::new();
    net.send_as(request, SendOptions::default(), Some(access_token))
        .await
        .map(|_| ())
}

fn validate_login_username(username: &str) -> HubResult<()> {
    if username.starts_with('@') {
        UserId::parse(username)
            .map_err(|error| HubError::invalid(format!("Invalid user ID: {error}")))?;
    }
    Ok(())
}

/// How this session appears in other clients' session lists, e.g.
/// "Meteor (Linux)".
pub fn device_display_name() -> String {
    format!("Meteor ({})", platform_name(std::env::consts::OS))
}

fn platform_name(os: &str) -> &str {
    match os {
        "linux" => "Linux",
        "android" => "Android",
        "ios" => "iOS",
        "macos" => "macOS",
        "windows" => "Windows",
        other => other,
    }
}

#[cfg(test)]
#[path = "password_tests.rs"]
mod password_tests;
