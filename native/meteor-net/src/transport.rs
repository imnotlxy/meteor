//! Sends `ruma` requests to one homeserver.

use crate::{
    error::{EndpointFailure, NetError, Throttled, TransportError, response_failure},
    refresh::{ActiveSession, Admission, Recovery, RefreshLock, SessionEvent, Spending},
    retry::{EarlyEnd, Retry, RetryState, RetryWait, RetryWatch, SendOptions},
    session::{SessionMeta, SessionStore, SessionTokens, StoredAuthSession, StoredSession},
    tasks::AccountTasks,
};
use http::{Method, StatusCode};
use reqwest::redirect;
use ruma::api::{
    EndpointError, FeatureFlag, IncomingResponseExt, OutgoingRequest, OutgoingRequestExt,
    SupportedVersions,
    auth_scheme::{
        AccessToken, AccessTokenOptional, AppserviceToken, AppserviceTokenOptional, AuthScheme,
        NoAccessToken, NoAuthentication, SendAccessToken,
    },
    client::discovery::get_supported_versions,
    error::Error as ApiError,
    path_builder::{PathBuilder, SinglePath, VersionHistory},
};
use std::{
    borrow::Cow,
    future::Future,
    sync::Arc,
    time::{Duration, SystemTime},
};
use tokio::sync::{Mutex, broadcast, watch};
use url::{Host, Url};

/// The default for a request without a timeout of its own.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

const USER_AGENT: &str = concat!("Meteor/", env!("METEOR_APP_VERSION"));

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
    /// Moves on with every answer of the server, whatever it says.
    answers: watch::Sender<u64>,
    /// Moves on with every answer that is a success: sync's first one after
    /// an outage says that the server can be reached again.
    successes: watch::Sender<u64>,
}

impl Net {
    /// For what comes before a session: discovery and logins.
    pub fn anonymous(homeserver: Url) -> Result<Self, NetError> {
        Self::build(homeserver, None, never_downgraded())
    }

    /// For a server that is handed a secret, or names one that is: it follows
    /// a redirect only on the host it was named by, and never down to an
    /// address that [`Net::is_secure_address`] refuses.
    pub fn anonymous_confined(server: Url) -> Result<Self, NetError> {
        let confined = redirect::Policy::custom(|attempt| {
            let (Some(named), Some(from)) = (attempt.previous().first(), attempt.previous().last())
            else {
                return attempt.stop();
            };
            if attempt.previous().len() > MAX_CONFINED_REDIRECTS
                || !follows_confined(named, from, attempt.url())
            {
                return attempt.stop();
            }
            attempt.follow()
        });
        Self::build(server, None, confined)
    }

    /// Whether what is sent to `url` stays between the two ends: HTTPS, or
    /// plain HTTP that never leaves the machine.
    pub fn is_secure_address(url: &Url) -> bool {
        match (url.scheme(), url.host()) {
            ("https", Some(_)) => true,
            ("http", Some(Host::Ipv4(address))) => address.is_loopback(),
            ("http", Some(Host::Ipv6(address))) => address.is_loopback(),
            ("http", Some(Host::Domain(domain))) => domain.eq_ignore_ascii_case("localhost"),
            _ => false,
        }
    }

    /// Takes up a stored session. `lock` keeps other processes from spending
    /// the same refresh token. No lock is the default, as the
    /// right one depends on the platform: see `FileRefreshLock`.
    pub fn restore(
        stored: StoredSession,
        store: SessionStore,
        lock: Arc<dyn RefreshLock>,
        tasks: AccountTasks,
    ) -> Result<Self, NetError> {
        let homeserver =
            Url::parse(&stored.homeserver_url).map_err(|_| NetError::InvalidServerAddress)?;
        let session = ActiveSession::new(stored, store, lock, tasks);
        Self::build(homeserver, Some(Arc::new(session)), never_downgraded())
    }

    fn build(
        homeserver: Url,
        session: Option<Arc<ActiveSession>>,
        redirects: redirect::Policy,
    ) -> Result<Self, NetError> {
        Ok(Self {
            inner: Arc::new(Inner {
                http: http_client(redirects)?,
                undirected_http: http_client(redirect::Policy::none())?,
                homeserver,
                versions: Mutex::new(None),
                session,
                answers: watch::Sender::new(0),
                successes: watch::Sender::new(0),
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
    pub fn subscribe_to_answers(&self) -> watch::Receiver<u64> {
        self.inner.answers.subscribe()
    }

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

    /// From here on the session takes no requests but [`Self::send_last`], and
    /// nothing but that starts a refresh: all that goes on is ending it.
    /// Requests fail with [`NetError::NotSignedIn`], at their next attempt if
    /// they were under way.
    pub fn close_to_requests(&self) {
        if let Some(session) = &self.inner.session {
            session.close_to_requests();
        }
    }

    /// Runs `work` on the tokens the session ends up with, for what has to
    /// name them to the server. A session still taking requests can move on
    /// from them meanwhile, see [`Self::close_to_requests`]; other processes
    /// can't. `work` sends no [`Self::send_last`]: it would wait for itself
    /// if its token turned out expired.
    pub async fn with_last_session<T, Work>(
        &self,
        work: impl FnOnce(StoredAuthSession) -> Work,
    ) -> Result<T, NetError>
    where
        Work: Future<Output = T>,
    {
        let session = self.inner.session.as_ref().ok_or(NetError::NotSignedIn)?;
        session.clone().with_last_session(self.clone(), work).await
    }

    /// For a request sent past [`Self::send`]: the server rejected
    /// `sent_access_token`, so try to get another one. `Ok` means that the
    /// request can go out again with [`Self::access_token`].
    pub async fn recover_rejected_token(&self, sent_access_token: &str) -> Result<(), NetError> {
        let session = self.inner.session.as_ref().ok_or(NetError::NotSignedIn)?;
        if !session.admits(Admission::Ordinary) {
            return Err(NetError::NotSignedIn);
        }
        session
            .clone()
            .recover(
                self.clone(),
                sent_access_token.to_owned(),
                Spending::Allowed,
            )
            .await?;
        Ok(())
    }

    /// Replaces the tokens without waiting for the server to reject them.
    pub async fn refresh_access_token(&self) -> Result<(), NetError> {
        let token = self.access_token().ok_or(NetError::NotSignedIn)?;
        self.recover_rejected_token(&token).await
    }

    /// Replaces the tokens if the access token is past half its lifetime, see
    /// [`crate::TokenExpiry::is_past_half_life`]. For the main app, so that
    /// the processes the system cuts short rarely have to.
    pub async fn refresh_if_past_half_life(&self) -> Result<(), NetError> {
        let tokens = self.tokens().ok_or(NetError::NotSignedIn)?;
        let due = tokens
            .access_token_expiry
            .is_some_and(|expiry| expiry.is_past_half_life(SystemTime::now()));
        if !due {
            return Ok(());
        }
        self.recover_rejected_token(&tokens.access_token).await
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
        self.send_admitted(Admission::Ordinary, request, options, None)
            .await
    }

    /// [`Self::send_with`] for a request someone follows through `watch`.
    pub async fn send_watched<R>(
        &self,
        request: R,
        options: SendOptions,
        watch: &RetryWatch,
    ) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        self.send_admitted(Admission::Ordinary, request, options, Some(watch))
            .await
    }

    /// [`Self::send_with`] that calls `stamp` right before each attempt goes
    /// out, retries and recovered tokens included, and returns the answer
    /// with the stamp of the attempt that got it: for whoever orders answers
    /// by when the server was asked.
    pub async fn send_stamped<R, S>(
        &self,
        request: R,
        options: SendOptions,
        stamp: impl Fn() -> S,
    ) -> Result<(R::IncomingResponse, S), NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        let admission = Admission::Ordinary;
        let stamp = &stamp;
        self.with_recovery(options.retry, admission, None, |access_token| {
            let request = request.clone();
            async move {
                let token = access_token.as_deref();
                (self.send_once_stamped(request, options, token, stamp)).await
            }
        })
        .await
    }

    /// [`Self::send_with`], also for a session closed to requests.
    pub async fn send_last<R>(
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
        self.send_admitted(Admission::Last, request, options, None)
            .await
    }

    async fn send_admitted<R>(
        &self,
        admission: Admission,
        request: R,
        options: SendOptions,
        watch: Option<&RetryWatch>,
    ) -> Result<R::IncomingResponse, NetError>
    where
        R: OutgoingRequest,
        R::Authentication: AuthInput,
        R::PathBuilder: PathInput,
        R::EndpointError: EndpointFailure,
    {
        self.with_recovery(options.retry, admission, watch, |access_token| {
            let request = request.clone();
            async move {
                self.send_once(request, options, access_token.as_deref())
                    .await
            }
        })
        .await
    }

    /// For a body or answer too large for [`Self::send`], which goes through
    /// the same token recovery and retries. `build` makes the request for each
    /// attempt, from the client to send it with and the token to send, so
    /// that a file is read anew. Only a successful answer comes back, with its
    /// body still to read.
    pub async fn send_streamed(
        &self,
        retry: Retry,
        build: impl Fn(&reqwest::Client, Option<&str>) -> reqwest::RequestBuilder,
    ) -> Result<reqwest::Response, NetError> {
        self.send_streamed_where(retry, StatusCode::is_success, build)
            .await
    }

    /// [`Self::send_streamed`] for an endpoint where `answers` tells which
    /// statuses are answers, such as the `304` of a conditional request.
    pub async fn send_streamed_where(
        &self,
        retry: Retry,
        answers: impl Fn(&StatusCode) -> bool,
        build: impl Fn(&reqwest::Client, Option<&str>) -> reqwest::RequestBuilder,
    ) -> Result<reqwest::Response, NetError> {
        let build = &build;
        let answers = &answers;
        let admission = Admission::Ordinary;
        self.with_recovery(retry, admission, None, |access_token| async move {
            let request = build(self.http(), access_token.as_deref());
            let response = request
                .send()
                .await
                .map_err(TransportError::from)
                .map_err(NetError::Transport)?;
            let status = response.status();
            if answers(&status) {
                Ok(response)
            } else if stopped_redirect(status) {
                Err(NetError::Redirected { status })
            } else {
                Err(failure_of_answer(response).await)
            }
        })
        .await
    }

    async fn with_recovery<T, F, Attempt>(
        &self,
        retry: Retry,
        admission: Admission,
        watch: Option<&RetryWatch>,
        mut attempt: Attempt,
    ) -> Result<T, NetError>
    where
        F: Future<Output = Result<T, NetError>>,
        Attempt: FnMut(Option<String>) -> F,
    {
        let mut retries = RetryState::new(retry);
        let mut refreshed_to = None;
        let mut successes = self.inner.successes.subscribe();
        loop {
            successes.mark_unchanged();
            if let Some(session) = &self.inner.session {
                if !session.admits(admission) {
                    return Err(NetError::NotSignedIn);
                }
                session.clone().store_unstored_tokens(self.clone()).await?;
            }
            let access_token = self.access_token();
            let failure = match attempt(access_token.clone()).await {
                Ok(response) => return Ok(response),
                Err(failure) => failure,
            };
            let failure = match (
                failure.is_unknown_token(),
                &self.inner.session,
                access_token,
            ) {
                (true, Some(session), Some(sent)) if session.admits(admission) => {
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
                        Ok(Recovery::NothingNewer) => return Err(failure),
                        Err(recovery_failure) => recovery_failure,
                    }
                }
                _ => failure,
            };
            let Some(wait) = retries.wait_after(&failure) else {
                return Err(failure);
            };
            if let Some(watch) = watch {
                watch.report(&failure);
            }
            if sit_out(wait, watch, &mut successes).await == WaitEnd::Recovered {
                retries.woken_by_recovery();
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
                Err(failure) => match retries.wait_after(&failure) {
                    Some(wait) => tokio::time::sleep(wait.delay).await,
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
        let sent = self.send_once_stamped(request, options, access_token, || ());
        Ok(sent.await?.0)
    }

    /// [`Self::send_once`], with `stamp` called as late as can be before the
    /// request goes out.
    async fn send_once_stamped<R, S>(
        &self,
        request: R,
        options: SendOptions,
        access_token: Option<&str>,
        stamp: impl FnOnce() -> S,
    ) -> Result<(R::IncomingResponse, S), NetError>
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
        let stamped = stamp();
        let response = self.execute(http_request, options.timeout).await?;
        let (parts, body) = response.into_parts();
        let throttled = Throttled::in_answer(parts.status, &parts.headers);
        let response = R::IncomingResponse::try_from_http_response(http::Response::from_parts(
            parts,
            body.as_slice(),
        ))
        .map_err(|error| {
            let failure = response_failure(error);
            match throttled {
                Some(throttled) => throttled.with_body(failure),
                None => failure,
            }
        })?;
        Ok((response, stamped))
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
        let response = match *request.method() {
            Method::GET | Method::HEAD => self.inner.http.execute(request).await?,
            _ => self.execute_undirected(request).await?,
        };
        if stopped_redirect(response.status()) {
            return Err(NetError::Redirected {
                status: response.status(),
            });
        }
        self.inner.answers.send_modify(|count| *count += 1);
        if response.status().is_success() {
            self.inner.successes.send_modify(|count| *count += 1);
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

    /// The one redirect a request with a body may take is to the secure
    /// address of the same service, see [`is_secure_upgrade`]: whatever it
    /// carries went out in the clear to that service already, so going there
    /// again gives away nothing, while servers commonly send all of `http://`
    /// there. The method stays, whichever status said so.
    async fn execute_undirected(
        &self,
        request: reqwest::Request,
    ) -> Result<reqwest::Response, NetError> {
        let resend = request.try_clone();
        let response = self.inner.undirected_http.execute(request).await?;
        let status = response.status();
        if !status.is_redirection() {
            return Ok(response);
        }
        let Some((mut resend, upgraded)) = resend.zip(secure_upgrade(&response)) else {
            return Err(NetError::Redirected { status });
        };
        *resend.url_mut() = upgraded;
        let response = self.inner.undirected_http.execute(resend).await?;
        match response.status() {
            status if status.is_redirection() => Err(NetError::Redirected { status }),
            _ => Ok(response),
        }
    }

    /// Learns what the path of `R` depends on, so that sending it asks the
    /// server nothing else first.
    pub(crate) async fn prepare_path<R>(&self) -> Result<(), NetError>
    where
        R: OutgoingRequest,
        R::PathBuilder: PathInput,
    {
        if R::PathBuilder::NEEDS_VERSIONS {
            self.supported_versions().await?;
        }
        Ok(())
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

    /// Whether the server answers at all, which needs no session.
    pub async fn probe(&self, timeout: Duration) -> Result<(), NetError> {
        self.fetch_versions(SendOptions::default().with_timeout(timeout))
            .await
            .map(|_| ())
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

#[derive(PartialEq)]
enum WaitEnd {
    Recovered,
    Other,
}

async fn sit_out(
    wait: RetryWait,
    watch: Option<&RetryWatch>,
    successes: &mut watch::Receiver<u64>,
) -> WaitEnd {
    let elapsed = tokio::time::sleep(wait.delay);
    if wait.ends_early == EarlyEnd::Nothing {
        elapsed.await;
        return WaitEnd::Other;
    }
    let asked = async {
        match watch {
            Some(watch) => watch.next_attempt_wanted().await,
            None => std::future::pending().await,
        }
    };
    let recovered = async {
        if wait.ends_early != EarlyEnd::WhenAskedOrRecovered || successes.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    };
    tokio::select! {
        () = elapsed => WaitEnd::Other,
        () = asked => WaitEnd::Other,
        () = recovered => WaitEnd::Recovered,
    }
}

/// What a failed answer to a streamed request says, read the way the answer of
/// a `ruma` request is.
async fn failure_of_answer(response: reqwest::Response) -> NetError {
    let status = response.status();
    let throttled = Throttled::in_answer(status, response.headers());
    let body = match response.bytes().await {
        Ok(body) => body,
        Err(error) => return NetError::Transport(error.into()),
    };
    let mut answer = http::Response::new(body.as_ref());
    *answer.status_mut() = status;
    let failure = NetError::Api(ApiError::from_http_response(answer));
    match throttled {
        Some(throttled) => throttled.with_body(failure),
        None => failure,
    }
}

/// Where `response` sends its request, if that only makes it secure.
fn secure_upgrade(response: &reqwest::Response) -> Option<Url> {
    let location = response.headers().get(http::header::LOCATION)?;
    let target = response.url().join(location.to_str().ok()?).ok()?;
    is_secure_upgrade(response.url(), &target).then_some(target)
}

/// Whether `target` is the service at `from`, only over TLS. A host runs more
/// than one service, so the port has to say the same: 80 goes with 443, and
/// any other port serves TLS on that very port. Credentials in the address
/// would come from whoever wrote the redirect.
fn is_secure_upgrade(from: &Url, target: &Url) -> bool {
    let same_service = match (from.port_or_known_default(), target.port_or_known_default()) {
        (Some(80), Some(443)) => true,
        (from, target) => from == target,
    };
    from.scheme() == "http"
        && target.scheme() == "https"
        && from.host() == target.host()
        && same_service
        && target.username().is_empty()
        && target.password().is_none()
}

/// As many as reqwest's own policy follows.
const MAX_CONFINED_REDIRECTS: usize = 10;

/// Whether a confined [`Net`] named by `named` follows a redirect from `from`
/// to `target`.
fn follows_confined(named: &Url, from: &Url, target: &Url) -> bool {
    target.host() == named.host() && !is_downgrade(from, target) && Net::is_secure_address(target)
}

/// Redirects go anywhere but from HTTPS down to plain HTTP, where whoever is
/// on the way could read and change what HTTPS kept from them: an answer that
/// decides where secrets go next, such as a `.well-known` file or the OAuth
/// metadata, or media. The redirect then ends the request, see
/// [`stopped_redirect`].
fn never_downgraded() -> redirect::Policy {
    redirect::Policy::custom(|attempt| {
        if follows_never_downgraded(attempt.previous(), attempt.url()) {
            attempt.follow()
        } else {
            attempt.stop()
        }
    })
}

/// A redirect a client did not follow, which is all a final answer with such
/// a status can be where it is no answer of the endpoint.
fn stopped_redirect(status: StatusCode) -> bool {
    status.is_redirection()
}

/// Whether a client of [`never_downgraded`] that went through `previous`
/// follows a redirect to `target`.
fn follows_never_downgraded(previous: &[Url], target: &Url) -> bool {
    previous.len() <= MAX_CONFINED_REDIRECTS
        && previous
            .last()
            .is_some_and(|from| !is_downgrade(from, target))
}

/// Going from `from` to `to` gives up HTTPS, even to this machine.
pub(crate) fn is_downgrade(from: &Url, to: &Url) -> bool {
    from.scheme() == "https" && to.scheme() != "https"
}

fn http_client(redirects: redirect::Policy) -> Result<reqwest::Client, NetError> {
    let builder = reqwest::Client::builder()
        .redirect(redirects)
        .user_agent(USER_AGENT)
        .timeout(REQUEST_TIMEOUT)
        .tls_version_min(reqwest::tls::Version::TLS_1_2);
    Ok(with_platform_tls(builder)?.build()?)
}

#[cfg(not(any(target_os = "android", test)))]
fn with_platform_tls(builder: reqwest::ClientBuilder) -> Result<reqwest::ClientBuilder, NetError> {
    Ok(builder)
}

/// This crate's own tests trust their test CA, and nothing else.
#[cfg(all(test, not(target_os = "android")))]
fn with_platform_tls(builder: reqwest::ClientBuilder) -> Result<reqwest::ClientBuilder, NetError> {
    let root = reqwest::Certificate::from_der(&crate::testing::test_root())?;
    Ok(builder.tls_certs_only([root]))
}

#[cfg(target_os = "android")]
use crate::platform_tls::with_platform_tls;

#[cfg(test)]
#[path = "transport_tests.rs"]
mod tests;
