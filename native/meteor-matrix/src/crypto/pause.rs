//! Places where a test can stop the code to line up another process, a
//! cancellation or a task against it, or have a write fail. Outside of tests
//! they are nothing.

#[cfg(not(test))]
pub(crate) async fn at(_point: &'static str) {}

#[cfg(not(test))]
pub(crate) fn fails(_point: &'static str) -> bool {
    false
}

#[cfg(test)]
pub(crate) use armed::{Pause, arm, at, fail_next, fails};

#[cfg(test)]
mod armed {
    use std::{
        collections::{BTreeMap, BTreeSet},
        sync::{Arc, Mutex, PoisonError},
    };
    use tokio::sync::Semaphore;

    static ARMED: Mutex<BTreeMap<&str, Arc<Pause>>> = Mutex::new(BTreeMap::new());
    static FAILING: Mutex<BTreeSet<&str>> = Mutex::new(BTreeSet::new());

    /// Has the next one to pass `point` fail.
    pub(crate) fn fail_next(point: &'static str) {
        FAILING
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(point);
    }

    pub(crate) fn fails(point: &'static str) -> bool {
        FAILING
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(point)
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
    }

    pub(crate) fn arm(point: &'static str) -> Arc<Pause> {
        let pause = Arc::new(Pause {
            arrived: Semaphore::new(0),
            released: Semaphore::new(0),
        });
        ARMED
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(point, pause.clone());
        pause
    }

    pub(crate) async fn at(point: &'static str) {
        let armed = ARMED
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(point);
        if let Some(pause) = armed {
            pause.arrived.add_permits(1);
            let released = pause.released.acquire().await;
            assert!(released.is_ok());
            drop(released);
        }
    }
}
