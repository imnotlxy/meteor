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
//! The registry holds at most one account for now. It is the one place that
//! decides which session is current, so supporting several accounts means
//! changing how it is keyed, not hunting down globals.

use matrix_sdk::{Client, authentication::oauth::CsrfToken};
use std::{
    any::Any,
    collections::HashMap,
    marker::PhantomData,
    sync::{
        Arc, LazyLock, Mutex, PoisonError, RwLock,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

/// One session of the main slot, see the module documentation.
pub(crate) struct Session {
    id: u64,
    client: Option<Arc<Client>>,
    locals: Mutex<HashMap<usize, Arc<dyn Any + Send + Sync>>>,
}

impl Session {
    fn new(id: u64, client: Option<Arc<Client>>) -> Self {
        Self {
            id,
            client,
            locals: Mutex::default(),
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

    /// The value of the session in the main slot.
    pub(crate) fn current(&self) -> Arc<T> {
        self.of(&current())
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

/// An OAuth login waiting for the browser to come back. It is not a session
/// yet: the client is only installed once the login completes.
pub(crate) struct PendingOAuthLogin {
    pub(crate) client: Arc<Client>,
    pub(crate) state: CsrfToken,
    pub(crate) cancel: CancellationToken,
}

struct Registry {
    current: Arc<Session>,
    pending_oauth: Option<PendingOAuthLogin>,
}

/// A std lock rather than tokio's: it is only ever held to clone or swap an
/// `Arc`, never across an `.await`, and synchronous FFI reads need it too.
static REGISTRY: LazyLock<RwLock<Registry>> = LazyLock::new(|| {
    RwLock::new(Registry {
        current: Arc::new(Session::new(0, None)),
        pending_oauth: None,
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

/// Starts a new session for `client` (signed out for `None`) and returns the
/// one it ended. Callers serialize switches themselves.
pub(crate) fn replace(client: Option<Arc<Client>>) -> (Arc<Session>, Arc<Session>) {
    let mut registry = REGISTRY.write().unwrap_or_else(PoisonError::into_inner);
    let started = Arc::new(Session::new(registry.current.id + 1, client));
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
    let renumbered = Session {
        id: current.id + 1,
        client: current.client.clone(),
        locals: Mutex::new(locals),
    };
    registry.current = Arc::new(renumbered);
}

pub(crate) fn set_pending_oauth(login: PendingOAuthLogin) {
    REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .pending_oauth = Some(login);
}

pub(crate) fn pending_oauth_client() -> Option<Arc<Client>> {
    REGISTRY
        .read()
        .unwrap_or_else(PoisonError::into_inner)
        .pending_oauth
        .as_ref()
        .map(|login| login.client.clone())
}

pub(crate) fn take_pending_oauth() -> Option<PendingOAuthLogin> {
    REGISTRY
        .write()
        .unwrap_or_else(PoisonError::into_inner)
        .pending_oauth
        .take()
}

#[cfg(test)]
mod tests {
    use super::{Session, SessionLocal};
    use std::sync::atomic::{AtomicU32, Ordering};

    static COUNTER: SessionLocal<AtomicU32> = SessionLocal::new(AtomicU32::default);
    static OTHER: SessionLocal<AtomicU32> = SessionLocal::new(|| AtomicU32::new(10));

    #[test]
    fn each_session_has_its_own_value_of_each_local() {
        let first = Session::new(1, None);
        let second = Session::new(2, None);
        COUNTER.of(&first).fetch_add(1, Ordering::SeqCst);
        COUNTER.of(&first).fetch_add(1, Ordering::SeqCst);
        OTHER.of(&first).fetch_add(5, Ordering::SeqCst);

        assert_eq!(COUNTER.of(&first).load(Ordering::SeqCst), 2);
        assert_eq!(OTHER.of(&first).load(Ordering::SeqCst), 15);
        assert_eq!(COUNTER.of(&second).load(Ordering::SeqCst), 0);
        assert_eq!(OTHER.of(&second).load(Ordering::SeqCst), 10);
    }
}
