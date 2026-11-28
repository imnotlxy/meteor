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
//! once the account ended, and the end waits for it once its token went out:
//! servers without a grace for a rotated token, such as continuwuity, turn the
//! token down if it comes again. An answer that is lost all the same, to a
//! process that died or a connection that broke, leaves its flight on record,
//! and the next start spends the token again, which only servers with that
//! grace still take.
//!
//! Those losses are likeliest in the processes the system cuts short, the
//! notification service extension above all, so the main app refreshes ahead
//! of the end of the access token while it runs, see
//! [`crate::TokenExpiry::is_past_half_life`], and leaves them tokens that
//! still work.
//!
//! A token that went out is also why a process that the system may suspend
//! or end hears of it, see [`observe_refreshes_in_air`], and why quitting
//! waits for its answer, see [`land_refreshes_before_quitting`].
//!
//! The session only ends with the server turning down every token there is,
//! as [`SessionEvent::Revoked`]. Everything else leaves it as it is.

use crate::{
    auth::oauth,
    error::{NetError, OAuthError, OAuthTokenError, RefreshError, RefreshRejection},
    retry::SendOptions,
    session::{
        FlightEnd, FlightStart, RefreshFlight, SessionMeta, SessionStore, SessionTokens,
        StoredAuthSession, StoredSession, TokenAdoption, TokenExpiry, hold_lock,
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
        Arc, LazyLock, Mutex, MutexGuard, RwLock,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::sync::{broadcast, watch};
use url::Url;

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

/// Where [`ActiveSession::prepare_flight`] left a recovery.
enum Prepared {
    Done(Recovery),
    LeaseLost,
    Unstored(Unstored),
    NoRefreshToken(SessionTokens),
    Flight {
        exchange: Exchange,
        spent: SessionTokens,
        refresh_token: String,
        flight: RefreshFlight,
        held: File,
        in_air: InAir,
    },
}

/// Where a refresh token goes, found out before it does.
enum Exchange {
    Matrix,
    OAuth {
        client_id: String,
        token_endpoint: Url,
    },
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
        lock: Arc<dyn RefreshLock>,
        tasks: AccountTasks,
    ) -> Self {
        Self {
            meta: stored.session.meta().clone(),
            session: RwLock::new(stored.session),
            store,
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
        let spawned = self.tasks.spawn_unless_ended(async move {
            let result = session
                .run_recovery(&net, &rejected_access_token, spending)
                .await;
            *session.recovering() = None;
            let _ = outcome.send(Some(result));
        });
        if !spawned {
            *recovering = None;
        }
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
    /// The end of the account stops this only until a token goes out: from
    /// then on it waits for the answer to be stored, as servers that rotate
    /// refresh tokens without a grace, such as continuwuity, turn the spent
    /// one down when it comes again.
    async fn recover_under_lock(
        &self,
        net: &Net,
        rejected: &str,
        spending: Spending,
    ) -> Result<Option<Recovery>, NetError> {
        let prepared = self
            .tasks
            .token()
            .run_until_cancelled(self.prepare_flight(net, rejected, spending))
            .await
            .unwrap_or(Err(NetError::NotSignedIn))?;
        let (exchange, spent, refresh_token, flight, held, _in_air) = match prepared {
            Prepared::Done(recovery) => return Ok(Some(recovery)),
            Prepared::LeaseLost => return Ok(None),
            Prepared::Unstored(unstored) => return self.commit(unstored).await.map(Some),
            Prepared::NoRefreshToken(spent) => {
                return self
                    .fall_back_from(spent, RefreshError::NoRefreshToken)
                    .await
                    .map(Some);
            }
            Prepared::Flight {
                exchange,
                spent,
                refresh_token,
                flight,
                held,
                in_air,
            } => (exchange, spent, refresh_token, flight, held, in_air),
        };
        crash_point!("net.refresh.flight.after");
        match exchange.spend(net, refresh_token).await {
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

    /// Everything up to the token going out, which the end of the account may
    /// stop at any await. That includes asking the server where the token
    /// goes, so that only the request that carries it holds up the end.
    async fn prepare_flight(
        &self,
        net: &Net,
        rejected: &str,
        spending: Spending,
    ) -> Result<Prepared, NetError> {
        if self.unstored().is_none() && self.tokens().access_token != rejected {
            return Ok(Prepared::Done(Recovery::Adopted));
        }
        let lease = self.lock.acquire().await?;
        let unstored = self.unstored().take();
        if let Some(unstored) = unstored {
            return Ok(Prepared::Unstored(unstored));
        }
        if self.adopt_stored_tokens().await? {
            return Ok(Prepared::Done(Recovery::Adopted));
        }
        if spending == Spending::OnlyStoredTokens {
            return Ok(Prepared::Done(Recovery::NothingNewer));
        }

        let session = self.current();
        let spent = session.tokens().clone();
        let Some(refresh_token) = spent.refresh_token.clone() else {
            return Ok(Prepared::NoRefreshToken(spent));
        };
        let exchange = Exchange::find(net, &session).await?;

        let store = self.store.clone();
        let flight_lock = self.local(move || store.flight_lock_file()).await?;
        // Not local work: the end of the account can't wait for a request of
        // another process, and waiting does nothing to the files.
        let held = blocking(move || hold_lock(flight_lock)).await?;
        if lease.is_lost() {
            return Ok(Prepared::LeaseLost);
        }
        let in_air = InAir::take_off().await;
        let store = self.store.clone();
        let (meta, expected) = (self.meta.clone(), spent.clone());
        let started = self
            .local(move || store.begin_refresh(&meta, &expected))
            .await?;
        match started {
            FlightStart::Started(flight) => Ok(Prepared::Flight {
                exchange,
                spent,
                refresh_token,
                flight,
                held,
                in_air,
            }),
            FlightStart::TokensMoved => {
                self.adopt_stored_tokens().await?;
                Ok(Prepared::Done(Recovery::Adopted))
            }
            FlightStart::SignedOut => Err(NetError::NotSignedIn),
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
        // Not through `local`, which the end of the account turns away: the
        // task this runs in is one the end waits for.
        let stored = blocking(move || store.finish_refresh(&flight, tokens))
            .await
            .map_err(|error| match error.kind() {
                io::ErrorKind::NotFound => NetError::NotSignedIn,
                _ => error.into(),
            });
        match stored {
            Ok(FlightEnd::Stored) => {
                crash_point!("net.refresh.commit.after");
                self.set_tokens(unstored.tokens);
                let _ = self.events.send(SessionEvent::TokensChanged);
                Ok(Recovery::Refreshed)
            }
            Ok(FlightEnd::Superseded) => self.after_superseded_flight().await,
            Err(NetError::NotSignedIn) => Err(NetError::NotSignedIn),
            // Nobody comes to try the write again once the account ended, and
            // the flight lock would stay held for when it is opened anew. The
            // flight stays on record for that.
            Err(error) if self.tasks.is_ended() => Err(error),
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

/// The refreshes of this process whose token is going out or went out, and
/// whose answer is not stored yet.
struct Flights {
    in_air: usize,
    quitting: bool,
    observer: Option<Box<dyn Fn(bool) + Send + Sync>>,
    /// The flights quitting kept from taking off.
    #[cfg(test)]
    grounded: usize,
}

impl Flights {
    fn tell(&self, in_air: bool) {
        if let Some(observer) = &self.observer {
            observer(in_air);
        }
    }
}

static FLIGHTS: LazyLock<watch::Sender<Flights>> = LazyLock::new(|| {
    watch::Sender::new(Flights {
        in_air: 0,
        quitting: false,
        observer: None,
        #[cfg(test)]
        grounded: 0,
    })
});

/// Tells `observer` `true` when this process starts waiting for the answer
/// to a refresh token, and `false` once it waits for none any more. For a
/// platform that would suspend the process meanwhile, which loses the answer
/// and, with servers that take a refresh token only once, the session. It is
/// called in order with the count locked, so it only passes the news on.
pub fn observe_refreshes_in_air(observer: impl Fn(bool) + Send + Sync + 'static) {
    FLIGHTS.send_modify(|flights| {
        if flights.in_air > 0 {
            observer(true);
        }
        flights.observer = Some(Box::new(observer));
    });
}

/// Returns once the answers to the refresh tokens that went out are stored,
/// and keeps any other token from going out, for a process about to quit.
pub async fn land_refreshes_before_quitting() {
    FLIGHTS.send_modify(|flights| flights.quitting = true);
    let mut flights = FLIGHTS.subscribe();
    // The sender is static.
    let _ = flights.wait_for(|flights| flights.in_air == 0).await;
}

/// One refresh token going out, until its answer is stored or lost.
struct InAir;

impl InAir {
    /// In a process about to quit, this waits for the end of the account or
    /// of the process instead: the token stays where it is, unspent.
    async fn take_off() -> Self {
        let mut took_off = false;
        FLIGHTS.send_modify(|flights| {
            if flights.quitting {
                #[cfg(test)]
                {
                    flights.grounded += 1;
                }
                return;
            }
            took_off = true;
            flights.in_air += 1;
            if flights.in_air == 1 {
                flights.tell(true);
            }
        });
        if !took_off {
            std::future::pending::<()>().await;
        }
        Self
    }
}

#[cfg(test)]
async fn until_grounded(flights: usize) {
    let mut watched = FLIGHTS.subscribe();
    let _ = watched
        .wait_for(|watched| watched.grounded == flights)
        .await;
}

impl Drop for InAir {
    fn drop(&mut self) {
        FLIGHTS.send_modify(|flights| {
            flights.in_air -= 1;
            if flights.in_air == 0 {
                flights.tell(false);
            }
        });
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

impl Exchange {
    async fn find(net: &Net, session: &StoredAuthSession) -> Result<Self, NetError> {
        match session {
            StoredAuthSession::Matrix(_) => {
                net.prepare_path::<refresh_token::v3::Request>().await?;
                Ok(Self::Matrix)
            }
            StoredAuthSession::OAuth { client_id, .. } => Ok(Self::OAuth {
                client_id: client_id.clone(),
                token_endpoint: oauth::token_endpoint(net).await?,
            }),
        }
    }

    /// A server that issues no new refresh token keeps the old one going.
    async fn spend(self, net: &Net, refresh_token: String) -> Result<SessionTokens, RefreshError> {
        let tokens = match self {
            Self::Matrix => matrix_refresh(net, refresh_token.clone()).await?,
            Self::OAuth {
                client_id,
                token_endpoint,
            } => oauth_refresh(net, &client_id, token_endpoint, refresh_token.clone()).await?,
        };
        Ok(SessionTokens {
            refresh_token: tokens.refresh_token.or(Some(refresh_token)),
            ..tokens
        })
    }
}

async fn matrix_refresh(net: &Net, refresh_token: String) -> Result<SessionTokens, RefreshError> {
    let request = refresh_token::v3::Request::new(refresh_token);
    match net.send_as(request, SendOptions::default(), None).await {
        Ok(response) => Ok(SessionTokens {
            access_token: response.access_token,
            refresh_token: response.refresh_token,
            access_token_expiry: response.expires_in_ms.map(TokenExpiry::starting_now),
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
    token_endpoint: Url,
    refresh_token: String,
) -> Result<SessionTokens, RefreshError> {
    match oauth::refresh(net, client_id, token_endpoint, refresh_token).await {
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
