//! Places where a test can stop the code to line up another process, a
//! cancellation or a task against it, or have a write fail. Outside of tests
//! they are nothing.

#[cfg(not(test))]
pub(crate) async fn at(_point: &'static str) {}

/// [`at`] for one of several that pass `point`, the one that `of` names.
#[cfg(not(test))]
pub(crate) async fn at_of(_point: &'static str, _of: impl FnOnce() -> String) {}

/// [`at`] for work on a blocking thread.
#[cfg(not(test))]
pub(crate) fn at_while_blocking(_point: &'static str) {}

#[cfg(test)]
pub(crate) fn at_while_blocking(point: &'static str) {
    // What is tried without a runtime has no one to stop it.
    if let Ok(runtime) = tokio::runtime::Handle::try_current() {
        runtime.block_on(at(point));
    }
}

#[cfg(not(test))]
pub(crate) fn fails(_point: &'static str) -> bool {
    false
}

/// [`fails`] for one of several that pass `point`, the one that `of` names.
#[cfg(not(test))]
pub(crate) fn fails_of(_point: &'static str, _of: impl FnOnce() -> String) -> bool {
    false
}

#[cfg(test)]
pub(crate) use armed::{Pause, arm, arm_of, at, at_of, fail_next, fail_next_of, fails, fails_of};

#[cfg(test)]
mod armed {
    use crate::testing::scope;
    use std::{
        collections::{BTreeMap, BTreeSet},
        sync::{Arc, Mutex, PoisonError},
    };
    use tokio::sync::Semaphore;

    /// The points of the test's scope, so a test only stops its own code.
    #[derive(Default)]
    struct Armed {
        armed: Mutex<BTreeMap<&'static str, Arc<Pause>>>,
        armed_of: Mutex<BTreeMap<(&'static str, String), Arc<Pause>>>,
        failing: Mutex<BTreeSet<&'static str>>,
        failing_of: Mutex<BTreeSet<(&'static str, String)>>,
    }

    /// Has the next one to pass `point` fail.
    pub(crate) fn fail_next(point: &'static str) {
        scope::part::<Armed>()
            .failing
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(point);
    }

    pub(crate) fn fails(point: &'static str) -> bool {
        scope::part::<Armed>()
            .failing
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(point)
    }

    /// Has the next of those that `of` names to pass `point` fail.
    pub(crate) fn fail_next_of(point: &'static str, of: String) {
        scope::part::<Armed>()
            .failing_of
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert((point, of));
    }

    pub(crate) fn fails_of(point: &'static str, of: impl FnOnce() -> String) -> bool {
        scope::part::<Armed>()
            .failing_of
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&(point, of()))
    }

    /// Stops the next one to pass a point.
    pub(crate) struct Pause {
        arrived: Semaphore,
        released: Semaphore,
    }

    impl Pause {
        pub(crate) async fn until_arrived(&self) {
            let arrived = self.arrived.acquire().await;
            assert!(arrived.is_ok());
            drop(arrived);
        }

        pub(crate) fn release(&self) {
            self.released.add_permits(1);
        }

        /// Whether something passed the point, which a pause released ahead
        /// lets through without stopping.
        pub(crate) fn has_arrived(&self) -> bool {
            self.arrived.available_permits() > 0
        }
    }

    pub(crate) fn arm(point: &'static str) -> Arc<Pause> {
        let pause = Arc::new(Pause {
            arrived: Semaphore::new(0),
            released: Semaphore::new(0),
        });
        scope::part::<Armed>()
            .armed
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(point, pause.clone());
        pause
    }

    /// Stops the next of those that `of` names to pass a point of
    /// [`at_of`].
    pub(crate) fn arm_of(point: &'static str, of: String) -> Arc<Pause> {
        let pause = Arc::new(Pause {
            arrived: Semaphore::new(0),
            released: Semaphore::new(0),
        });
        scope::part::<Armed>()
            .armed_of
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert((point, of), pause.clone());
        pause
    }

    pub(crate) async fn at_of(point: &'static str, of: impl FnOnce() -> String) {
        let armed = scope::part::<Armed>()
            .armed_of
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&(point, of()));
        stopped(armed).await;
    }

    pub(crate) async fn at(point: &'static str) {
        let armed = scope::part::<Armed>()
            .armed
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(point);
        stopped(armed).await;
    }

    async fn stopped(armed: Option<Arc<Pause>>) {
        if let Some(pause) = armed {
            pause.arrived.add_permits(1);
            let released = pause.released.acquire().await;
            assert!(released.is_ok());
            drop(released);
        }
    }
}
