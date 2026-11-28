//! Work that goes on to its end whoever stops waiting for it.
//!
//! A start in the background gets called off by dropping what it awaits, which
//! is fine for a wait but not for upgrading a store on disk: SQLite goes on
//! with a dropped call on a thread of its own, so whoever opens the store next
//! would upgrade it a second time alongside. Taking turns makes that one wait
//! in this process, and [`AccountLease`] keeps out the others.

use futures_util::future::BoxFuture;
use std::{fs::File, future::Future, sync::Arc};
use tokio::runtime::Handle;
use tokio::sync::{Mutex, oneshot};
use tokio::task::JoinError;
use tokio_util::{
    sync::{CancellationToken, DropGuard},
    task::TaskTracker,
};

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

    /// For work that opens files and hands them to the caller: it goes on to
    /// its end whoever stops waiting, hearing of that through its token to cut
    /// its waits short, and what it made that nobody took goes to `unclaimed`
    /// to be closed. The account ends only after both, so its files are free
    /// by then. No turn is taken, as `work` may take turns of its own. `None`
    /// only when the runtime goes down.
    pub(crate) async fn run_to_end<T, W, C>(
        &self,
        work: impl FnOnce(CancellationToken) -> W,
        unclaimed: impl Fn(T) -> C + Send + Sync + 'static,
    ) -> Option<T>
    where
        T: Send + 'static,
        W: Future<Output = T> + Send + 'static,
        C: Future<Output = ()> + Send + 'static,
    {
        let called_off = CancellationToken::new();
        let work = work(called_off.clone());
        let unclaimed: Unclaimed<T> = Arc::new(move |made| Box::pin(unclaimed(made)));
        let (hand_over, made) = oneshot::channel();
        let (lock, closing) = (self.lock.clone(), unclaimed.clone());
        self.running.spawn(async move {
            let _lock = lock;
            if let Err(made) = hand_over.send(work.await) {
                closing(made).await;
            }
        });
        let mut claim = Claim {
            made,
            unclaimed,
            lease: self.clone(),
            runtime: Handle::current(),
            _calls_off: called_off.drop_guard(),
        };
        (&mut claim.made).await.ok()
    }
}

type Unclaimed<T> = Arc<dyn Fn(T) -> BoxFuture<'static, ()> + Send + Sync>;

/// The caller's side of [`AccountLease::run_to_end`].
struct Claim<T: Send + 'static> {
    made: oneshot::Receiver<T>,
    unclaimed: Unclaimed<T>,
    lease: AccountLease,
    /// Whatever thread the caller drops this on.
    runtime: Handle,
    _calls_off: DropGuard,
}

impl<T: Send + 'static> Drop for Claim<T> {
    /// Handed over just before the caller stopped waiting, it would otherwise
    /// go with the channel, left to close by itself some time later.
    fn drop(&mut self) {
        self.made.close();
        let Ok(made) = self.made.try_recv() else {
            return;
        };
        let (lock, closing) = (self.lease.lock.clone(), (self.unclaimed)(made));
        let closing = async move {
            let _lock = lock;
            closing.await;
        };
        self.lease.running.spawn_on(closing, &self.runtime);
    }
}

#[cfg(test)]
mod tests {
    use super::AccountLease;
    use futures_util::FutureExt;
    use meteor_net::testing::scratch_dir;
    use std::{fs::File, sync::Arc};
    use tokio::sync::mpsc;
    use tokio_util::task::TaskTracker;

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn what_was_handed_over_to_a_caller_who_stops_waiting_off_the_runtime_gets_closed() {
        let dir = scratch_dir("claim-dropped-off-the-runtime");
        let lock = File::create(dir.join(".lock"));
        let lock = match lock {
            Ok(lock) => Arc::new(lock),
            Err(error) => panic!("creating the lock failed: {error}"),
        };
        let running = TaskTracker::new();
        let lease = AccountLease::of(lock, running.clone());
        let (closed, mut closings) = mpsc::unbounded_channel();
        let mut waiting = Box::pin(async move {
            let unclaimed = move |made: u8| {
                let closed = closed.clone();
                async move {
                    let _ = closed.send(made);
                }
            };
            lease.run_to_end(|_| async { 7 }, unclaimed).await
        });
        assert!((&mut waiting).now_or_never().is_none());
        running.close();
        running.wait().await;

        let dropping = std::thread::spawn(move || drop(waiting));
        assert!(dropping.join().is_ok());
        running.wait().await;

        assert_eq!(closings.try_recv().ok(), Some(7));
    }
}
