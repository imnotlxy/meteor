//! The background tasks of one account. Ending the account cancels them all
//! and waits until every one has finished, so none of them can still act on
//! it (restart its sync, write its state) afterwards.

use std::future::Future;
use tokio_util::{sync::CancellationToken, task::TaskTracker};

#[derive(Clone, Default)]
pub struct AccountTasks {
    cancel: CancellationToken,
    tracker: TaskTracker,
}

impl AccountTasks {
    pub fn new() -> Self {
        Self::default()
    }

    /// Runs `task` until it finishes or the account ends, whichever is first;
    /// an ending account drops it at its next await, so a request in flight
    /// cannot hold up the end of the account. Nothing that ends the account
    /// may run in one: it would wait for itself.
    pub fn spawn(&self, task: impl Future<Output = ()> + Send + 'static) {
        let cancel = self.cancel.clone();
        self.tracker.spawn(async move {
            // Unlike `run_until_cancelled`, which polls the task first, a task
            // spawned once the account has ended must not take a single step.
            tokio::select! {
                biased;
                () = cancel.cancelled() => {}
                () = task => {}
            }
        });
    }

    /// For a task that has to wind down by itself once [`Self::token`] is
    /// cancelled, and is waited for until it has.
    pub fn spawn_winding_down(&self, task: impl Future<Output = ()> + Send + 'static) {
        self.tracker.spawn(task);
    }

    /// Spawns `task` unless the account has ended, and returns whether it
    /// did. Like [`Self::spawn_winding_down`], the end of the account waits
    /// for it, so it has to watch [`Self::token`] itself wherever it must not
    /// hold that up.
    pub fn spawn_unless_ended(&self, task: impl Future<Output = ()> + Send + 'static) -> bool {
        // In this order, as in `run_blocking`.
        let admitted = self.tracker.token();
        if self.is_ended() {
            return false;
        }
        tokio::spawn(async move {
            let _admitted = admitted;
            task.await;
        });
        true
    }

    /// Runs `work` on a blocking thread, unless the account has ended, which
    /// gives `None`. Unlike a task, blocking work cannot be dropped halfway, so
    /// the end of the account waits for it even if the caller gave up.
    pub async fn run_blocking<T: Send + 'static>(
        &self,
        work: impl FnOnce() -> T + Send + 'static,
    ) -> Option<T> {
        // In this order: work that sees the account not ended yet has already
        // made itself known to the wait in `end`.
        let admitted = self.tracker.token();
        if self.is_ended() {
            return None;
        }
        tokio::task::spawn_blocking(move || {
            let _admitted = admitted;
            work()
        })
        .await
        .ok()
    }

    pub fn token(&self) -> &CancellationToken {
        &self.cancel
    }

    pub fn is_ended(&self) -> bool {
        self.cancel.is_cancelled()
    }

    /// Ends the account's tasks and returns once every one of them, including
    /// those spawned while it was ending, has finished.
    pub async fn end(&self) {
        self.cancel.cancel();
        self.tracker.close();
        self.tracker.wait().await;
    }

    pub fn running_tasks(&self) -> usize {
        self.tracker.len()
    }
}

#[cfg(test)]
mod tests {
    use super::AccountTasks;
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };

    #[tokio::test]
    async fn ending_waits_for_every_task_and_drops_the_ones_still_waiting() {
        let tasks = AccountTasks::new();
        tasks.spawn(std::future::pending());
        let wound_down = Arc::new(AtomicBool::new(false));
        tasks.spawn_winding_down({
            let token = tasks.token().clone();
            let wound_down = wound_down.clone();
            async move {
                token.cancelled().await;
                tokio::task::yield_now().await;
                wound_down.store(true, Ordering::SeqCst);
            }
        });
        tasks.end().await;
        assert_eq!(tasks.running_tasks(), 0);
        assert!(wound_down.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn the_end_waits_for_blocking_work_even_if_its_caller_gave_up() {
        let tasks = AccountTasks::new();
        let (entered, work_entered) = std::sync::mpsc::channel();
        let (release, released) = std::sync::mpsc::channel::<()>();
        let finished = Arc::new(AtomicBool::new(false));
        let caller = tokio::spawn({
            let tasks = tasks.clone();
            let finished = finished.clone();
            async move {
                tasks
                    .run_blocking(move || {
                        let _ = entered.send(());
                        let _ = released.recv();
                        finished.store(true, Ordering::SeqCst);
                    })
                    .await
            }
        });
        assert!(
            tokio::task::spawn_blocking(move || work_entered.recv().is_ok())
                .await
                .is_ok_and(|entered| entered)
        );
        caller.abort();
        let _ = caller.await;

        let mut end = Box::pin(tasks.end());
        let ended_early = tokio::select! {
            biased;
            () = end.as_mut() => true,
            () = std::future::ready(()) => false,
        };
        assert!(!ended_early);

        assert!(release.send(()).is_ok());
        end.await;
        assert!(finished.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn blocking_work_is_turned_away_once_the_account_ended() {
        let tasks = AccountTasks::new();
        tasks.end().await;
        assert_eq!(tasks.run_blocking(|| 1).await, None);
    }

    #[tokio::test]
    async fn a_task_that_winds_down_by_itself_is_not_spawned_once_the_account_ended() {
        let tasks = AccountTasks::new();
        tasks.end().await;
        assert!(!tasks.spawn_unless_ended(async {}));
        assert_eq!(tasks.running_tasks(), 0);
    }

    #[tokio::test]
    async fn a_task_spawned_after_the_end_never_runs() {
        let tasks = AccountTasks::new();
        tasks.end().await;
        let ran = Arc::new(AtomicBool::new(false));
        tasks.spawn({
            let ran = ran.clone();
            async move { ran.store(true, Ordering::SeqCst) }
        });
        tasks.end().await;
        assert!(!ran.load(Ordering::SeqCst));
    }
}
