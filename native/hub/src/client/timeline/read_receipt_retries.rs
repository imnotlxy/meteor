//! Resending read receipts that failed, so a room read while offline does not
//! keep its unread badge after the user has left it.
//!
//! Rooms whose latest receipt failed are retried by one worker per session,
//! woken as sync responses arrive. It runs one retry at a time; a request made
//! while one runs is kept and served by one more run afterwards.

use crate::client::session::registry::Session;
use crate::client::session::registry::{SessionGuard, SessionLocal};
use crate::client::session::tasks::SessionTasks;
use crate::client::{
    rooms::list::mark_room_as_read,
    session::lifecycle::{check_issuing_session, run_in_session},
    timeline::read_markers::{clear_read_progress, forget_read_progress, resend_read_progress},
};
use matrix_sdk::ruma::RoomId;
use std::{
    collections::HashMap,
    future::Future,
    sync::atomic::{AtomicBool, Ordering},
};
use tokio::{
    sync::Notify,
    time::{Duration, Instant, sleep_until},
};
use tokio_util::sync::CancellationToken;

static FAILED_READ_RECEIPTS: SessionLocal<parking_lot::Mutex<HashMap<String, FailedReads>>> =
    SessionLocal::new(|| parking_lot::Mutex::new(HashMap::new()));
static READ_RECEIPT_RETRIES: SessionLocal<RetryRequests> =
    SessionLocal::new(RetryRequests::default);

/// Sync responses arrive every few seconds while anything happens; retrying
/// on each would send the same failing requests that often.
const READ_RECEIPT_RETRY_INTERVAL: Duration = Duration::from_secs(30);

/// What failed to reach the server for a room.
#[derive(Clone, Copy, Default)]
struct FailedReads {
    /// [`mark_room_as_read`].
    whole_room: bool,
    /// What [`resend_read_progress`] sends.
    progress: bool,
}

fn failed() -> SessionGuard<HashMap<String, FailedReads>> {
    FAILED_READ_RECEIPTS.current().lock_arc()
}

/// Remembers the room for a retry unless `still_joined` tells it was left,
/// or the session the request was sent in ended. Both are asked under the
/// lock that forgetting left rooms and ended sessions takes, which runs once
/// the room is known to be left and once the session was replaced, so a
/// request that fails after either cannot bring the room back.
pub(in crate::client) fn remember_failed_read_receipt(
    room_id: &str,
    still_joined: impl FnOnce() -> bool,
) {
    remember(room_id, still_joined, |reads| reads.whole_room = true);
}

pub(in crate::client) fn forget_failed_read_receipt(room_id: &str) {
    forget(room_id, |reads| reads.whole_room = false);
}

/// Like [`remember_failed_read_receipt`], for the read progress the room
/// still has to send, see [`resend_read_progress`].
pub(in crate::client) fn remember_failed_read_progress(
    room_id: &str,
    still_joined: impl FnOnce() -> bool,
) {
    remember(room_id, still_joined, |reads| reads.progress = true);
}

pub(in crate::client) fn forget_failed_read_progress(room_id: &str) {
    forget(room_id, |reads| reads.progress = false);
}

fn remember(
    room_id: &str,
    still_joined: impl FnOnce() -> bool,
    mark: impl FnOnce(&mut FailedReads),
) {
    let mut failed = failed();
    if check_issuing_session().is_err() || !still_joined() {
        return;
    }
    mark(failed.entry(room_id.to_owned()).or_default());
}

fn forget(room_id: &str, unmark: impl FnOnce(&mut FailedReads)) {
    let mut failed = failed();
    if let Some(reads) = failed.get_mut(room_id) {
        unmark(reads);
        if !reads.whole_room && !reads.progress {
            failed.remove(room_id);
        }
    }
}

/// Rooms the user left need no receipt, and one sent there would only fail
/// again.
pub(in crate::client) fn forget_failed_read_receipts_of_left_rooms<'a>(
    room_ids: impl Iterator<Item = &'a RoomId>,
) {
    let mut failed = failed();
    for room_id in room_ids {
        failed.remove(room_id.as_str());
        forget_read_progress(room_id.as_str());
    }
}

/// Runs once the session has been replaced, see
/// [`remember_failed_read_receipt`].
pub(in crate::client) fn clear_failed_read_receipts(ended: &Session) {
    FAILED_READ_RECEIPTS.of(ended).lock().clear();
    clear_read_progress(ended);
}

#[cfg(test)]
pub(in crate::client) fn has_failed_read_progress(room_id: &str) -> bool {
    failed().get(room_id).is_some_and(|reads| reads.progress)
}

fn failed_read_receipts() -> Vec<(String, FailedReads)> {
    failed()
        .iter()
        .map(|(room_id, reads)| (room_id.clone(), *reads))
        .collect()
}

/// Asks the worker to resend failed read receipts, at most every
/// [`READ_RECEIPT_RETRY_INTERVAL`] unless sync just recovered from a failure.
pub(in crate::client) fn retry_failed_read_receipts(sync_recovered: bool) {
    READ_RECEIPT_RETRIES.current().request(sync_recovered);
}

/// Runs until `cancel` fires, i.e. for the lifetime of `session`, in which
/// it sends the retries.
pub(in crate::client) fn spawn_read_receipt_retry_worker(session: u64, tasks: &SessionTasks) {
    let read_receipt_retries = READ_RECEIPT_RETRIES.current();
    let cancel = tasks.token().clone();
    tasks.spawn(async move {
        read_receipt_retries
            .serve(
                cancel,
                READ_RECEIPT_RETRY_INTERVAL,
                || async { failed_read_receipts() },
                move |room_ids| {
                    run_in_session(session, async move {
                        // A room that fails again is remembered for the next retry.
                        for (room_id, reads) in room_ids {
                            if reads.progress {
                                let _ = resend_read_progress(&room_id).await;
                            }
                            if reads.whole_room {
                                let _ = mark_room_as_read(&room_id).await;
                            }
                        }
                    })
                },
            )
            .await;
    });
}

#[derive(Default)]
struct RetryRequests {
    requested: Notify,
    sync_recovered: AtomicBool,
}

impl RetryRequests {
    fn request(&self, sync_recovered: bool) {
        if sync_recovered {
            self.sync_recovered.store(true, Ordering::SeqCst);
        }
        // Stores a permit while a retry runs, so the request is served by the
        // next run instead of starting a second one alongside.
        self.requested.notify_one();
    }

    /// Serves each request once at most `interval` after the previous retry
    /// started, or at once if sync recovered meanwhile; requests coming in
    /// before then share that one retry.
    async fn serve<Room, Pending, PendingFuture, Retry, RetryFuture>(
        &self,
        cancel: CancellationToken,
        interval: Duration,
        mut pending: Pending,
        mut retry: Retry,
    ) where
        Pending: FnMut() -> PendingFuture,
        PendingFuture: Future<Output = Vec<Room>>,
        Retry: FnMut(Vec<Room>) -> RetryFuture,
        RetryFuture: Future<Output = ()>,
    {
        let mut last_retry: Option<Instant> = None;
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = self.requested.notified() => {}
            }
            while let Some(allowed_at) = last_retry.map(|at| at + interval)
                && !self.sync_recovered.load(Ordering::SeqCst)
                && Instant::now() < allowed_at
            {
                tokio::select! {
                    _ = cancel.cancelled() => return,
                    () = sleep_until(allowed_at) => {}
                    // Sync may have recovered, which may not wait.
                    _ = self.requested.notified() => {}
                }
            }
            self.sync_recovered.store(false, Ordering::SeqCst);
            let room_ids = pending().await;
            if room_ids.is_empty() {
                continue;
            }
            last_retry = Some(Instant::now());
            tokio::select! {
                _ = cancel.cancelled() => break,
                () = retry(room_ids) => {}
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{
        RetryRequests, failed, forget_failed_read_receipts_of_left_rooms,
        remember_failed_read_receipt,
    };
    use crate::client::session::lifecycle::{
        current_session, replace_session_for_tests, run_in_session,
    };
    use matrix_sdk::{
        ruma::owned_room_id,
        sync::{LeftRoomUpdate, RoomUpdates},
    };
    use std::sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    };
    use tokio::{
        sync::Semaphore,
        time::{Duration, Instant, timeout},
    };
    use tokio_util::sync::CancellationToken;

    #[test]
    fn leaving_a_room_forgets_its_failed_read_receipt() {
        remember_failed_read_receipt("!left:localhost", || true);
        remember_failed_read_receipt("!stayed:localhost", || true);
        let mut updates = RoomUpdates::default();
        updates
            .left
            .insert(owned_room_id!("!left:localhost"), LeftRoomUpdate::default());

        forget_failed_read_receipts_of_left_rooms(updates.left.keys().map(AsRef::as_ref));

        let failed = failed();
        assert!(!failed.contains_key("!left:localhost"));
        assert!(failed.contains_key("!stayed:localhost"));
    }

    /// The order of a receipt request that was still waiting when sync
    /// processed the leave, and failed afterwards.
    #[test]
    fn a_receipt_failing_after_the_room_was_left_is_not_remembered() {
        let mut updates = RoomUpdates::default();
        updates
            .left
            .insert(owned_room_id!("!gone:localhost"), LeftRoomUpdate::default());
        forget_failed_read_receipts_of_left_rooms(updates.left.keys().map(AsRef::as_ref));

        remember_failed_read_receipt("!gone:localhost", || false);

        assert!(!failed().contains_key("!gone:localhost"));
    }

    #[tokio::test]
    async fn a_receipt_failing_after_its_session_ended_is_not_remembered() {
        let ended = current_session();
        replace_session_for_tests();

        run_in_session(ended, async {
            remember_failed_read_receipt("!ended:localhost", || true);
        })
        .await;

        assert!(!failed().contains_key("!ended:localhost"));
    }

    /// The retry under test blocks until the test lets it finish, recording
    /// how many run at once.
    struct BlockingRetry {
        release: Semaphore,
        running: AtomicUsize,
        most_at_once: AtomicUsize,
        started: AtomicUsize,
    }

    #[tokio::test]
    async fn retries_requested_while_one_runs_wait_and_share_one_rerun() -> Result<(), String> {
        let requests = Arc::new(RetryRequests::default());
        let retry = Arc::new(BlockingRetry {
            release: Semaphore::new(0),
            running: AtomicUsize::new(0),
            most_at_once: AtomicUsize::new(0),
            started: AtomicUsize::new(0),
        });
        let cancel = CancellationToken::new();
        let served = Arc::new(Mutex::new(Vec::new()));
        let worker = tokio::spawn({
            let requests = requests.clone();
            let retry = retry.clone();
            let cancel = cancel.clone();
            let served = served.clone();
            async move {
                requests
                    .serve(
                        cancel,
                        Duration::ZERO,
                        || async { vec!["!room:localhost".to_owned()] },
                        |room_ids| {
                            let retry = retry.clone();
                            let served = served.clone();
                            async move {
                                retry.started.fetch_add(1, Ordering::SeqCst);
                                let running = retry.running.fetch_add(1, Ordering::SeqCst) + 1;
                                retry.most_at_once.fetch_max(running, Ordering::SeqCst);
                                if let Ok(permit) = retry.release.acquire().await {
                                    permit.forget();
                                }
                                retry.running.fetch_sub(1, Ordering::SeqCst);
                                if let Ok(mut served) = served.lock() {
                                    served.push(room_ids);
                                }
                            }
                        },
                    )
                    .await;
            }
        });

        requests.request(false);
        wait_until(|| retry.started.load(Ordering::SeqCst) == 1).await?;
        for _ in 0..5 {
            requests.request(true);
            requests.request(false);
        }
        tokio::task::yield_now().await;
        assert_eq!(retry.started.load(Ordering::SeqCst), 1);

        retry.release.add_permits(1);
        wait_until(|| retry.started.load(Ordering::SeqCst) == 2).await?;
        retry.release.add_permits(1);
        wait_until(|| retry.running.load(Ordering::SeqCst) == 0).await?;
        tokio::task::yield_now().await;

        assert_eq!(retry.started.load(Ordering::SeqCst), 2);
        assert_eq!(retry.most_at_once.load(Ordering::SeqCst), 1);
        cancel.cancel();
        worker.await.map_err(|error| error.to_string())?;
        Ok(())
    }

    #[tokio::test]
    async fn requests_within_the_interval_wait_unless_sync_recovered() -> Result<(), String> {
        let requests = Arc::new(RetryRequests::default());
        let started = Arc::new(AtomicUsize::new(0));
        let cancel = CancellationToken::new();
        let worker = tokio::spawn({
            let requests = requests.clone();
            let started = started.clone();
            let cancel = cancel.clone();
            async move {
                requests
                    .serve(
                        cancel,
                        Duration::from_secs(3600),
                        || async { vec!["!room:localhost".to_owned()] },
                        |_| {
                            started.fetch_add(1, Ordering::SeqCst);
                            async {}
                        },
                    )
                    .await;
            }
        });

        requests.request(false);
        wait_until(|| started.load(Ordering::SeqCst) == 1).await?;
        requests.request(false);
        for _ in 0..10 {
            tokio::task::yield_now().await;
        }
        assert_eq!(started.load(Ordering::SeqCst), 1);
        requests.request(true);
        wait_until(|| started.load(Ordering::SeqCst) == 2).await?;

        cancel.cancel();
        worker.await.map_err(|error| error.to_string())?;
        Ok(())
    }

    /// Requests that come in within the interval after a retry must not be
    /// dropped: they are served once the interval is over.
    #[tokio::test(start_paused = true)]
    async fn a_request_within_the_interval_is_served_once_it_is_over() -> Result<(), String> {
        let interval = Duration::from_secs(30);
        let requests = Arc::new(RetryRequests::default());
        let (started, mut starts) = tokio::sync::mpsc::unbounded_channel();
        let cancel = CancellationToken::new();
        let worker = tokio::spawn({
            let requests = requests.clone();
            let cancel = cancel.clone();
            async move {
                requests
                    .serve(
                        cancel,
                        interval,
                        || async { vec!["!room:localhost".to_owned()] },
                        |_| {
                            let _ = started.send(Instant::now());
                            async {}
                        },
                    )
                    .await;
            }
        });

        requests.request(false);
        let first = starts.recv().await.ok_or("worker stopped")?;
        tokio::time::advance(Duration::from_secs(1)).await;
        requests.request(false);
        // Virtual time: runs ahead as soon as nothing is left to do.
        let second = timeout(interval * 2, starts.recv())
            .await
            .map_err(|_| "the request was dropped")?
            .ok_or("worker stopped")?;

        assert_eq!(second - first, interval);
        cancel.cancel();
        worker.await.map_err(|error| error.to_string())?;
        assert!(starts.recv().await.is_none());
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn sync_recovering_ends_the_wait_for_the_interval() -> Result<(), String> {
        let interval = Duration::from_secs(30);
        let requests = Arc::new(RetryRequests::default());
        let (started, mut starts) = tokio::sync::mpsc::unbounded_channel();
        let cancel = CancellationToken::new();
        let worker = tokio::spawn({
            let requests = requests.clone();
            let cancel = cancel.clone();
            async move {
                requests
                    .serve(
                        cancel,
                        interval,
                        || async { vec!["!room:localhost".to_owned()] },
                        |_| {
                            let _ = started.send(Instant::now());
                            async {}
                        },
                    )
                    .await;
            }
        });

        requests.request(false);
        let first = starts.recv().await.ok_or("worker stopped")?;
        tokio::time::advance(Duration::from_secs(1)).await;
        requests.request(false);
        // Lets the worker start waiting for the interval.
        tokio::task::yield_now().await;
        requests.request(true);
        let second = starts.recv().await.ok_or("worker stopped")?;

        assert_eq!(second - first, Duration::from_secs(1));
        cancel.cancel();
        worker.await.map_err(|error| error.to_string())?;
        Ok(())
    }

    async fn wait_until(condition: impl Fn() -> bool) -> Result<(), String> {
        timeout(Duration::from_secs(5), async {
            while !condition() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .map_err(|_| "condition not reached".to_owned())
    }
}
