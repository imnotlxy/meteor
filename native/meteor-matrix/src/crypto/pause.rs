//! Places where a test can stop the crypto code to line up another process or
//! a cancellation against it. Outside of tests they are nothing.

#[cfg(not(test))]
pub(super) async fn at(_point: &'static str) {}

#[cfg(test)]
pub(super) use armed::{arm, at};

#[cfg(test)]
mod armed {
    use std::{
        collections::BTreeMap,
        sync::{Arc, Mutex, PoisonError},
    };
    use tokio::sync::Semaphore;

    static ARMED: Mutex<BTreeMap<&str, Arc<Pause>>> = Mutex::new(BTreeMap::new());

    /// Stops the next one to pass a point.
    pub(in super::super) struct Pause {
        arrived: Semaphore,
        released: Semaphore,
    }

    impl Pause {
        pub(in super::super) async fn until_arrived(&self) {
            let arrived = self.arrived.acquire().await;
            assert!(arrived.is_ok());
            drop(arrived);
        }

        pub(in super::super) fn release(&self) {
            self.released.add_permits(1);
        }
    }

    pub(in super::super) fn arm(point: &'static str) -> Arc<Pause> {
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

    pub(in super::super) async fn at(point: &'static str) {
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
