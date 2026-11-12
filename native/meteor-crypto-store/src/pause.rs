//! Where a test stops a write right before its transaction, to have another
//! store change the file first. Outside of tests it is nothing.

#[cfg(not(test))]
pub(crate) async fn before_write() {}

#[cfg(test)]
pub(crate) use armed::{arm, before_write};

#[cfg(test)]
mod armed {
    use std::sync::{Arc, Mutex, PoisonError};
    use tokio::sync::Semaphore;

    static ARMED: Mutex<Option<Arc<Pause>>> = Mutex::new(None);

    /// Stops the next write of the process.
    pub(crate) struct Pause {
        arrived: Semaphore,
        released: Semaphore,
    }

    impl Pause {
        pub(crate) async fn until_arrived(&self) {
            let arrived = self.arrived.acquire().await;
            assert!(arrived.is_ok());
        }

        pub(crate) fn release(&self) {
            self.released.add_permits(1);
        }
    }

    pub(crate) fn arm() -> Arc<Pause> {
        let pause = Arc::new(Pause {
            arrived: Semaphore::new(0),
            released: Semaphore::new(0),
        });
        *ARMED.lock().unwrap_or_else(PoisonError::into_inner) = Some(pause.clone());
        pause
    }

    pub(crate) async fn before_write() {
        let armed = ARMED.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(pause) = armed {
            pause.arrived.add_permits(1);
            let released = pause.released.acquire().await;
            assert!(released.is_ok());
        }
    }
}
