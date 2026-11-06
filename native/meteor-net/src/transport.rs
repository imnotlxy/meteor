//! Sends `ruma` requests to one homeserver.

use crate::{
    error::{EndpointFailure, NetError, RefreshError, Throttled, response_failure},
    refresh::{ActiveSession, ProcessRole, Recovery, RefreshLock, SessionEvent, Spending},
    retry::{RetryState, SendOptions},
    session::{SessionMeta, SessionStore, SessionTokens, StoredSession},
};
use http::Method;
use reqwest::redirect;
use ruma::api::{
    FeatureFlag, IncomingResponseExt, OutgoingRequest, OutgoingRequestExt, SupportedVersions,
    auth_scheme::{
        AccessToken, AccessTokenOptional, AppserviceToken, AppserviceTokenOptional, AuthScheme,
        NoAccessToken, NoAuthentication, SendAccessToken,
    },
    client::discovery::get_supported_versions,
    path_builder::{PathBuilder, SinglePath, VersionHistory},
};
use std::{borrow::Cow, sync::Arc, time::Duration};
use tokio::sync::{Mutex, broadcast};
use url::Url;

/// The default for a request without a timeout of its own.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

const USER_AGENT: &str = concat!("Meteor/", env!("CARGO_PKG_VERSION"));

pub const SLIDING_SYNC_UNSUPPORTED: &str = "This homeserver does not support sliding sync \
     (MSC4186), which Meteor requires. Ask the server admin to enable it or use another server.";

/// What turns an access token into the input of a request's auth scheme.
pub trait AuthInput: AuthScheme {
    fn input(access_token: SendAccessToken<'_>) -> Self::Input<'_>;
}

macro_rules! token_auth_input {
    ($($scheme:ty),+ $(,)?) => {
        $(impl AuthInput for $scheme {
            fn input(access_token: SendAccessToken<'_>) -> Self::Input<'_> {
                access_token
            }
        })+
    };
}

token_auth_input!(
    NoAccessToken,
    AccessToken,
    AccessTokenOptional,
    AppserviceToken,
    AppserviceTokenOptional
);

impl AuthInput for NoAuthentication {
    fn input(_access_token: SendAccessToken<'_>) -> Self::Input<'_> {}
}

/// What turns the homeserver's versions into the input of a request's path.
pub trait PathInput: PathBuilder {
    /// Whether the path depends on the versions, which then have to be known
    /// before the request goes out.
    const NEEDS_VERSIONS: bool;

    fn input(versions: Option<&SupportedVersions>) -> Self::Input<'_>;
}

impl PathInput for VersionHistory {
    const NEEDS_VERSIONS: bool = true;

    fn input(versions: Option<&SupportedVersions>) -> Self::Input<'_> {
        match versions {
            Some(versions) => Cow::Borrowed(versions),
            None => Cow::Owned(SupportedVersions {
                versions: Default::default(),
                features: Default::default(),
            }),
        }
    }
}

impl PathInput for SinglePath {
    const NEEDS_VERSIONS: bool = false;

    fn input(_versions: Option<&SupportedVersions>) -> Self::Input<'_> {}
}

/// The connection to one homeserver, as one session or as nobody yet. Clones
/// share everything, tokens included.
#[derive(Clone, Debug)]
pub struct Net {
    inner: Arc<Inner>,
}

#[derive(Debug)]
struct Inner {
    http: reqwest::Client,
    /// Follows no redirect: `reqwest` drops the `Authorization` header on the
    /// way to another server, but a 307 or 308 takes the body along.
    undirected_http: reqwest::Client,
    homeserver: Url,
    /// Async so that requests starting together ask the server once.
    versions: Mutex<Option<Arc<SupportedVersions>>>,
    session: Option<Arc<ActiveSession>>,
}

impl Net {
    /// For what comes before a session: discovery and logins.
    pub fn anonymous(homeserver: Url) -> Result<Self, NetError> {
        Self::build(homeserver, None)
    }

    /// Takes up a stored session. `role` decides who may refresh it, see
    /// [`crate::legacy_password_refresh`], and `lock` keeps other processes
    /// from spending the same refresh token. No lock is the default, as the
    /// right one depends on the platform: see `FileRefreshLock`.
    pub fn restore(
        stored: StoredSession,
        store: SessionStore,
        role: ProcessRole,
        lock: Arc<dyn RefreshLock>,
    ) -> Result<Self, NetError> {
        let homeserver =
            Url::parse(&stored.homeserver_url).map_err(|_| NetError::InvalidServerAddress)?;
        let session = ActiveSession::new(stored, store, role, lock);
        Self::build(homeserver, Some(Arc::new(session)))
    }

    fn build(homeserver: Url, session: Option<Arc<ActiveSession>>) -> Result<Self, NetError> {
        Ok(Self {
            inner: Arc::new(Inner {
                http: http_client(redirect::Policy::default())?,
                undirected_http: http_client(redirect::Policy::none())?,
                homeserver,
                versions: Mutex::new(None),
                session,
            }),
        })
    }

    pub fn homeserver(&self) -> &Url {
        &self.inner.homeserver
    }

    /// For what `ruma` has no request for, such as streaming media. It follows
    /// redirects, so nothing secret goes into a body sent through it.
    pub fn http(&self) -> &reqwest::Client {
        &self.inner.http
    }

    /// For requests with a password or token in their body.
    pub(crate) fn undirected_http(&self) -> &reqwest::Client {
        &self.inner.undirected_http
    }

    pub fn meta(&self) -> Option<&SessionMeta> {
        Some(self.inner.session.as_ref()?.meta())
    }

    pub fn tokens(&self) -> Option<SessionTokens> {
        Some(self.inner.session.as_ref()?.tokens())
    }

    /// The token in use, which is the newest one that reached the disk.
    pub fn access_token(&self) -> Option<String> {
        Some(self.tokens()?.access_token)
    }

    /// What becomes of the session. Without a session, nothing ever does.
    pub fn session_events(&self) -> broadcast::Receiver<SessionEvent> {
        match &self.inner.session {
            Some(session) => session.subscribe(),
            None => broadcast::channel(1).1,
        }
    }

    /// For a request sent past [`Self::send`]: the server rejected
    /// `sent_access_token`, so try to get another one. `Ok` means that the
    /// request can go out again with [`Self::access_token`].
    pub async fn recover_rejected_token(&self, sent_access_token: &str) -> Result<(), NetError> {
        let session = self.inner.session.as_ref().ok_or(NetError::NotSignedIn)?;
        let recovery = session
            .clone()
            .recover(
                self.clone(),
                sent_access_token.to_owned(),
                Spending::Allowed,
            )
            .await?;
        match recovery {
            Recovery::Refreshed | Recovery::Adopted | Recovery::NothingNewer => Ok(()),
            Recovery::LeftToMainApp => Err(RefreshError::NoRefreshToken.into()),
        }
    }

    /// Replaces the tokens without waiting for the server to reject them.
    pub async fn refresh_access_token(&self) -> Result<(), NetError> {
        let token = self.access_token().ok_or(NetError::NotSignedIn)?;
        self.recover_rejected_token(&token).await
    }

    pub async fn send<R>(&self, request: R) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        self.send_with(request, SendOptions::default()).await
    }

    /// Sends `request`, again for as long as `options` wants that, and with
    /// another token if the server rejects this one. Dropping the future
    /// abandons the request, but not a token refresh it started: that would
    /// lose a rotated refresh token.
    ///
    /// A token this request just refreshed to is only given up on by asking
    /// the store: another process may have spent its refresh token right after
    /// this one got it. With nothing newer there it is the server that
    /// rejects what it just issued, and another refresh would change nothing.
    pub async fn send_with<R>(
        &self,
        request: R,
        options: SendOptions,
    ) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let mut retries = RetryState::new(options.retry);
        let mut refreshed_to = None;
        loop {
            if let Some(session) = &self.inner.session {
                session.clone().store_unstored_tokens(self.clone()).await?;
            }
            let access_token = self.access_token();
            let failure = match self
                .send_once(request.clone(), options, access_token.as_deref())
                .await
            {
                Ok(response) => return Ok(response),
                Err(failure) => failure,
            };
            let failure = match (
                failure.is_unknown_token(),
                &self.inner.session,
                access_token,
            ) {
                (true, Some(session), Some(sent)) => {
                    let spending = if refreshed_to.as_ref() == Some(&sent) {
                        Spending::OnlyStoredTokens
                    } else {
                        Spending::Allowed
                    };
                    let recovery = session.clone().recover(self.clone(), sent, spending).await;
                    match recovery {
                        // Tokens taken from the store may have expired in
                        // turn, which earns them a refresh of their own. They
                        // run out, as adopting them consumes them.
                        Ok(Recovery::Adopted) => continue,
                        Ok(Recovery::Refreshed) => {
                            refreshed_to = self.access_token();
                            continue;
                        }
                        // Another request's recovery, which was this one's to
                        // join but not to decide for it.
                        Ok(Recovery::NothingNewer) if spending == Spending::Allowed => continue,
                        Ok(Recovery::NothingNewer | Recovery::LeftToMainApp) => {
                            return Err(failure);
                        }
                        Err(recovery_failure) => recovery_failure,
                    }
                }
                _ => failure,
            };
            match retries.delay_after(&failure) {
                Some(delay) => tokio::time::sleep(delay).await,
                None => return Err(failure),
            }
        }
    }

    /// Sends `request` with `access_token` as it is: for what a rejected token
    /// must not lead back to, like the refresh itself, and for the tokens of
    /// a login that is no session yet.
    pub(crate) async fn send_as<R>(
        &self,
        request: R,
        options: SendOptions,
        access_token: Option<&str>,
    ) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let mut retries = RetryState::new(options.retry);
        loop {
            match self.send_once(request.clone(), options, access_token).await {
                Ok(response) => return Ok(response),
                Err(failure) => match retries.delay_after(&failure) {
                    Some(delay) => tokio::time::sleep(delay).await,
                    None => return Err(failure),
                },
            }
        }
    }

    async fn send_once<R>(
        &self,
        request: R,
        options: SendOptions,
        access_token: Option<&str>,
    ) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let versions = if R::PathBuilder::NEEDS_VERSIONS {
            Some(self.supported_versions().await?)
        } else {
            None
        };
        let token = match access_token {
            Some(token) if options.force_auth => SendAccessToken::Always(token),
            Some(token) => SendAccessToken::IfRequired(token),
            None => SendAccessToken::None,
        };
        let http_request = request.try_into_http_request::<Vec<u8>>(
            self.homeserver().as_str(),
            R::Authentication::input(token),
            R::PathBuilder::input(versions.as_deref()),
        )?;
        let response = self.execute(http_request, options.timeout).await?;
        let (parts, body) = response.into_parts();
        let throttled = Throttled::in_answer(parts.status, &parts.headers);
        R::IncomingResponse::try_from_http_response(http::Response::from_parts(
            parts,
            body.as_slice(),
        ))
        .map_err(|error| {
            let failure = response_failure(error);
            match throttled {
                Some(throttled) => throttled.with_body(failure),
                None => failure,
            }
        })
    }

    async fn execute(
        &self,
        request: http::Request<Vec<u8>>,
        timeout: Option<Duration>,
    ) -> Result<http::Response<Vec<u8>>, NetError> {
        let mut request = reqwest::Request::try_from(request)?;
        if timeout.is_some() {
            *request.timeout_mut() = timeout;
        }
        let follows_redirects = matches!(*request.method(), Method::GET | Method::HEAD);
        let client = match follows_redirects {
            true => &self.inner.http,
            false => &self.inner.undirected_http,
        };
        let response = client.execute(request).await?;
        if !follows_redirects && response.status().is_redirection() {
            return Err(NetError::Redirected {
                status: response.status(),
            });
        }

        let mut answer = http::Response::builder()
            .status(response.status())
            .version(response.version());
        if let Some(headers) = answer.headers_mut() {
            *headers = response.headers().clone();
        }
        let body = response.bytes().await?.to_vec();
        answer
            .body(body)
            .map_err(|error| NetError::Request(Arc::new(error.into())))
    }

    /// What the homeserver says about itself, asked once per connection.
    pub async fn supported_versions(&self) -> Result<Arc<SupportedVersions>, NetError> {
        let mut known = self.inner.versions.lock().await;
        if let Some(versions) = &*known {
            return Ok(versions.clone());
        }
        let options = SendOptions::default().with_forced_auth();
        let versions = Arc::new(Box::pin(self.fetch_versions(options)).await?);
        *known = Some(versions.clone());
        Ok(versions)
    }

    /// Asks the homeserver again the next time.
    pub async fn forget_supported_versions(&self) {
        *self.inner.versions.lock().await = None;
    }

    /// The request of [`Self::supported_versions`], for what wants to see its
    /// failure. Refreshing a rejected token needs the versions, so the server
    /// is asked again without one: it only tells less.
    pub(crate) async fn fetch_versions(
        &self,
        options: SendOptions,
    ) -> Result<SupportedVersions, NetError> {
        let request = get_supported_versions::Request::new();
        let token = self.access_token();
        let response = match self
            .send_as(request.clone(), options, token.as_deref())
            .await
        {
            Err(failure) if failure.is_unknown_token() => {
                self.send_as(request, options, None).await
            }
            answered => answered,
        }?;
        Ok(response.as_supported_versions())
    }

    pub async fn supports_sliding_sync(&self) -> Result<bool, NetError> {
        let versions = self.supported_versions().await?;
        Ok(versions.features.contains(&FeatureFlag::Msc4186))
    }

    /// Where `request` would go, for an address a browser opens.
    pub(crate) async fn url_of<R>(&self, request: R) -> Result<String, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
    {
        let versions = self.supported_versions().await?;
        let http_request = request.try_into_http_request::<Vec<u8>>(
            self.homeserver().as_str(),
            R::Authentication::input(SendAccessToken::None),
            R::PathBuilder::input(Some(&versions)),
        )?;
        Ok(http_request.uri().to_string())
    }
}

fn http_client(redirects: redirect::Policy) -> Result<reqwest::Client, NetError> {
    let builder = reqwest::Client::builder()
        .redirect(redirects)
        .user_agent(USER_AGENT)
        .timeout(REQUEST_TIMEOUT)
        .tls_version_min(reqwest::tls::Version::TLS_1_2);
    Ok(with_platform_tls(builder)?.build()?)
}

#[cfg(not(target_os = "android"))]
fn with_platform_tls(builder: reqwest::ClientBuilder) -> Result<reqwest::ClientBuilder, NetError> {
    Ok(builder)
}

/// The platform verifier reports some valid certificates on Android as
/// revoked, so the roots are given here instead.
#[cfg(target_os = "android")]
fn with_platform_tls(builder: reqwest::ClientBuilder) -> Result<reqwest::ClientBuilder, NetError> {
    use rustls::{ClientConfig, RootCertStore, client::WebPkiServerVerifier};

    let mut roots = RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    roots.add_parsable_certificates(rustls_native_certs::load_native_certs().certs);
    let verifier = WebPkiServerVerifier::builder(Arc::new(roots))
        .build()
        .map_err(|error| NetError::from(std::io::Error::other(error)))?;
    let config = ClientConfig::builder()
        .with_webpki_verifier(verifier)
        .with_no_client_auth();
    Ok(builder.tls_backend_preconfigured(config))
}

#[cfg(test)]
#[path = "transport_tests.rs"]
mod tests;
