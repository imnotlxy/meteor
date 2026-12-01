//! A session bus of a test's own, and peers on it that do as the test says:
//! a notification server, a notification portal and a UnifiedPush
//! distributor. No test shares its bus with another.

mod bus;
mod distributor;
mod portal;
mod server;

pub use bus::TestBus;
pub use distributor::FakeDistributor;
pub use portal::{FakePortal, PortalNotification};
pub use server::{FakeServer, ImageData, Logged, Received};

use std::sync::{Mutex, MutexGuard, PoisonError};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use zbus::Connection;

/// What a fake holds a call back with until the test lets it go.
pub type Gate = CancellationToken;

/// Holds attempts to connect back, as on a slow bus: [`Self::reached`] ends
/// once one is held, and [`Self::release`] lets it and every later one
/// through until [`Self::arm`] holds the next one again.
#[derive(Clone, Debug, Default)]
pub struct ConnectGate {
    gates: std::sync::Arc<Mutex<(Gate, Gate)>>,
}

impl ConnectGate {
    pub fn new() -> Self {
        Self::default()
    }

    fn gates(&self) -> (Gate, Gate) {
        self.gates
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    pub(crate) async fn pass(&self) {
        let (reached, released) = self.gates();
        reached.cancel();
        released.cancelled().await;
    }

    pub async fn reached(&self) {
        self.gates().0.cancelled().await;
    }

    pub fn release(&self) {
        self.gates().1.cancel();
    }

    pub fn arm(&self) {
        *self.gates.lock().unwrap_or_else(PoisonError::into_inner) = (Gate::new(), Gate::new());
    }
}

/// State a test waits on: every change wakes whoever waits for one.
pub(crate) struct Watched<T> {
    state: Mutex<T>,
    changes: watch::Sender<u64>,
}

impl<T> Watched<T> {
    pub(crate) fn new(state: T) -> Self {
        Self {
            state: Mutex::new(state),
            changes: watch::Sender::new(0),
        }
    }

    pub(crate) fn read(&self) -> MutexGuard<'_, T> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn change<R>(&self, change: impl FnOnce(&mut T) -> R) -> R {
        let result = change(&mut self.read());
        self.changes.send_modify(|version| *version += 1);
        result
    }

    /// What `found` makes of the state once it makes something of it.
    pub(crate) async fn until<R>(&self, found: impl Fn(&T) -> Option<R>) -> R {
        let mut changes = self.changes.subscribe();
        loop {
            if let Some(result) = found(&self.read()) {
                return result;
            }
            if changes.changed().await.is_err() {
                panic!("the fake is gone");
            }
        }
    }
}

/// Returns once the bus has taken in everything `connection` sent before,
/// signals included: it answers in the order it was asked.
pub(crate) async fn round_trip(connection: &Connection) {
    if let Err(error) = crate::wire::bus_id(connection).await {
        panic!("the test bus is gone: {error}");
    }
}
