//! What happens when the server rejects a session's access token.
//!
//! Several processes share one session: the main app, the notification
//! service extension and Android's background isolate. Refresh tokens are
//! single-use, so two processes spending the same one sign the session out.
//! Hence every refresh runs under the [`RefreshLock`] and starts by reading
//! `meteor_session.json`, the source of truth: tokens another process stored
//! are taken as they are, and only otherwise is a refresh token spent, whose
//! result is on disk before the lock goes.
//!
//! That lock can lapse under a suspended process, so it alone doesn't make the
//! spending safe. A process about to spend a token first holds the flight lock
//! and records the flight in the session file, checking in that one step that
//! the token is still the stored one. Everyone else waits for the flight to
//! end instead of deciding from a lapsed lease, as the server's answer, or the
//! request itself, may yet be on its way. See
//! [`crate::SessionStore::flight_lock_file`], [`crate::SessionStore::begin_refresh`]
//! and [`crate::SessionStore::finish_refresh`], the last of which is the fence
//! on the answer.
//!
//! New tokens are only used once they are on disk. Using them is what makes
//! the server drop the old ones, so a process that used tokens it never stored
//! and then died would leave a file nothing works with. Until a failed write
//! went through after all, the session stays on its old tokens and everything
//! that wants to use it gets the storage error.
//!
//! In a process, requests rejected together share one run of all that, which
//! is a task of its own: a caller giving up must not lose a rotated token.
//! It is one of the account's tasks, as nothing may touch the session's files
//! once the account ended. An answer that this leaves unheard costs nothing:
//! its flight stays on record, and the next start spends the token again.
//!
//! The session only ends with the server turning down every token there is,
//! as [`SessionEvent::Revoked`]. Everything else leaves it as it is.

use crate::{
    auth::oauth,
    error::{NetError, OAuthError, OAuthTokenError, RefreshError, RefreshRejection},
    legacy_password_refresh::only_the_main_app_refreshes,
    retry::SendOptions,
    session::{
        FlightEnd, FlightStart, RefreshFlight, SessionMeta, SessionStore, SessionTokens,
        StoredAuthSession, StoredSession, TokenAdoption, hold_lock,
    },
    tasks::AccountTasks,
    transport::Net,
};
use meteor_faults::crash_point;
use oauth2::basic::BasicErrorResponseType;
use ruma::api::{client::session::refresh_token, error::ErrorKind};
use std::{
    fmt,
    fs::File,
    future::Future,
    io,
    pin::Pin,
    sync::{
        Arc, Mutex, MutexGuard, RwLock,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::sync::{broadcast, watch};

/// Which process this is, as the main app alone ends a session and refreshes
/// [`crate::legacy_password_refresh`] sessions.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProcessRole {
    MainApp,
    /// A notification process, which goes away as soon as its push is done.
    Background,
}

/// What became of the session behind a [`Net`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SessionEvent {
    /// Other tokens are in use now, and stored.
    TokensChanged,
    /// The server rejected the session and there are no other tokens to try:
    /// the session is over. It is the main app's to end; other processes
    /// leave it alone.
    Revoked,
}

/// A [`RefreshLock`] that is held; dropping it releases the lock.
pub trait HeldRefreshLock: Send {
    /// Whether the lock has gone to someone else meanwhile. Whoever hears
    /// this before spending a token has to get the lock anew.
    fn is_lost(&self) -> bool;
}

impl HeldRefreshLock for File {
    fn is_lost(&self) -> bool {
        false
    }
}

pub type RefreshLease = Box<dyn HeldRefreshLock>;

/// A future of [`RefreshLock::acquire`].
pub type Acquiring<'a> = Pin<Box<dyn Future<Output = io::Result<RefreshLease>> + Send + 'a>>;

/// Keeps other processes from refreshing the same session at the same time.
///
/// Holders keep it across the refresh request, so an implementation must not
/// leave a process that died, or one suspended for good, holding it forever.
/// A holder that resumes after losing it is covered by the flight of the
/// refresh, see the top of this module.
pub trait RefreshLock: Send + Sync + fmt::Debug {
    fn acquire(&self) -> Acquiring<'_>;
}

/// How a rejected token was dealt with.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Recovery {
    /// The server issued new tokens.
    Refreshed,
    /// Other tokens were already there, which the server may or may not take.
    Adopted,
    /// This process doesn't refresh this session, and nothing newer is stored.
    LeftToMainApp,
    /// Nothing newer is stored, and the caller did not want a refresh.
    NothingNewer,
}

/// Whether a rejected token may cost a refresh token.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Spending {
    Allowed,
    /// The rejected token just came out of a refresh, so another one can't be
    /// expected to fare better. Tokens someone else stored still can.
    OnlyStoredTokens,
}

/// Who a request is for, once a session was closed to requests.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Admission {
    Ordinary,
    /// What ends the session, the only request it still takes.
    Last,
}

type Recovering = watch::Receiver<Option<Result<Recovery, NetError>>>;

/// The session of a [`Net`].
pub(crate) struct ActiveSession {
    session: RwLock<StoredAuthSession>,
    store: SessionStore,
    refreshes: bool,
    lock: Arc<dyn RefreshLock>,
    tasks: AccountTasks,
    /// What a refresh returned and a failed write kept from the disk. Its
    /// refresh token is the one to go on with, and only storing it makes its
    /// access token usable.
    unstored: Mutex<Option<Unstored>>,
    revoked: AtomicBool,
    closed_to_requests: AtomicBool,
    recovering: Mutex<Option<Recovering>>,
    events: broadcast::Sender<SessionEvent>,
    meta: SessionMeta,
}

/// The flight stays held: for anyone else, its token would look free to spend.
struct Unstored {
    tokens: SessionTokens,
    flight: RefreshFlight,
    _held: File,
}

impl fmt::Debug for ActiveSession {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("ActiveSession")
            .field("meta", &self.meta)
            .finish_non_exhaustive()
    }
}

impl ActiveSession {
    pub(crate) fn new(
        stored: StoredSession,
        store: SessionStore,
        role: ProcessRole,
        lock: Arc<dyn RefreshLock>,
        tasks: AccountTasks,
    ) -> Self {
        let refreshes =
            role == ProcessRole::MainApp || !only_the_main_app_refreshes(&stored.session);
        Self {
            meta: stored.session.meta().clone(),
            session: RwLock::new(stored.session),
            store,
            refreshes,
            lock,
            tasks,
            unstored: Mutex::new(None),
            revoked: AtomicBool::new(false),
            closed_to_requests: AtomicBool::new(false),
            recovering: Mutex::new(None),
            events: broadcast::channel(16).0,
        }
    }

    pub(crate) fn meta(&self) -> &SessionMeta {
        &self.meta
    }

    pub(crate) fn tokens(&self) -> SessionTokens {
        self.current().tokens().clone()
    }

    pub(crate) fn close_to_requests(&self) {
        self.closed_to_requests.store(true, Ordering::Release);
    }

    pub(crate) fn admits(&self, admission: Admission) -> bool {
        admission == Admission::Last || !self.closed_to_requests.load(Ordering::Acquire)
    }

    pub(crate) fn subscribe(&self) -> broadcast::Receiver<SessionEvent> {
        self.events.subscribe()
    }

    fn current(&self) -> StoredAuthSession {
        match self.session.read() {
            Ok(session) => session.clone(),
            Err(poisoned) => poisoned.into_inner().clone(),
        }
    }

    fn set_tokens(&self, tokens: SessionTokens) {
        match self.session.write() {
            Ok(mut session) => session.set_tokens(tokens),
            Err(poisoned) => poisoned.into_inner().set_tokens(tokens),
        }
    }

    fn recovering(&self) -> MutexGuard<'_, Option<Recovering>> {
        locked(&self.recovering)
    }

    fn unstored(&self) -> MutexGuard<'_, Option<Unstored>> {
        locked(&self.unstored)
    }

    /// What every use of the session goes through first: tokens a failed write
    /// left behind reach the disk, or the caller hears why not.
    pub(crate) async fn store_unstored_tokens(self: Arc<Self>, net: Net) -> Result<(), NetError> {
        if self.unstored().is_none() {
            return Ok(());
        }
        let current = self.tokens().access_token;
        self.recover(net, current, Spending::Allowed)
            .await
            .map(|_| ())
    }

    /// Runs `work` on the session as it ends up. Refreshes under way finish
    /// first, in this process through `recovering` and in others at the flight
    /// lock. That lock stays held, so no flight can start while `work` runs,
    /// which therefore can't take up the lock itself.
    pub(crate) async fn with_last_session<T, Work>(
        self: Arc<Self>,
        net: Net,
        work: impl FnOnce(StoredAuthSession) -> Work,
    ) -> Result<T, NetError>
    where
        Work: Future<Output = T>,
    {
        let running = self.recovering().clone();
        if let Some(mut running) = running {
            // Whatever it came to is in the store, which is read below.
            let _ = running.wait_for(Option::is_some).await;
        }
        self.clone().store_unstored_tokens(net).await?;
        let store = self.store.clone();
        let flight_lock = self.local(move || store.flight_lock_file()).await?;
        let _held = blocking(move || hold_lock(flight_lock)).await?;
        let store = self.store.clone();
        let stored = self.local(move || store.load()).await?;
        let stored = stored.filter(|stored| *stored.session.meta() == self.meta);
        let stored = stored.ok_or(NetError::NotSignedIn)?;
        Ok(work(stored.session).await)
    }

    /// Deals with the server having rejected `rejected_access_token`, or joins
    /// that already going on.
    pub(crate) async fn recover(
        self: Arc<Self>,
        net: Net,
        rejected_access_token: String,
        spending: Spending,
    ) -> Result<Recovery, NetError> {
        let mut outcome = self.join_or_start(net, rejected_access_token, spending);
        let outcome = outcome.wait_for(Option::is_some).await;
        match outcome.as_deref() {
            Ok(Some(outcome)) => outcome.clone(),
            // Only the end of the account drops the task.
            _ => Err(NetError::NotSignedIn),
        }
    }

    fn join_or_start(
        self: &Arc<Self>,
        net: Net,
        rejected_access_token: String,
        spending: Spending,
    ) -> Recovering {
        let mut recovering = self.recovering();
        if let Some(running) = recovering.as_ref().filter(|r| r.has_changed().is_ok()) {
            return running.clone();
        }
        let (outcome, running) = watch::channel(None);
        *recovering = Some(running.clone());
        let session = self.clone();
        self.tasks.spawn(async move {
            let result = session
                .run_recovery(&net, &rejected_access_token, spending)
                .await;
            *session.recovering() = None;
            let _ = outcome.send(Some(result));
        });
        running
    }

    async fn run_recovery(
        &self,
        net: &Net,
        rejected: &str,
        spending: Spending,
    ) -> Result<Recovery, NetError> {
        loop {
            if let Some(recovery) = self.recover_under_lock(net, rejected, spending).await? {
                return Ok(recovery);
            }
        }
    }

    /// `None` when the lock went to someone else before a token was spent.
    async fn recover_under_lock(
        &self,
        net: &Net,
        rejected: &str,
        spending: Spending,
    ) -> Result<Option<Recovery>, NetError> {
        if self.unstored().is_none() && self.tokens().access_token != rejected {
            return Ok(Some(Recovery::Adopted));
        }
        let lease = match self.refreshes {
            true => Some(self.lock.acquire().await?),
            false => None,
        };
        let unstored = self.unstored().take();
        if let Some(unstored) = unstored {
            return self.commit(unstored).await.map(Some);
        }
        if self.adopt_stored_tokens().await? {
            return Ok(Some(Recovery::Adopted));
        }
        if !self.refreshes {
            return Ok(Some(Recovery::LeftToMainApp));
        }
        if spending == Spending::OnlyStoredTokens {
            return Ok(Some(Recovery::NothingNewer));
        }

        let session = self.current();
        let spent = session.tokens().clone();
        let Some(refresh_token) = spent.refresh_token.clone() else {
            return self
                .fall_back_from(spent, RefreshError::NoRefreshToken)
                .await
                .map(Some);
        };

        let store = self.store.clone();
        let flight_lock = self.local(move || store.flight_lock_file()).await?;
        // Not local work: the end of the account can't wait for a request of
        // another process, and waiting does nothing to the files.
        let held = blocking(move || hold_lock(flight_lock)).await?;
        if lease.as_ref().is_some_and(|lease| lease.is_lost()) {
            return Ok(None);
        }
        let store = self.store.clone();
        let (meta, expected) = (self.meta.clone(), spent.clone());
        let started = self
            .local(move || store.begin_refresh(&meta, &expected))
            .await?;
        let flight = match started {
            FlightStart::Started(flight) => flight,
            FlightStart::TokensMoved => {
                self.adopt_stored_tokens().await?;
                return Ok(Some(Recovery::Adopted));
            }
            FlightStart::SignedOut => return Err(NetError::NotSignedIn),
        };
        crash_point!("net.refresh.flight.after");
        match exchange(net, &session, refresh_token).await {
            Ok(tokens) => {
                let unstored = Unstored {
                    tokens,
                    flight,
                    _held: held,
                };
                self.commit(unstored).await.map(Some)
            }
            Err(rejected @ RefreshError::Rejected(_)) => {
                self.fall_back_from(spent, rejected).await.map(Some)
            }
            Err(failed) => Err(failed.into()),
        }
    }

    /// `Ok(true)` when the store held other tokens, which now are the ones in
    /// use. A store without this device means that the session was signed out
    /// here or replaced: spending its tokens could bring nothing good.
    async fn adopt_stored_tokens(&self) -> Result<bool, NetError> {
        let store = self.store.clone();
        let stored = self.local(move || store.load()).await?;
        let Some(stored) = stored.filter(|stored| *stored.session.meta() == self.meta) else {
            return Err(NetError::NotSignedIn);
        };
        if *stored.session.tokens() == self.tokens() {
            return Ok(false);
        }
        self.set_tokens(stored.session.tokens().clone());
        let _ = self.events.send(SessionEvent::TokensChanged);
        Ok(true)
    }

    /// The tokens hit the disk before anyone can use them: a process killed
    /// after that loses nothing, and one killed before never told the server
    /// anything it can't repeat. A failed write leaves them waiting, as a
    /// second refresh with the spent token could end the session.
    async fn commit(&self, unstored: Unstored) -> Result<Recovery, NetError> {
        crash_point!("net.refresh.commit.before");
        let store = self.store.clone();
        let (flight, tokens) = (unstored.flight.clone(), unstored.tokens.clone());
        let stored = self
            .local(move || store.finish_refresh(&flight, tokens))
            .await;
        match stored {
            Ok(FlightEnd::Stored) => {
                crash_point!("net.refresh.commit.after");
                self.set_tokens(unstored.tokens);
                let _ = self.events.send(SessionEvent::TokensChanged);
                Ok(Recovery::Refreshed)
            }
            Ok(FlightEnd::Superseded) => self.after_superseded_flight().await,
            Err(NetError::NotSignedIn) => Err(NetError::NotSignedIn),
            Err(error) => {
                *self.unstored() = Some(unstored);
                Err(error)
            }
        }
    }

    /// The tokens of a session that was signed out or replaced since the
    /// flight began are nothing to go on with, and must not bring it back.
    async fn after_superseded_flight(&self) -> Result<Recovery, NetError> {
        self.adopt_stored_tokens().await?;
        Ok(Recovery::Adopted)
    }

    /// The server turned `spent` down for good, for the reason `rejection`
    /// tells. The last word goes to the store, which may hold others.
    async fn fall_back_from(
        &self,
        spent: SessionTokens,
        rejection: RefreshError,
    ) -> Result<Recovery, NetError> {
        let store = self.store.clone();
        let adoption = self
            .local(move || Ok(store.adopt_other_tokens(&spent)))
            .await?;
        match adoption {
            TokenAdoption::Adopted => {
                crash_point!("net.refresh.fallback.after");
                let store = self.store.clone();
                let stored = self.local(move || store.load()).await?;
                let Some(stored) = stored else {
                    return Err(NetError::NotSignedIn);
                };
                self.set_tokens(stored.session.tokens().clone());
                let _ = self.events.send(SessionEvent::TokensChanged);
                Ok(Recovery::Adopted)
            }
            TokenAdoption::NoOtherTokens => {
                if !self.revoked.swap(true, Ordering::AcqRel) {
                    let _ = self.events.send(SessionEvent::Revoked);
                }
                Err(rejection.into())
            }
            TokenAdoption::StorageFailed => {
                Err(io::Error::other("adopting the other stored tokens failed").into())
            }
        }
    }

    /// All this does to the session's files goes through here, so that the
    /// end of the account waits for it and nothing comes after. A directory
    /// that is gone is an account that is.
    async fn local<T: Send + 'static>(
        &self,
        work: impl FnOnce() -> io::Result<T> + Send + 'static,
    ) -> Result<T, NetError> {
        let done = self.tasks.run_blocking(work).await;
        done.ok_or(NetError::NotSignedIn)?
            .map_err(|error| match error.kind() {
                io::ErrorKind::NotFound => NetError::NotSignedIn,
                _ => error.into(),
            })
    }
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// A file lock blocks on other processes.
async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> io::Result<T> + Send + 'static,
) -> io::Result<T> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(io::Error::other)?
}

/// A server that issues no new refresh token keeps the old one going.
async fn exchange(
    net: &Net,
    session: &StoredAuthSession,
    refresh_token: String,
) -> Result<SessionTokens, RefreshError> {
    let tokens = match session {
        StoredAuthSession::Matrix(_) => matrix_refresh(net, refresh_token.clone()).await?,
        StoredAuthSession::OAuth { client_id, .. } => {
            oauth_refresh(net, client_id, refresh_token.clone()).await?
        }
    };
    Ok(SessionTokens {
        refresh_token: tokens.refresh_token.or(Some(refresh_token)),
        ..tokens
    })
}

async fn matrix_refresh(net: &Net, refresh_token: String) -> Result<SessionTokens, RefreshError> {
    let request = refresh_token::v3::Request::new(refresh_token);
    match net.send_as(request, SendOptions::default(), None).await {
        Ok(response) => Ok(SessionTokens {
            access_token: response.access_token,
            refresh_token: response.refresh_token,
        }),
        Err(NetError::Api(error))
            if matches!(error.error_kind(), Some(ErrorKind::UnknownToken(_))) =>
        {
            Err(RefreshError::Rejected(RefreshRejection::Matrix(error)))
        }
        Err(error) => Err(RefreshError::Failed(Box::new(error))),
    }
}

async fn oauth_refresh(
    net: &Net,
    client_id: &str,
    refresh_token: String,
) -> Result<SessionTokens, RefreshError> {
    match oauth::refresh(net, client_id, refresh_token).await {
        Ok(tokens) => Ok(tokens),
        Err(OAuthError::Refresh(
            error @ OAuthTokenError::Server {
                kind: BasicErrorResponseType::InvalidGrant,
                ..
            },
        )) => Err(RefreshError::Rejected(RefreshRejection::OAuth(error))),
        Err(error) => Err(RefreshError::Failed(Box::new(error.into()))),
    }
}

#[cfg(test)]
#[path = "refresh_tests.rs"]
mod tests;
