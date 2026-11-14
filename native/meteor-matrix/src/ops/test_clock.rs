//! The time as a test says it is, for what waits until a time of day: the
//! test is told until when each wait goes, and ends it by moving the time
//! on. Without a test stopping the time, it is the system's. The time is the
//! test's own, kept in its scope.

use crate::testing::scope;
use ruma::MilliSecondsSinceUnixEpoch;
use std::sync::{Mutex, PoisonError};
use tokio::sync::{mpsc, watch};

type Waits = mpsc::UnboundedSender<MilliSecondsSinceUnixEpoch>;

struct Clock {
    time: watch::Sender<Option<MilliSecondsSinceUnixEpoch>>,
    waits: Mutex<Option<Waits>>,
}

impl Default for Clock {
    fn default() -> Self {
        Self {
            time: watch::Sender::new(None),
            waits: Mutex::new(None),
        }
    }
}

pub(crate) fn now() -> Option<MilliSecondsSinceUnixEpoch> {
    *scope::part::<Clock>().time.borrow()
}

/// Stops the time at `at`. Returns until when each wait from now on goes.
pub(crate) fn stop_at(
    at: MilliSecondsSinceUnixEpoch,
) -> mpsc::UnboundedReceiver<MilliSecondsSinceUnixEpoch> {
    let clock = scope::part::<Clock>();
    let (sender, waits) = mpsc::unbounded_channel();
    *clock.waits.lock().unwrap_or_else(PoisonError::into_inner) = Some(sender);
    clock.time.send_replace(Some(at));
    waits
}

pub(crate) fn move_to(at: MilliSecondsSinceUnixEpoch) {
    scope::part::<Clock>().time.send_replace(Some(at));
}

/// Waits until the time a test stopped is moved to `at`. `false` at once
/// if none stopped it.
pub(crate) async fn waited_until(at: MilliSecondsSinceUnixEpoch) -> bool {
    let clock = scope::part::<Clock>();
    let mut time = clock.time.subscribe();
    if time.borrow().is_none() {
        return false;
    }
    if let Some(waits) = &*clock.waits.lock().unwrap_or_else(PoisonError::into_inner) {
        // A test that stopped listening only moves the time.
        let _ = waits.send(at);
    }
    // `clock` keeps the sender.
    let _ = time.wait_for(|now| now.is_some_and(|now| now >= at)).await;
    true
}
