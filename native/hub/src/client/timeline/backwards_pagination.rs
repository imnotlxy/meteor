//! Serializes backwards pagination of one timeline so concurrent callers (the
//! chat view, message search, the media gallery) wait for each other instead
//! of spinning on a busy flag.

use std::future::Future;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use tokio::sync::Mutex;

#[derive(Default)]
pub(in crate::client) struct BackwardsPagination {
    in_flight: Mutex<()>,
    reached_start: AtomicBool,
    requested_events: AtomicUsize,
}

impl BackwardsPagination {
    pub(in crate::client) fn reached_start(&self) -> bool {
        self.reached_start.load(Ordering::Acquire)
    }

    pub(in crate::client) fn mark_reached_start(&self) {
        self.reached_start.store(true, Ordering::Release);
    }

    /// Events requested by successful paginations so far. Hidden events never
    /// become messages, so this, not the message count, bounds how far back a
    /// search has already looked.
    pub(in crate::client) fn requested_events(&self) -> usize {
        self.requested_events.load(Ordering::Acquire)
    }

    /// Runs one pagination after any in-flight one finishes, so every call
    /// makes progress. Returns `None` if `cancelled` fires while waiting; an
    /// already started SDK request is never dropped midway.
    pub(in crate::client) async fn paginate<E, Fut>(
        &self,
        event_limit: u16,
        cancelled: impl Future<Output = ()>,
        paginate: impl FnOnce(u16) -> Fut,
    ) -> Option<Result<bool, E>>
    where
        Fut: Future<Output = Result<bool, E>>,
    {
        if self.reached_start() {
            return Some(Ok(true));
        }
        let _in_flight = tokio::select! {
            biased;
            () = cancelled => return None,
            guard = self.in_flight.lock() => guard,
        };
        if self.reached_start() {
            return Some(Ok(true));
        }
        let result = paginate(event_limit).await;
        if let Ok(reached_start) = result {
            self.requested_events
                .fetch_add(event_limit as usize, Ordering::AcqRel);
            if reached_start {
                self.reached_start.store(true, Ordering::Release);
            }
        }
        Some(result)
    }
}

#[cfg(test)]
mod tests {
    use super::BackwardsPagination;
    use std::cell::Cell;
    use std::future::pending;
    use std::rc::Rc;
    use tokio::sync::oneshot;

    async fn settle() {
        for _ in 0..16 {
            tokio::task::yield_now().await;
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn concurrent_caller_waits_for_in_flight_pagination_instead_of_returning() {
        let local = tokio::task::LocalSet::new();
        local
            .run_until(async {
                let pagination = Rc::new(BackwardsPagination::default());
                let (release_first, first_released) = oneshot::channel::<()>();
                let first = tokio::task::spawn_local({
                    let pagination = pagination.clone();
                    async move {
                        pagination
                            .paginate(50, pending(), |_| async {
                                let _ = first_released.await;
                                Ok::<_, ()>(false)
                            })
                            .await
                    }
                });
                settle().await;

                let second_ran = Rc::new(Cell::new(false));
                let second = tokio::task::spawn_local({
                    let pagination = pagination.clone();
                    let second_ran = second_ran.clone();
                    async move {
                        pagination
                            .paginate(50, pending(), |_| async move {
                                second_ran.set(true);
                                Ok::<_, ()>(true)
                            })
                            .await
                    }
                });
                settle().await;
                assert!(
                    !second.is_finished(),
                    "second caller must wait for the in-flight pagination"
                );

                let _ = release_first.send(());
                assert!(matches!(first.await, Ok(Some(Ok(false)))));
                assert!(matches!(second.await, Ok(Some(Ok(true)))));
                assert!(second_ran.get());
                assert!(pagination.reached_start());
                assert_eq!(pagination.requested_events(), 100);
            })
            .await;
    }

    #[tokio::test(flavor = "current_thread")]
    async fn waiting_caller_gives_up_when_cancelled() {
        let local = tokio::task::LocalSet::new();
        local
            .run_until(async {
                let pagination = Rc::new(BackwardsPagination::default());
                let (release_first, first_released) = oneshot::channel::<()>();
                let first = tokio::task::spawn_local({
                    let pagination = pagination.clone();
                    async move {
                        pagination
                            .paginate(50, pending(), |_| async {
                                let _ = first_released.await;
                                Ok::<_, ()>(false)
                            })
                            .await
                    }
                });
                settle().await;

                let (cancel, cancelled) = oneshot::channel::<()>();
                let second = tokio::task::spawn_local({
                    let pagination = pagination.clone();
                    async move {
                        pagination
                            .paginate(
                                50,
                                async {
                                    let _ = cancelled.await;
                                },
                                |_| async {
                                    panic!("cancelled caller must not paginate") as Result<bool, ()>
                                },
                            )
                            .await
                    }
                });
                settle().await;
                let _ = cancel.send(());
                assert!(matches!(second.await, Ok(None)));

                let _ = release_first.send(());
                assert!(matches!(first.await, Ok(Some(Ok(false)))));
            })
            .await;
    }
}
