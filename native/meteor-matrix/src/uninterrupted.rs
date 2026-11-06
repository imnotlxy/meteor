//! Work that goes on to its end whoever stops waiting for it.
//!
//! A start in the background gets called off by dropping what it awaits, which
//! is fine for a wait but not for upgrading a store on disk: SQLite goes on
//! with a dropped call on a thread of its own, so whoever opens the store next
//! would upgrade it a second time alongside. Taking turns makes that one wait
//! in this process, and [`AccountLease`] keeps out the others.

use std::{fs::File, future::Future, sync::Arc};
use tokio::sync::Mutex;
use tokio::task::JoinError;
use tokio_util::task::TaskTracker;

static TURN: Mutex<()> = Mutex::const_new(());

/// Fails only when the runtime goes down.
pub(crate) async fn uninterrupted<T: Send + 'static>(
    work: impl Future<Output = T> + Send + 'static,
) -> Result<T, JoinError> {
    tokio::spawn(in_turn(work)).await
}

async fn in_turn<T>(work: impl Future<Output = T>) -> T {
    let _turn = TURN.lock().await;
    work.await
}

/// The account's `.lock`, for work on its files that outlives whoever started
/// it: the lock stays taken until that work is over, even if the account is
/// gone by then. The account in turn doesn't end before it is over, so
/// that the files are free once it has.
#[derive(Clone)]
pub struct AccountLease {
    lock: Arc<File>,
    running: TaskTracker,
}

impl AccountLease {
    pub(crate) fn of(lock: Arc<File>, running: TaskTracker) -> Self {
        Self { lock, running }
    }

    /// Fails only when the runtime goes down.
    pub(crate) async fn run<T: Send + 'static>(
        &self,
        work: impl Future<Output = T> + Send + 'static,
    ) -> Result<T, JoinError> {
        let lock = self.lock.clone();
        self.running
            .spawn(async move {
                let _lock = lock;
                in_turn(work).await
            })
            .await
    }
}
