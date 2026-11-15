//! Logins that finish in a browser, through OAuth 2.0 or, on servers without
//! it, the older `m.login.sso` redirect. An attempt waits here until the
//! browser comes back: through the loopback server of [`super::callback`], or
//! through the system's authentication session, which hands the redirect to
//! the app's own URI scheme back to Dart. [`WaysBack`] tells which.
//! Each attempt has an ID: Dart aborts or completes only the attempt it means,
//! and an answer for one that was replaced in the meantime reaches nothing.
//!
//! Once the browser is back the attempt is exchanged for a session, and the
//! host hears that it can't be cancelled any more. Only an abort that crossed
//! that news, or whatever replaced the attempt or the host's session
//! meanwhile, still keeps the result from being installed. An attempt holds no
//! local state but what is here, and the session a server issued for it ends
//! again unless the host installed it, so giving one up leaves nothing behind.

use super::{
    AuthFlow, LoggedIn, UnfinishedLogin, callback,
    oauth::{self, OAuthIntent, PendingGrant},
    sso::invalid_redirect,
};
use crate::error::NetError;
use meteor_dto::{BrowserLoginPage, BrowserLoginUrl, ErrorCode, HubError, HubResult};
use oauth2::CsrfToken;
use ruma::OwnedMxcUri;
use std::{
    collections::HashSet,
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex, MutexGuard},
};
use tokio::net::TcpListener;
use tokio_util::sync::CancellationToken;
use url::Url;

/// Where the system's authentication session comes back to (RFC 8252 §7.1).
/// An authorization server only registers a scheme that is the reverse of the
/// host in [`oauth::CLIENT_URI`], and the Android manifest of `meteor_files`
/// has to claim the same one.
pub const APP_REDIRECT_URI: &str = "com.github.imnotlxy.meteor:/login/callback";

/// The redirect URI of [`APP_REDIRECT_URI`]'s path under `scheme`, which has
/// to be its scheme or that with further labels: authorization servers take
/// those as well, and another app on the same device, such as the one of the
/// end-to-end scenarios, claims one of its own so that Android brings each
/// app its own logins.
pub fn app_redirect_uri(scheme: &str) -> HubResult<Url> {
    let mut uri = Url::parse(APP_REDIRECT_URI)
        .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?;
    let further = scheme.strip_prefix(uri.scheme()).map(|rest| {
        rest.is_empty()
            || rest.strip_prefix('.').is_some_and(|labels| {
                labels.split('.').all(|label| {
                    !label.is_empty()
                        && label
                            .bytes()
                            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
                })
            })
    });
    if further != Some(true) || uri.set_scheme(scheme).is_err() {
        return Err(HubError::new(
            ErrorCode::Invalid,
            format!("{scheme} is no scheme of {APP_REDIRECT_URI}"),
        ));
    }
    Ok(uri)
}

/// How the browser gets back to the app.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WayBack {
    /// To a server on a loopback port, which lives as long as the attempt.
    Loopback,
    /// To [`APP_REDIRECT_URI`], or the one [`BrowserLogins::come_back_to`]
    /// set, which whoever opened the browser passes on with
    /// [`BrowserLogins::complete_from_redirect`].
    AppScheme,
}

/// The systems that differ in how a browser gets back to an app.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum System {
    Android,
    Ios,
    Desktop,
}

impl System {
    const fn this() -> Self {
        if cfg!(target_os = "android") {
            Self::Android
        } else if cfg!(target_os = "ios") {
            Self::Ios
        } else {
            Self::Desktop
        }
    }
}

/// The way back of each kind of login.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WaysBack {
    pub oauth: WayBack,
    pub legacy_sso: WayBack,
}

impl WaysBack {
    /// A desktop has no authentication session to claim a scheme for the
    /// length of a login, and a phone has one that closes itself only for a
    /// scheme.
    ///
    /// Android hands a scheme to whichever app claims it, though, and not
    /// only to the one that opened the browser (RFC 8252 §8.1). An OAuth code
    /// is worthless without the verifier that never left this process, but
    /// the token of `m.login.sso` is all it takes to log in, so there it
    /// comes back to a port only this attempt listens on. On iOS a session
    /// gives the redirect to nobody but the app that started it.
    pub const fn of(system: System) -> Self {
        match system {
            System::Android => Self {
                oauth: WayBack::AppScheme,
                legacy_sso: WayBack::Loopback,
            },
            System::Ios => Self {
                oauth: WayBack::AppScheme,
                legacy_sso: WayBack::AppScheme,
            },
            System::Desktop => Self {
                oauth: WayBack::Loopback,
                legacy_sso: WayBack::Loopback,
            },
        }
    }
}

const MAX_PROVIDER_ICON_BYTES: usize = 1 << 20;

/// A future of [`BrowserLoginHost::install`].
pub type Installing<'a> = Pin<Box<dyn Future<Output = HubResult<()>> + Send + 'a>>;

/// What runs the accounts, for logins that end on their own time.
pub trait BrowserLoginHost: Send + Sync + 'static {
    /// The attempt can no longer be cancelled.
    fn finishing(&self, attempt: u64);

    /// Whether a login started in the session `started_in` may still go
    /// ahead. `false` once that session has been replaced: whatever replaced
    /// it reports for itself.
    fn accepts_logins(&self, started_in: u64) -> bool;

    /// Stores `login` and starts its account, which has to be
    /// `expected_user_id`'s if that is given, unless the session `started_in`
    /// turns out replaced by the time nothing else can replace it. A failure
    /// means that it wasn't taken up, and ends its session on the server.
    fn install(
        &self,
        login: LoggedIn,
        expected_user_id: Option<String>,
        started_in: u64,
    ) -> Installing<'_>;

    /// How `attempt` ended.
    fn report(&self, attempt: u64, result: HubResult<()>);
}

enum Flow {
    OAuth(Box<PendingGrant>),
    LegacySso,
}

struct PendingLogin {
    id: u64,
    flow: Flow,
    auth: AuthFlow,
    expected_user_id: Option<String>,
    /// What the host called the session this attempt belongs to. It is the
    /// attempt's own, as one can still be finishing when the next one starts.
    started_in: u64,
    state: CsrfToken,
    cancel: CancellationToken,
}

#[derive(Default)]
struct Attempts {
    last_id: u64,
    pending: Option<PendingLogin>,
    /// Attempts being exchanged for a session, until they are given up.
    redeeming: HashSet<u64>,
    /// Frees the port of the last attempt, if the browser never asked how it
    /// went.
    callback_release: Option<CancellationToken>,
}

/// The attempts of one app.
pub struct BrowserLogins {
    host: Arc<dyn BrowserLoginHost>,
    ways_back: WaysBack,
    app_redirect_uri: Mutex<Option<Url>>,
    attempts: Mutex<Attempts>,
}

impl BrowserLogins {
    pub fn new(host: Arc<dyn BrowserLoginHost>) -> Arc<Self> {
        Self::coming_back(host, WaysBack::of(System::this()))
    }

    pub fn coming_back(host: Arc<dyn BrowserLoginHost>, ways_back: WaysBack) -> Arc<Self> {
        Arc::new(Self {
            host,
            ways_back,
            app_redirect_uri: Mutex::default(),
            attempts: Mutex::default(),
        })
    }

    /// Makes logins that come back to the app's scheme come back to
    /// `scheme`, the one the app claims (see [`app_redirect_uri`]).
    pub fn come_back_to(&self, scheme: &str) -> HubResult<()> {
        let uri = app_redirect_uri(scheme)?;
        *self.app_redirect_uri_slot() = Some(uri);
        Ok(())
    }

    fn app_redirect_uri_slot(&self) -> MutexGuard<'_, Option<Url>> {
        match self.app_redirect_uri.lock() {
            Ok(uri) => uri,
            Err(poisoned) => poisoned.into_inner(),
        }
    }

    fn app_redirect_uri(&self) -> HubResult<Url> {
        match self.app_redirect_uri_slot().clone() {
            Some(uri) => Ok(uri),
            None => Url::parse(APP_REDIRECT_URI)
                .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string())),
        }
    }

    fn attempts(&self) -> MutexGuard<'_, Attempts> {
        match self.attempts.lock() {
            Ok(attempts) => attempts,
            Err(poisoned) => poisoned.into_inner(),
        }
    }

    /// Starts an OAuth login, in place of any attempt there is. `page` is what
    /// the browser shows when it comes back.
    pub async fn start_oauth(
        self: &Arc<Self>,
        server_name_or_url: &str,
        intent: OAuthIntent,
        expected_user_id: Option<String>,
        page: BrowserLoginPage,
        started_in: u64,
    ) -> HubResult<BrowserLoginUrl> {
        self.discard_all();
        let auth = AuthFlow::discover(server_name_or_url).await?;
        auth.ensure_sliding_sync_supported().await?;
        let (redirect_uri, listener) = self.ways_back.oauth.bind(self.app_redirect_uri()?).await?;
        let authorization = oauth::authorize(auth.net(), &redirect_uri, intent)
            .await
            .map_err(|error| NetError::from(error).to_hub("Failed to start OAuth login"))?;
        Ok(self.wait_for_browser(
            Flow::OAuth(Box::new(authorization.grant)),
            auth,
            expected_user_id,
            started_in,
            authorization.state,
            listener,
            redirect_uri,
            page,
            authorization.url.to_string(),
        ))
    }

    /// Starts a login through a server's `m.login.sso` redirect, at identity
    /// provider `idp_id` if the server offers a choice. Otherwise it goes like
    /// [`Self::start_oauth`].
    pub async fn start_sso(
        self: &Arc<Self>,
        server_name_or_url: &str,
        idp_id: Option<&str>,
        expected_user_id: Option<String>,
        page: BrowserLoginPage,
        started_in: u64,
    ) -> HubResult<BrowserLoginUrl> {
        self.discard_all();
        let auth = AuthFlow::discover(server_name_or_url).await?;
        auth.ensure_sliding_sync_supported().await?;
        let (redirect_uri, listener) = self
            .ways_back
            .legacy_sso
            .bind(self.app_redirect_uri()?)
            .await?;
        // The server keeps the query of the URL it redirects to, and
        // `m.login.sso` has no state of its own to tell this attempt's
        // redirect by.
        let state = CsrfToken::new_random();
        let mut return_url = redirect_uri.clone();
        return_url
            .query_pairs_mut()
            .append_pair("state", state.secret());
        let auth_url = auth
            .sso_url(&return_url, idp_id)
            .await
            .map_err(|error| error.to_hub("Failed to start SSO login"))?;
        Ok(self.wait_for_browser(
            Flow::LegacySso,
            auth,
            expected_user_id,
            started_in,
            state,
            listener,
            redirect_uri,
            page,
            auth_url,
        ))
    }

    /// Makes this the attempt waiting for the browser.
    #[allow(clippy::too_many_arguments)]
    fn wait_for_browser(
        self: &Arc<Self>,
        flow: Flow,
        auth: AuthFlow,
        expected_user_id: Option<String>,
        started_in: u64,
        state: CsrfToken,
        listener: Option<TcpListener>,
        redirect_uri: Url,
        page: BrowserLoginPage,
        auth_url: String,
    ) -> BrowserLoginUrl {
        let cancel = CancellationToken::new();
        let release = CancellationToken::new();
        let secret = state.secret().clone();
        let attempt = {
            let mut attempts = self.attempts();
            attempts.last_id += 1;
            let id = attempts.last_id;
            let replaced = attempts.pending.replace(PendingLogin {
                id,
                flow,
                auth,
                expected_user_id,
                started_in,
                state,
                cancel: cancel.clone(),
            });
            if let Some(replaced) = replaced {
                replaced.cancel.cancel();
            }
            if listener.is_some()
                && let Some(previous) = attempts.callback_release.replace(release.clone())
            {
                previous.cancel();
            }
            id
        };
        let session_redirect = listener.is_none().then(|| redirect_uri.to_string());
        let session_state = listener.is_none().then(|| secret.clone());
        if let Some(listener) = listener {
            self.spawn_callback_server(
                attempt,
                listener,
                redirect_uri,
                secret,
                page,
                cancel,
                release,
            );
        }
        BrowserLoginUrl {
            attempt,
            auth_url,
            redirect_uri: session_redirect,
            redirect_state: session_state,
        }
    }

    /// The completion is a task of its own, as the server may stop before it
    /// has ended.
    #[allow(clippy::too_many_arguments)]
    fn spawn_callback_server(
        self: &Arc<Self>,
        attempt: u64,
        listener: TcpListener,
        redirect_uri: Url,
        state: String,
        page: BrowserLoginPage,
        cancel: CancellationToken,
        release: CancellationToken,
    ) {
        let logins = self.clone();
        tokio::spawn(async move {
            let completing = logins.clone();
            let finish = |url| {
                let completing =
                    tokio::spawn(async move { completing.complete(attempt, url).await });
                async move { completing.await.ok().flatten() }
            };
            let served =
                callback::serve(listener, redirect_uri, state, page, cancel, release, finish).await;
            if let Err(error) = served {
                logins.fail(
                    attempt,
                    HubError::new(
                        ErrorCode::Unknown,
                        format!("The redirect server stopped: {error}"),
                    ),
                );
            }
        });
    }

    /// Finishes login `attempt` with the redirect the browser came back with.
    /// `None` when the attempt was discarded in the meantime, and nobody is
    /// waiting for its outcome any more.
    pub async fn complete(&self, attempt: u64, url: Url) -> Option<HubResult<()>> {
        let pending = match self.begin_redeeming(attempt, &url)? {
            Ok(pending) => pending,
            Err(error) => return Some(Err(error)),
        };
        let PendingLogin {
            flow,
            auth,
            expected_user_id,
            started_in,
            state,
            ..
        } = pending;
        let redeemed = redeem(flow, &auth, &state, url).await;

        let wanted = self.attempts().redeeming.remove(&attempt);
        if !wanted || !self.host.accepts_logins(started_in) {
            if let Ok(unfinished) = redeemed {
                unfinished.give_up().await;
            }
            // For a page still showing this attempt when the session changed.
            self.report(
                attempt,
                Err(HubError::new(
                    ErrorCode::LoginCancelled,
                    "The login was replaced while it finished",
                )),
            );
            return None;
        }
        let result = match redeemed {
            Ok(unfinished) => self.install(unfinished, expected_user_id, started_in).await,
            Err(error) => Err(error),
        };
        self.report(attempt, result.clone());
        Some(result)
    }

    async fn install(
        &self,
        unfinished: UnfinishedLogin,
        expected_user_id: Option<String>,
        started_in: u64,
    ) -> HubResult<()> {
        let login = unfinished.login.clone();
        let installed = self.host.install(login, expected_user_id, started_in).await;
        match installed {
            Ok(()) => unfinished.taken_up(),
            Err(_) => unfinished.give_up().await,
        }
        installed
    }

    /// Takes the attempt `url` came back for off the waiting list, unless it
    /// is gone (`None`) or `url` isn't its redirect.
    fn begin_redeeming(&self, attempt: u64, url: &Url) -> Option<HubResult<PendingLogin>> {
        let pending = self.take_pending(attempt)?;
        // Whatever replaced the session this login waited in reports for
        // itself.
        if !self.host.accepts_logins(pending.started_in) {
            pending.cancel.cancel();
            return None;
        }
        if !callback::carries_state(url, pending.state.secret()) {
            pending.cancel.cancel();
            let error = invalid_redirect();
            self.report(attempt, Err(error.clone()));
            return Some(Err(error));
        }
        self.attempts().redeeming.insert(attempt);
        self.host.finishing(attempt);
        Some(Ok(pending))
    }

    fn take_pending(&self, attempt: u64) -> Option<PendingLogin> {
        let mut attempts = self.attempts();
        if attempts.pending.as_ref()?.id != attempt {
            return None;
        }
        attempts.pending.take()
    }

    /// Ends login `attempt` with `error`, unless it was discarded already.
    pub fn fail(&self, attempt: u64, error: HubError) {
        if let Some(pending) = self.take_pending(attempt) {
            pending.cancel.cancel();
            self.report(attempt, Err(error));
        }
    }

    /// The authentication session's way back. A redirect of an attempt that
    /// is gone is ignored like one reaching a closed port on desktop.
    pub async fn complete_from_redirect(&self, attempt: u64, redirect_url: &str) {
        match Url::parse(redirect_url) {
            Ok(url) => {
                self.complete(attempt, url).await;
            }
            Err(error) => {
                self.fail(
                    attempt,
                    HubError::invalid(format!("Failed to parse redirect URL: {error}")),
                );
            }
        }
    }

    /// A redirect already on its way either finished first or finds the
    /// attempt gone. An attempt being exchanged is dropped when the exchange
    /// ends.
    pub fn abort(&self, attempt: u64) {
        self.attempts().redeeming.remove(&attempt);
        if let Some(pending) = self.take_pending(attempt) {
            pending.cancel.cancel();
        }
    }

    /// Drops the login waiting for the browser, if any, and the one being
    /// exchanged.
    pub fn discard_all(&self) {
        let pending = {
            let mut attempts = self.attempts();
            attempts.redeeming.clear();
            attempts.pending.take()
        };
        if let Some(pending) = pending {
            pending.cancel.cancel();
        }
    }

    fn report(&self, attempt: u64, result: HubResult<()>) {
        self.host.report(attempt, result);
    }
}

impl WayBack {
    /// The redirect URI of a new attempt, `app_redirect_uri` or a loopback
    /// one, and the listener behind a loopback one.
    async fn bind(self, app_redirect_uri: Url) -> HubResult<(Url, Option<TcpListener>)> {
        let failed = |context: &str, error: &dyn std::fmt::Display| {
            HubError::new(ErrorCode::Unknown, format!("{context}: {error}"))
        };
        if self == Self::AppScheme {
            return Ok((app_redirect_uri, None));
        }
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|error| failed("Failed to start redirect server", &error))?;
        let port = listener
            .local_addr()
            .map_err(|error| failed("Failed to get redirect port", &error))?
            .port();
        let uri = Url::parse(&format!("http://127.0.0.1:{port}/callback"))
            .map_err(|error| failed("Failed to parse redirect URI", &error))?;
        Ok((uri, Some(listener)))
    }
}

async fn redeem(
    flow: Flow,
    auth: &AuthFlow,
    state: &CsrfToken,
    url: Url,
) -> HubResult<UnfinishedLogin> {
    match flow {
        Flow::OAuth(grant) => {
            let finished = match oauth::code_in(&url, state) {
                Ok(code) => oauth::finish(auth.net(), *grant, code).await,
                Err(error) => Err(NetError::from(error)),
            };
            finished.map_err(|error| error.to_hub("OAuth login failed"))
        }
        Flow::LegacySso => auth.finish_sso(&url).await,
    }
}

/// The icon of an identity provider. There is no account to fetch it with yet,
/// so this goes through the unauthenticated media API, which not every server
/// still answers. `None` when there is nothing to show.
pub async fn sso_provider_icon(homeserver_url: &str, mxc_uri: String) -> Option<Vec<u8>> {
    let (server, media_id) = OwnedMxcUri::from(mxc_uri)
        .parts()
        .ok()
        .map(|(server, id)| (server.to_string(), id.to_owned()))?;
    let mut url = Url::parse(homeserver_url).ok()?;
    url.path_segments_mut()
        .ok()?
        .pop_if_empty()
        .extend(["_matrix", "media", "v3", "download", &server, &media_id]);
    let net = crate::Net::anonymous(url.clone()).ok()?;
    let mut response = net
        .http()
        .get(url)
        .send()
        .await
        .ok()?
        .error_for_status()
        .ok()?;
    if response
        .content_length()
        .is_some_and(|length| length > MAX_PROVIDER_ICON_BYTES as u64)
    {
        return None;
    }
    let mut icon = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if icon.len() + chunk.len() > MAX_PROVIDER_ICON_BYTES {
            return None;
        }
        icon.extend_from_slice(&chunk);
    }
    Some(icon)
}

#[cfg(test)]
#[path = "browser_tests.rs"]
mod tests;
