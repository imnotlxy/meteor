//! The time as a test says it is, for what waits until a time of day: the
//! test is told until when each wait goes, and ends it by moving the time
//! on. Without a test stopping the time, it is the system's.

use ruma::MilliSecondsSinceUnixEpoch;
use std::sync::{LazyLock, Mutex, PoisonError};
use tokio::sync::{mpsc, watch};

type Waits = mpsc::UnboundedSender<MilliSecondsSinceUnixEpoch>;

static TIME: LazyLock<watch::Sender<Option<MilliSecondsSinceUnixEpoch>>> =
    LazyLock::new(|| watch::Sender::new(None));
static WAITS: Mutex<Option<Waits>> = Mutex::new(None);

pub(crate) fn now() -> Option<MilliSecondsSinceUnixEpoch> {
    *TIME.borrow()
}

/// Stops the time at `at`. Returns until when each wait from now on goes.
pub(crate) fn stop_at(
    at: MilliSecondsSinceUnixEpoch,
) -> mpsc::UnboundedReceiver<MilliSecondsSinceUnixEpoch> {
    let (sender, waits) = mpsc::unbounded_channel();
    *WAITS.lock().unwrap_or_else(PoisonError::into_inner) = Some(sender);
    TIME.send_replace(Some(at));
    waits
}

pub(crate) fn move_to(at: MilliSecondsSinceUnixEpoch) {
    TIME.send_replace(Some(at));
}

/// Waits until the time a test stopped is moved to `at`. `false` at once
/// if none stopped it.
pub(crate) async fn waited_until(at: MilliSecondsSinceUnixEpoch) -> bool {
    let mut time = TIME.subscribe();
    if time.borrow().is_none() {
        return false;
    }
    if let Some(waits) = &*WAITS.lock().unwrap_or_else(PoisonError::into_inner) {
        // A test that stopped listening only moves the time.
        let _ = waits.send(at);
    }
    // The sender is a static.
    let _ = time.wait_for(|now| now.is_some_and(|now| now >= at)).await;
    true
}
