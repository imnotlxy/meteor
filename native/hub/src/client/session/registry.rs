//! The sessions of the main slot and everything each of them owns.
//!
//! A [`Session`] is one occupancy of the main slot: from the login or restore
//! that installs a client until the sign-out or switch that replaces it, or
//! the signed-out stretch between two accounts, which has no client. Every
//! piece of state that belongs to one account (open timelines, caches keyed by
//! room or event id, pending lookups, background bookkeeping) is a
//! [`SessionLocal`]: declared like a `static`, but each session holds its own
//! value, so two accounts can never overwrite each other's entries and all of
//! it goes away with the session that filled it. What stays a plain `static`
//! is process-wide on purpose and says why where it is declared.
//!
//! Several accounts can be signed in, but only one runs at a time: switching
//! accounts ends the running account's session and starts one for the
//! other, the same way a sign-out followed by a sign-in would.

use crate::client::session::layout::AccountDir;
use matrix_sdk::{Client, authentication::oauth::CsrfToken};
use std::{
    any::Any,
    cell::RefCell,
    collections::HashMap,
    future::Future,
    marker::PhantomData,
    sync::{
        Arc, LazyLock, Mutex, PoisonError, RwLock,
        atomic::{AtomicU64, AtomicUsize, Ordering},
    },
};
use tokio::task::AbortHandle;
use tokio_util::{sync::CancellationToken, task::TaskTracker};

/// One session of the main slot, see the module documentation.
pub(crate) struct Session {
    id: u64,
    client: Option<Arc<Client>>,
    account: Option<AccountDir>,
    locals: Mutex<HashMap<usize, Arc<dyn Any + Send + Sync>>>,
    spawned: SpawnedTasks,
}

/// What [`spawn`] started in a session, so that ending it can stop them.
struct SpawnedTasks {
    tracker: TaskTracker,
    /// `None` once the session has ended.
    running: Mutex<Option<Vec<AbortHandle>>>,
}

impl Session {
    /// Another account's session, for checking what it does not share.
    #[cfg(test)]
    pub(in crate::client) fn other_for_tests() -> Arc<Self> {
        Arc::new(Self::new(u64::MAX, None, None))
    }

    fn new(id: u64, client: Option<Arc<Client>>, account: Option<AccountDir>) -> Self {
        Self {
            id,
            client,
            account,
            locals: Mutex::default(),
            spawned: SpawnedTasks {
                tracker: TaskTracker::new(),
                running: Mutex::new(Some(Vec::new())),
            },
        }
    }

    /// Changes with every session, so that work can tell that the session it
    /// was started in has been replaced.
    pub(crate) fn id(&self) -> u64 {
        self.id
    }

    /// `None` while signed out.
    pub(crate) fn client(&self) -> Option<&Arc<Client>> {
        self.client.as_ref()
    }

    /// The directory of the account this session runs, the only way to learn
    /// it: what is on disk says which account the next launch starts, and
    /// says nothing about this one. `None` while signed out.
    pub(in crate::client) fn account_dir(&self) -> Option<&AccountDir> {
        self.account.as_ref()
    }

    /// Stops everything [`spawn`] started in this session, and whatever it
    /// would still start, returning once none of it runs any more.
    pub(in crate::client) async fn end_spawned_tasks(&self) {
        let running = self
            .spawned
            .running
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        for task in running.into_iter().flatten() {
            task.abort();
        }
        self.spawned.tracker.close();
        self.spawned.tracker.wait().await;
    }

    fn keep_spawned_task(&self, task: AbortHandle) {
        let mut running = self
            .spawned
            .running
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        match running.as_mut() {
            Some(running) => {
                running.retain(|task| !task.is_finished());
                running.push(task);
            }
            None => task.abort(),
        }
    }
}

/// State that each [`Session`] holds its own value of, declared as a `static`
/// the way `thread_local!` is: the static is only the key.
pub(crate) struct SessionLocal<T> {
    init: fn() -> T,
    /// Assigned on first use; a counter rather than the static's address so
    /// that no two locals can ever share a key.
    key: AtomicUsize,
    value: PhantomData<fn() -> T>,
}

/// Holds the session's value alive for as long as it is locked, so a lock can
/// be handed out without borrowing from the session.
pub(crate) type SessionGuard<T> = parking_lot::ArcMutexGuard<parking_lot::RawMutex, T>;

static NEXT_LOCAL_KEY: AtomicUsize = AtomicUsize::new(1);

impl<T: Send + Sync + 'static> SessionLocal<T> {
    pub(crate) const fn new(init: fn() -> T) -> Self {
        Self {
            init,
            key: AtomicUsize::new(0),
            value: PhantomData,
        }
    }

    fn key(&self) -> usize {
        let key = self.key.load(Ordering::Acquire);
        if key != 0 {
            return key;
        }
        let fresh = NEXT_LOCAL_KEY.fetch_add(1, Ordering::Relaxed);
        match self
            .key
            .compare_exchange(0, fresh, Ordering::AcqRel, Ordering::Acquire)
        {
            Ok(_) => fresh,
            Err(assigned) => assigned,
        }
    }

    /// The value of the session the running work belongs to, see [`running`].
    pub(crate) fn current(&self) -> Arc<T> {
        self.of(&running())
    }

    /// The value of `session`, created on first use.
    pub(crate) fn of(&self, session: &Session) -> Arc<T> {
        let mut locals = session
            .locals
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let value = locals
            .entry(self.key())
            .or_insert_with(|| Arc::new((self.init)()))
            .clone();
        drop(locals);
        match value.downcast::<T>() {
            Ok(value) => value,
            Err(_) => unreachable!("each key belongs to one SessionLocal and its type"),
        }
    }
}

/// How the browser's way back turns into a session.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum BrowserLoginFlow {
    /// Exchanges an authorization code with the OAuth 2.0 server.
    OAuth,
    /// `m.login.sso`: signs in with the `loginToken` of the redirect.
    LegacySso,
}

/// A login waiting for the browser to come back. It is not a session
/// yet: the client is only installed once the login completes.
pub(crate) struct PendingBrowserLogin {
    /// What a browser redirect answers: a redirect of a login that has been
    /// replaced must leave the one that replaced it alone.
    pub(crate) id: u64,
    pub(crate) flow: BrowserLoginFlow,
    pub(crate) client: Arc<Client>,
    /// The new account's directory, which only holds a session once the
    /// login completes.
    pub(crate) dir: std::path::PathBuf,
    /// The account this login must end up in, if it has to be a certain one.
    pub(crate) expected_user_id: Option<String>,
    pub(crate) state: CsrfToken,
    pub(crate) cancel: CancellationToken,
}

struct Registry {
    current: Arc<Session>,
    pending_login: Option<PendingBrowserLogin>,
    /// The browser login whose token is being exchanged, past
    /// `pending_login`. Giving it up here is what keeps it from being
    /// installed once the exchange ends.
    redeeming_login: Option<u64>,
    /// Ends the loopback server of the last attempt, however far that got.
    callback_server_release: Option<CancellationToken>,
}

/// A std lock rather than tokio's: it is only ever held to clone or swap an
/// `Arc`, never across an `.await`, and synchronous FFI reads need it too.
static REGISTRY: LazyLock<RwLock<Registry>> = LazyLock::new(|| {
    RwLock::new(Registry {
        current: Arc::new(Session::new(0, None, None)),
        pending_login: None,
        redeeming_login: None,
        callback_server_release: None,
    })
});

/// The session in the main slot right now.
pub(crate) fn current() -> Arc<Session> {
    REGISTRY
        .read()
        .unwrap_or_else(PoisonError::into_inner)
        .current
        .clone()
}

/// Runs `post` unless `session` has been replaced. A replacement waits for
/// `post` to return, so once a session is replaced nothing of it comes out of
/// here any more.
pub(crate) fn while_current(session: &Session, post: impl FnOnce()) {
    let registry = REGISTRY.read().unwrap_or_else(PoisonError::into_inner);
    if registry.current.id == session.id {
        post();
    }
}

/// Starts a new session for `client` of the account in `account` (signed out
/// for `None`) and returns the one it ended. Callers serialize switches
/// themselves.
pub(in crate::client) fn replace(
    client: Option<Arc<Client>>,
    account: Option<AccountDir>,
) -> (Arc<Session>, Arc<Session>) {
    let mut registry = REGISTRY.write().unwrap_or_else(PoisonError::into_inner);
    let started = Arc::new(Session::new(registry.current.id + 1, client, account));
    let ended = std::mem::replace(&mut registry.current, started.clone());
    (ended, started)
}

/// Starts a new session that takes over the client and every value of the
/// current one, for tests of work that must notice its session ended before
/// that session's values are torn down.
#[cfg(test)]
pub(crate) fn renumber_for_tests() {
    let mut registry = REGISTRY.write().unwrap_or_else(PoisonError::into_inner);
    let current = &registry.current;
    let locals = current
        .locals
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone();
    let mut renumbered = Session::new(
        current.id + 1,
        current.client.clone(),
        current.account.clone(),
    );
    renumbered.locals = Mutex::new(locals);
    registry.current = Arc::new(renumbered);
}

/// The session a command was issued in. The id outlives the session object
/// in tests, which issue commands in sessions that only exist as a number.
struct Issued {
    id: u64,
    session: Option<Arc<Session>>,
}

tokio::task_local! {
    static ISSUED: RefCell<Issued>;
}

/// Runs `work` as issued in `session`, for what is called from outside it,
/// such as an event handler of its client.
pub(crate) async fn run_in<F: Future>(session: Arc<Session>, work: F) -> F::Output {
    run_issued(session.id, Some(session), work).await
}

/// Runs `command` as issued in session `id`, which is `session` unless only
/// its number is known.
pub(crate) async fn run_issued<F: Future>(
    id: u64,
    session: Option<Arc<Session>>,
    command: F,
) -> F::Output {
    ISSUED
        .scope(RefCell::new(Issued { id, session }), command)
        .await
}

/// Keeps `task`, which runs apart from the work starting it, in that work's
/// session: task locals do not reach a spawned task, which would otherwise
/// read and write whichever session is in the main slot by then.
pub(crate) fn inheriting_session<F: Future>(task: F) -> impl Future<Output = F::Output> {
    let issued = ISSUED
        .try_with(|issued| {
            let issued = issued.borrow();
            Issued {
                id: issued.id,
                session: issued.session.clone(),
            }
        })
        .unwrap_or_else(|_| {
            let session = current();
            Issued {
                id: session.id,
                session: Some(session),
            }
        });
    ISSUED.scope(RefCell::new(issued), task)
}

/// `tokio::spawn` for anything that touches session state, see
/// [`inheriting_session`]. The task ends with its session, see
/// [`Session::end_spawned_tasks`], so nothing that ends a session may run in
/// one.
pub(crate) fn spawn<F>(task: F) -> tokio::task::JoinHandle<F::Output>
where
    F: Future + Send + 'static,
    F::Output: Send + 'static,
{
    let session = running();
    let task = tokio::spawn(
        session
            .spawned
            .tracker
            .track_future(inheriting_session(task)),
    );
    session.keep_spawned_task(task.abort_handle());
    task
}

/// The id of the session the running command was issued in, `None` outside
/// commands.
pub(crate) fn issuing_id() -> Option<u64> {
    ISSUED.try_with(|issued| issued.borrow().id).ok()
}

/// The session the running work belongs to: the one its command was issued
/// in or its task inherited, so that it never reads or writes the state of an
/// account that replaced its own; outside any of those, such as a synchronous
/// read over FFI, the session in the main slot.
pub(crate) fn running() -> Arc<Session> {
    ISSUED
        .try_with(|issued| issued.borrow().session.clone())
        .ok()
        .flatten()
        .unwrap_or_else(current)
}

/// Moves the running command over to `started`: the command that switches
/// the session goes on to work in the new one, e.g. a login that loads the
/// account it just signed in to.
pub(crate) fn reissue_in(started: &Arc<Session>) {
    let _ = ISSUED.try_with(|issued| {
        *issued.borrow_mut() = Issued {
            id: started.id,
            session: Some(started.clone()),
        };
    });
}

pub(crate) fn next_browser_login_id() -> u64 {
    static NEXT_BROWSER_LOGIN_ID: AtomicU64 = AtomicU64::new(1);
    NEXT_BROWSER_LOGIN_ID.fetch_add(1, Ordering::Relaxed)
}

pub(crate) fn set_pending_browser_login(login: PendingBrowserLogin) {
    REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .pending_login = Some(login);
}

pub(crate) fn replace_callback_server_release(release: CancellationToken) {
    let replaced = REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .callback_server_release
        .replace(release);
    if let Some(replaced) = replaced {
        replaced.cancel();
    }
}

pub(crate) fn set_redeeming_browser_login(id: u64) {
    REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .redeeming_login = Some(id);
}

/// Whether login `id` still was the one being exchanged.
pub(crate) fn take_redeeming_browser_login(id: u64) -> bool {
    REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .redeeming_login
        .take_if(|redeeming| *redeeming == id)
        .is_some()
}

pub(crate) fn forget_redeeming_browser_login() {
    REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .redeeming_login = None;
}

#[cfg(test)]
pub(crate) fn pending_browser_login_id() -> Option<u64> {
    REGISTRY
        .read()
        .unwrap_or_else(PoisonError::into_inner)
        .pending_login
        .as_ref()
        .map(|login| login.id)
}

pub(crate) fn take_any_pending_browser_login() -> Option<PendingBrowserLogin> {
    REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .pending_login
        .take()
}

/// Takes the pending login only if it still is login `id`.
pub(crate) fn take_pending_browser_login(id: u64) -> Option<PendingBrowserLogin> {
    REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .pending_login
        .take_if(|login| login.id == id)
}

#[cfg(test)]
mod tests {
    use super::{Session, SessionLocal, current, replace, run_in, running, spawn, while_current};
    use std::sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    };
    use tokio::sync::oneshot;

    static COUNTER: SessionLocal<AtomicU32> = SessionLocal::new(AtomicU32::default);
    static OTHER: SessionLocal<AtomicU32> = SessionLocal::new(|| AtomicU32::new(10));

    #[test]
    fn each_session_has_its_own_value_of_each_local() {
        let first = Session::new(1, None, None);
        let second = Session::new(2, None, None);
        COUNTER.of(&first).fetch_add(1, Ordering::SeqCst);
        COUNTER.of(&first).fetch_add(1, Ordering::SeqCst);
        OTHER.of(&first).fetch_add(5, Ordering::SeqCst);

        assert_eq!(COUNTER.of(&first).load(Ordering::SeqCst), 2);
        assert_eq!(OTHER.of(&first).load(Ordering::SeqCst), 15);
        assert_eq!(COUNTER.of(&second).load(Ordering::SeqCst), 0);
        assert_eq!(OTHER.of(&second).load(Ordering::SeqCst), 10);
    }

    #[tokio::test]
    async fn a_spawned_task_stays_in_the_session_of_the_command_that_started_it() {
        let issued_in = current();
        let (replaced, was_replaced) = oneshot::channel::<()>();
        let mut task = None;
        run_in(issued_in.clone(), async {
            task = Some(spawn(async move {
                let _ = was_replaced.await;
                running()
            }));
        })
        .await;

        replace(None, None);
        let _ = replaced.send(());

        let ran_in = match task {
            Some(task) => task.await.ok(),
            None => None,
        };
        assert!(ran_in.is_some_and(|session| Arc::ptr_eq(&session, &issued_in)));
    }

    #[tokio::test]
    async fn ending_a_session_stops_what_it_spawned_and_what_it_would_still_spawn() {
        let session = Arc::new(Session::new(u64::MAX, None, None));
        let mut waiting = None;
        run_in(session.clone(), async {
            waiting = Some(spawn(std::future::pending::<()>()));
        })
        .await;

        session.end_spawned_tasks().await;
        let mut late = None;
        run_in(session.clone(), async {
            late = Some(spawn(async {}));
        })
        .await;

        for task in [waiting, late].into_iter().flatten() {
            assert!(task.await.is_err_and(|error| error.is_cancelled()));
        }
    }

    #[test]
    fn nothing_of_a_replaced_session_passes_its_outlet() {
        let replaced = current();
        let mut posted = 0;
        while_current(&replaced, || posted += 1);
        replace(None, None);
        while_current(&replaced, || posted += 1);
        assert_eq!(posted, 1);
    }
}
