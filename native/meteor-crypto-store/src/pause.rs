//! Where a test stops a write right before its transaction, to have another
//! store change the file first. Outside of tests it is nothing.

#[cfg(not(test))]
pub(crate) async fn before_write() {}

#[cfg(test)]
pub(crate) use armed::{arm, before_write};

#[cfg(test)]
mod armed {
    use std::{cell::RefCell, sync::Arc};
    use tokio::sync::Semaphore;

    // Per thread, so a test stops only its own writes: those of a test on a
    // runtime of one thread run on the thread of the test.
    thread_local! {
        static ARMED: RefCell<Option<Arc<Pause>>> = const { RefCell::new(None) };
    }

    /// Stops the next write of the thread.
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
        ARMED.set(Some(pause.clone()));
        pause
    }

    pub(crate) async fn before_write() {
        let armed = ARMED.take();
        if let Some(pause) = armed {
            pause.arrived.add_permits(1);
            let released = pause.released.acquire().await;
            assert!(released.is_ok());
        }
    }
}
