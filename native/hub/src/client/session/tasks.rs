//! The background tasks of one session. Ending the session cancels them all
//! and waits until every one has finished, so none of them can still act on
//! the ended account (restart its sync, write its state) once the next one
//! starts.

use crate::client::session::registry::inheriting_session;
use std::future::Future;
use tokio_util::{sync::CancellationToken, task::TaskTracker};

#[derive(Clone, Default)]
pub(in crate::client) struct SessionTasks {
    cancel: CancellationToken,
    tracker: TaskTracker,
}

impl SessionTasks {
    pub(in crate::client) fn new() -> Self {
        Self::default()
    }

    /// Runs `task` until it finishes or the session ends, whichever is first;
    /// an ending session drops it at its next await, so a request in flight
    /// cannot hold up the end of the session.
    pub(in crate::client) fn spawn(&self, task: impl Future<Output = ()> + Send + 'static) {
        let cancel = self.cancel.clone();
        let task = inheriting_session(task);
        self.tracker.spawn(async move {
            // Unlike `run_until_cancelled`, which polls the task first, a task
            // spawned once the session has ended must not take a single step.
            tokio::select! {
                biased;
                () = cancel.cancelled() => {}
                () = task => {}
            }
        });
    }

    /// For a task that has to wind down by itself once [`Self::token`] is
    /// cancelled, and is waited for until it has.
    pub(in crate::client) fn spawn_winding_down(
        &self,
        task: impl Future<Output = ()> + Send + 'static,
    ) {
        self.tracker.spawn(inheriting_session(task));
    }

    pub(in crate::client) fn token(&self) -> &CancellationToken {
        &self.cancel
    }

    pub(in crate::client) fn is_ended(&self) -> bool {
        self.cancel.is_cancelled()
    }

    /// Ends the session and returns once every task spawned for it, including
    /// those spawned while it was ending, has finished.
    pub(in crate::client) async fn end(&self) {
        self.cancel.cancel();
        self.tracker.close();
        self.tracker.wait().await;
    }

    #[cfg(test)]
    pub(in crate::client) fn running_tasks(&self) -> usize {
        self.tracker.len()
    }
}

#[cfg(test)]
mod tests {
    use super::SessionTasks;
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };

    #[tokio::test]
    async fn ending_waits_for_every_task_and_drops_the_ones_still_waiting() {
        let tasks = SessionTasks::new();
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
        let tasks = SessionTasks::new();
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
