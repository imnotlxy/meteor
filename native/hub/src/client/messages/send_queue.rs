//! Resumes room send queues that the SDK pauses after a failed request.
//!
//! The SDK disables a room's send queue after any failed send. A recoverable
//! failure keeps the request queued, so resuming the queue after a short,
//! bounded backoff retries it without waiting for sync to fail and recover
//! first. Unrecoverable failures wedge the request and wait for the user.

use super::spoilers::{
    may_show_local_echoes, media_uri_of_content, on_send_queue_update, queued_media_spoilers,
    reconcile_pending_media_spoilers,
};
use crate::client::rooms::left_elsewhere::LeftElsewhereChecks;
use crate::client::session::registry::SessionLocal;
use crate::client::session::tasks::SessionTasks;
use matrix_sdk::{
    Client, Room,
    ruma::{OwnedRoomId, OwnedTransactionId, RoomId, api::error::ErrorKind},
    send_queue::{LocalEchoContent, RoomSendQueueUpdate, SendQueueRoomError, SendQueueUpdate},
};
use std::{collections::HashMap, sync::Arc};
use tokio::{
    sync::{broadcast::error::RecvError, watch},
    time::{Duration, Instant},
};

const RESUME_BASE_DELAY: Duration = Duration::from_secs(2);
const RESUME_MAX_DELAY: Duration = Duration::from_secs(30);

/// Signalled whenever a send queue is paused or resumed, so open timelines
/// re-derive which local echoes are waiting rather than being sent.
static PAUSE_CHANGES: SessionLocal<watch::Sender<()>> =
    SessionLocal::new(|| watch::Sender::new(()));

pub(in crate::client) fn subscribe_to_send_queue_pause_changes() -> watch::Receiver<()> {
    PAUSE_CHANGES.current().subscribe()
}

fn notify_send_queue_pause_changed() {
    PAUSE_CHANGES.current().send_replace(());
}

/// Local echoes in a paused room are not being sent, only waiting.
pub(in crate::client) fn is_send_queue_paused(room: &Room) -> bool {
    !(room.client().send_queue().is_enabled() && room.send_queue().is_enabled())
}

pub(in crate::client) fn resume_room_send_queue(room: &Room) {
    room.send_queue().set_enabled(true);
    notify_send_queue_pause_changed();
}

pub(in crate::client) async fn resume_all_send_queues(client: &Client) {
    client.send_queue().set_enabled(true).await;
    notify_send_queue_pause_changed();
}

/// Doubles from [`RESUME_BASE_DELAY`] with each consecutive failure in a room.
pub(in crate::client) fn resume_delay(previous_failures: u32) -> Duration {
    RESUME_BASE_DELAY
        .saturating_mul(1u32.checked_shl(previous_failures).unwrap_or(u32::MAX))
        .min(RESUME_MAX_DELAY)
}

/// Per-room resume deadlines and consecutive failure counts.
#[derive(Default)]
struct ResumeSchedule {
    failures: HashMap<OwnedRoomId, u32>,
    resume_at: HashMap<OwnedRoomId, Instant>,
    /// Set when errors were dropped and the affected rooms are unknown.
    resume_all_at: Option<Instant>,
}

impl ResumeSchedule {
    fn on_recoverable_error(&mut self, room_id: OwnedRoomId, now: Instant) -> Duration {
        let failures = self.failures.entry(room_id.clone()).or_default();
        let delay = resume_delay(*failures);
        *failures = failures.saturating_add(1);
        self.resume_at.insert(room_id, now + delay);
        delay
    }

    /// A wedged request waits for the user; resuming the queue on a timer
    /// would send later messages past it.
    fn on_unrecoverable_error(&mut self, room_id: &RoomId) {
        self.resume_at.remove(room_id);
    }

    fn on_missed_errors(&mut self, now: Instant) {
        self.resume_all_at = Some(now + RESUME_MAX_DELAY);
    }

    fn on_sent(&mut self, room_id: &RoomId) {
        self.failures.remove(room_id);
    }

    fn next_resume_at(&self) -> Option<Instant> {
        self.resume_at
            .values()
            .copied()
            .chain(self.resume_all_at)
            .min()
    }

    fn take_all_due(&mut self, now: Instant) -> bool {
        self.resume_all_at.take_if(|at| *at <= now).is_some()
    }

    fn take_due_rooms(&mut self, now: Instant) -> Vec<OwnedRoomId> {
        let due: Vec<OwnedRoomId> = self
            .resume_at
            .iter()
            .filter(|(_, at)| **at <= now)
            .map(|(room_id, _)| room_id.clone())
            .collect();
        for room_id in &due {
            self.resume_at.remove(room_id);
        }
        due
    }
}

/// Runs for the lifetime of the logged-in session.
/// Runs for `session`, the session `client` was installed in.
pub(in crate::client) fn spawn_send_queue_resumer(
    client: Arc<Client>,
    session: u64,
    left_elsewhere: LeftElsewhereChecks,
    tasks: &SessionTasks,
) {
    let send_queue = client.send_queue();
    send_queue.enable_upload_progress(true);
    let mut errors = send_queue.subscribe_errors();
    let mut updates = send_queue.subscribe();
    tasks.spawn(async move {
        let mut schedule = ResumeSchedule::default();
        loop {
            let next_resume_at = schedule.next_resume_at();
            let resume_due = async move {
                match next_resume_at {
                    Some(at) => tokio::time::sleep_until(at).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                () = resume_due => {
                    let now = Instant::now();
                    if schedule.take_all_due(now) {
                        client.send_queue().set_enabled(true).await;
                    }
                    for room_id in schedule.take_due_rooms(now) {
                        if let Some(room) = client.get_room(&room_id) {
                            room.send_queue().set_enabled(true);
                        }
                    }
                    notify_send_queue_pause_changed();
                }
                error = errors.recv() => {
                    match error {
                        Ok(SendQueueRoomError { room_id, is_recoverable: true, .. }) => {
                            schedule.on_recoverable_error(room_id, Instant::now());
                        }
                        Ok(SendQueueRoomError { room_id, error, is_recoverable: false }) => {
                            schedule.on_unrecoverable_error(&room_id);
                            if error.client_api_error_kind() == Some(&ErrorKind::Forbidden) {
                                left_elsewhere.request();
                            }
                        }
                        Err(RecvError::Lagged(_)) => schedule.on_missed_errors(Instant::now()),
                        Err(RecvError::Closed) => break,
                    }
                    notify_send_queue_pause_changed();
                }
                update = updates.recv() => match update {
                    Ok(SendQueueUpdate { room_id, update }) => {
                        on_send_queue_update(session, &room_id, &update, may_show_local_echoes);
                        if matches!(update, RoomSendQueueUpdate::SentEvent { .. }) {
                            schedule.on_sent(&room_id);
                        }
                    }
                    // A missed `SentEvent` only keeps the backoff longer.
                    Err(RecvError::Lagged(_)) => reconcile_media_spoilers(&client, session).await,
                    Err(RecvError::Closed) => break,
                },
            }
        }
    });
}

/// Asks the send queues of the rooms with spoilers of events known to be
/// queued which of those are still queued.
async fn reconcile_media_spoilers(client: &Client, session: u64) {
    for (room_id, sampled) in queued_media_spoilers(session) {
        let Some(room) = client.get_room(&room_id) else {
            continue;
        };
        let Ok((local_echoes, _)) = room.send_queue().subscribe().await else {
            continue;
        };
        let still_queued: HashMap<String, OwnedTransactionId> = local_echoes
            .into_iter()
            .filter_map(|echo| match echo.content {
                LocalEchoContent::Event {
                    serialized_event, ..
                } => Some((
                    media_uri_of_content(serialized_event.raw().0)?,
                    echo.transaction_id,
                )),
                _ => None,
            })
            .collect();
        reconcile_pending_media_spoilers(&room_id, &sampled, &still_queued, may_show_local_echoes);
    }
}

#[cfg(test)]
mod tests {
    use super::{RESUME_MAX_DELAY, ResumeSchedule, resume_delay};
    use matrix_sdk::ruma::owned_room_id;
    use tokio::time::{Duration, Instant};

    #[test]
    fn resume_delay_doubles_from_two_seconds_up_to_thirty() {
        let delays: Vec<u64> = (0..7).map(|n| resume_delay(n).as_secs()).collect();
        assert_eq!(delays, [2, 4, 8, 16, 30, 30, 30]);
        assert_eq!(resume_delay(u32::MAX), RESUME_MAX_DELAY);
    }

    #[test]
    fn consecutive_failures_back_off_and_a_sent_event_resets_them() {
        let mut schedule = ResumeSchedule::default();
        let room_id = owned_room_id!("!a:localhost");
        let now = Instant::now();
        let delays: Vec<u64> = (0..6)
            .map(|_| {
                schedule
                    .on_recoverable_error(room_id.clone(), now)
                    .as_secs()
            })
            .collect();
        assert_eq!(delays, [2, 4, 8, 16, 30, 30]);

        schedule.on_sent(&room_id);
        assert_eq!(
            schedule.on_recoverable_error(room_id, now),
            Duration::from_secs(2)
        );
    }

    #[test]
    fn rooms_back_off_independently() {
        let mut schedule = ResumeSchedule::default();
        let now = Instant::now();
        schedule.on_recoverable_error(owned_room_id!("!a:localhost"), now);
        schedule.on_recoverable_error(owned_room_id!("!a:localhost"), now);
        assert_eq!(
            schedule.on_recoverable_error(owned_room_id!("!b:localhost"), now),
            Duration::from_secs(2)
        );
        assert_eq!(
            schedule.next_resume_at(),
            Some(now + Duration::from_secs(2))
        );
    }

    #[test]
    fn only_due_rooms_are_resumed() {
        let mut schedule = ResumeSchedule::default();
        let now = Instant::now();
        schedule.on_recoverable_error(owned_room_id!("!a:localhost"), now);
        schedule.on_recoverable_error(owned_room_id!("!b:localhost"), now);
        schedule.on_recoverable_error(owned_room_id!("!b:localhost"), now);

        assert!(
            schedule
                .take_due_rooms(now + Duration::from_secs(1))
                .is_empty()
        );
        assert_eq!(
            schedule.take_due_rooms(now + Duration::from_secs(2)),
            [owned_room_id!("!a:localhost")]
        );
        assert_eq!(
            schedule.next_resume_at(),
            Some(now + Duration::from_secs(4))
        );
        assert_eq!(
            schedule.take_due_rooms(now + Duration::from_secs(4)),
            [owned_room_id!("!b:localhost")]
        );
        assert_eq!(schedule.next_resume_at(), None);
    }

    #[test]
    fn a_wedged_request_cancels_the_pending_resume() {
        let mut schedule = ResumeSchedule::default();
        let room_id = owned_room_id!("!a:localhost");
        let now = Instant::now();
        schedule.on_recoverable_error(room_id.clone(), now);
        schedule.on_unrecoverable_error(&room_id);
        assert_eq!(schedule.next_resume_at(), None);
        assert!(schedule.take_due_rooms(now + RESUME_MAX_DELAY).is_empty());
    }

    #[test]
    fn missed_errors_resume_every_room_after_the_longest_delay() {
        let mut schedule = ResumeSchedule::default();
        let now = Instant::now();
        schedule.on_missed_errors(now);
        assert_eq!(schedule.next_resume_at(), Some(now + RESUME_MAX_DELAY));
        assert!(!schedule.take_all_due(now));
        assert!(schedule.take_all_due(now + RESUME_MAX_DELAY));
        assert_eq!(schedule.next_resume_at(), None);
    }
}
