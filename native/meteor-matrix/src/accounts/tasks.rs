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
