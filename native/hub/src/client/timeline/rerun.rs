//! Running a task one at a time without dropping the requests made meanwhile.

use std::{future::Future, sync::Mutex};

#[derive(Clone, Copy, Default, PartialEq, Eq)]
enum State {
    #[default]
    Idle,
    Running,
    RerunRequested,
}

/// Runs a task one request at a time. A request made while it runs is not
/// dropped: the task runs once more after the current run, which then sees
/// whatever changed since it started. Requests made during the same run
/// share that rerun, so a burst costs at most one more run.
#[derive(Default)]
pub(super) struct RerunGate {
    state: Mutex<State>,
}

impl RerunGate {
    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Returns once no run is left, the ones requested meanwhile included.
    #[cfg(test)]
    pub(super) async fn wait_until_idle(&self) {
        while *self.lock() != State::Idle {
            tokio::task::yield_now().await;
        }
    }

    /// Runs `task`, or, if it is running already, has it run again and
    /// returns at once.
    pub(super) async fn run<Fut: Future<Output = ()>>(&self, mut task: impl FnMut() -> Fut) {
        {
            let mut state = self.lock();
            if *state != State::Idle {
                *state = State::RerunRequested;
                return;
            }
            *state = State::Running;
        }
        let idle_when_dropped = IdleWhenDropped(self);
        loop {
            task().await;
            let mut state = self.lock();
            if *state != State::RerunRequested {
                // Under the same lock as the check, so no request slips in
                // between.
                *state = State::Idle;
                drop(state);
                std::mem::forget(idle_when_dropped);
                return;
            }
            *state = State::Running;
        }
    }
}

/// Frees the gate if the run is cancelled midway, so later requests run
/// again.
struct IdleWhenDropped<'a>(&'a RerunGate);

impl Drop for IdleWhenDropped<'_> {
    fn drop(&mut self) {
        *self.0.lock() = State::Idle;
    }
}

#[cfg(test)]
mod tests {
    use super::RerunGate;
    use std::{cell::Cell, rc::Rc};
    use tokio::sync::Notify;

    async fn settle() {
        for _ in 0..16 {
            tokio::task::yield_now().await;
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn requests_made_while_running_run_the_task_once_more() {
        let local = tokio::task::LocalSet::new();
        local
            .run_until(async {
                let gate = Rc::new(RerunGate::default());
                let runs = Rc::new(Cell::new(0));
                let release = Rc::new(Notify::new());
                let task = {
                    let runs = runs.clone();
                    let release = release.clone();
                    move || {
                        let runs = runs.clone();
                        let release = release.clone();
                        async move {
                            runs.set(runs.get() + 1);
                            release.notified().await;
                        }
                    }
                };
                let first = tokio::task::spawn_local({
                    let gate = gate.clone();
                    let task = task.clone();
                    async move { gate.run(task).await }
                });
                settle().await;
                assert_eq!(runs.get(), 1);

                gate.run(task.clone()).await;
                gate.run(task.clone()).await;
                assert_eq!(runs.get(), 1, "a request ran alongside the running task");

                release.notify_one();
                settle().await;
                assert_eq!(runs.get(), 2, "the requests made meanwhile were dropped");
                release.notify_one();
                if let Err(error) = first.await {
                    panic!("the first run failed: {error:?}");
                }
                assert_eq!(
                    runs.get(),
                    2,
                    "one rerun covers every request made meanwhile"
                );

                let after = tokio::task::spawn_local({
                    let gate = gate.clone();
                    async move { gate.run(task).await }
                });
                settle().await;
                assert_eq!(runs.get(), 3, "the gate stayed busy");
                release.notify_one();
                if let Err(error) = after.await {
                    panic!("the later run failed: {error:?}");
                }
            })
            .await;
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_cancelled_run_frees_the_gate() {
        let gate = RerunGate::default();
        let runs = Cell::new(0);
        let cancelled = gate.run(|| async {
            runs.set(runs.get() + 1);
            std::future::pending::<()>().await;
        });
        tokio::select! {
            biased;
            () = cancelled => panic!("the pending run finished"),
            () = settle() => {}
        }
        gate.run(|| async { runs.set(runs.get() + 1) }).await;
        assert_eq!(runs.get(), 2);
    }
}
