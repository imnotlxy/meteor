//! Room timeline lifecycle, subscriptions, incremental diffs, decryption, and pagination.

pub(super) mod backwards_pagination;
pub(super) mod date_jumps;
mod decryption;
mod diffs;
pub(super) mod handled_events;
pub(super) mod highlights;
mod index_search;
mod pagination;
pub(super) mod projection;
pub(super) mod queries;
pub(super) mod read_markers;
pub(super) mod read_receipt_retries;
mod reconnect;
#[cfg(test)]
mod reconnect_tests;
mod refilter;
mod registry;
mod reply_details;
#[cfg(test)]
mod reply_details_tests;
mod rerun;
mod retention;
pub(super) mod room_events;
pub(super) mod server_search;
mod shown;
pub mod snapshot;
pub(super) mod threads;
mod tracking;
pub(super) mod unknown_msgtypes;
pub(super) mod unread_mentions;

pub use decryption::retry_room_decryption;
pub use pagination::{load_next_room_messages, load_previous_room_messages};
pub use registry::{close_timeline, open_focused_timeline, open_room_timeline};
pub use reply_details::fetch_reply_details;
pub(super) use shown::ShownMessages;

pub(super) use decryption::spawn_active_timeline_decryption_retry;
#[cfg(test)]
pub(super) use decryption::wait_for_decryption_retries_for_tests;
pub(super) use pagination::paginate_backwards_once;
pub(super) use refilter::refilter_open_timelines;
pub(super) use registry::{
    cached_last_message, cached_latest_event_id, clear_room_timelines, ensure_room_timeline,
    ensure_timeline, open_focused_event_ids, remove_room_timeline,
};
#[cfg(test)]
pub(super) use tracking::track_live_timeline_for_test;

use self::reconnect::CarriedHistory;
use super::{
    messages::pinned, rooms::knock_requests, timeline::backwards_pagination::BackwardsPagination,
    timeline::handled_events::HandledEvents,
};
use crate::error::{HubError, HubResult};
use matrix_sdk::ruma::OwnedEventId;
use matrix_sdk_ui::timeline::{
    Timeline, TimelineEventFocusThreadMode, TimelineFocus, TimelineUniqueId,
};
use std::sync::{Arc, atomic::AtomicBool};
use tokio::{
    sync::{Mutex, RwLock, mpsc, oneshot},
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;

const THREAD_KEY_SEPARATOR: &str = "|thread|";
const FOCUS_KEY_SEPARATOR: &str = "|focus|";
/// Events loaded on each side of a focused event. Element X uses the same
/// amount; it fills a screen in both directions with a single `/context`.
const FOCUSED_TIMELINE_CONTEXT_EVENTS: u16 = 20;

/// Selects a room's main timeline or the timeline of one of its threads,
/// either following the live end or, with `focused_event_id`, loaded around
/// that event.
#[derive(Clone, Copy)]
pub struct TimelineTarget<'a> {
    pub room_id: &'a str,
    pub thread_root_event_id: Option<&'a str>,
    /// Focused timelines are fetched with `/context`, a single request no
    /// matter how old the event is, and paginate in both directions. They
    /// don't receive sync updates, so Dart switches back to the live timeline
    /// once it has paginated forwards to the end.
    pub focused_event_id: Option<&'a str>,
}

impl<'a> TimelineTarget<'a> {
    pub fn room(room_id: &'a str) -> Self {
        Self {
            room_id,
            thread_root_event_id: None,
            focused_event_id: None,
        }
    }

    pub fn thread(room_id: &'a str, thread_root_event_id: &'a str) -> Self {
        Self {
            room_id,
            thread_root_event_id: Some(thread_root_event_id),
            focused_event_id: None,
        }
    }

    fn is_live_main(&self) -> bool {
        self.thread_root_event_id.is_none() && self.focused_event_id.is_none()
    }

    /// Also identifies the published snapshot and the `timeline_changed`
    /// events, which is how Dart tells the timelines apart. Mirrored by
    /// `NativeTimeline` on the Dart side.
    pub(super) fn key(&self) -> String {
        let mut key = self.room_id.to_owned();
        if let Some(root) = self.thread_root_event_id {
            key.push_str(THREAD_KEY_SEPARATOR);
            key.push_str(root);
        }
        if let Some(event_id) = self.focused_event_id {
            key.push_str(FOCUS_KEY_SEPARATOR);
            key.push_str(event_id);
        }
        key
    }

    fn focus(&self) -> HubResult<TimelineFocus> {
        let parse_event_id = |event_id: &str| {
            OwnedEventId::try_from(event_id)
                .map_err(|error| HubError::sdk("Invalid event id", &error))
        };
        Ok(match (self.focused_event_id, self.thread_root_event_id) {
            (Some(target), thread_root) => TimelineFocus::Event {
                target: parse_event_id(target)?,
                num_context_events: FOCUSED_TIMELINE_CONTEXT_EVENTS,
                // Inside a thread view the focused timeline must stay on that
                // thread. In the room view an in-thread target is detected
                // and handed over to its thread view instead, see
                // `open_focused_timeline`.
                thread_mode: if thread_root.is_some() {
                    TimelineEventFocusThreadMode::ForceThread
                } else {
                    TimelineEventFocusThreadMode::Automatic {
                        hide_threaded_events: true,
                    }
                },
            },
            // In-thread replies are only shown in their thread's own
            // timeline, with a summary on the root in the main one, as in
            // Element.
            (None, Some(root)) => TimelineFocus::Thread {
                root_event_id: parse_event_id(root)?,
            },
            (None, None) => TimelineFocus::Live {
                hide_threaded_events: true,
            },
        })
    }
}

fn is_main_timeline_key(key: &str) -> bool {
    !key.contains(THREAD_KEY_SEPARATOR) && !key.contains(FOCUS_KEY_SEPARATOR)
}

fn is_room_timeline_key(room_id: &str, key: &str) -> bool {
    key.strip_prefix(room_id)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with('|'))
}

pub(super) struct RoomTimelineState {
    pub(super) timeline: Arc<Timeline>,
    handled_events: Arc<HandledEvents>,
    /// Released when the state is dropped, which also stops the projection
    /// from publishing anything more.
    _local_echoes: crate::client::messages::spoilers::LocalEchoLease,
    /// Cancelled once the timeline is dropped from the registry, or once the
    /// creation it came from is: ends the work it started, such as shortcode
    /// lookups and loading carried history back.
    pub(super) closed: CancellationToken,
    /// What the published snapshot shows.
    pub(super) messages: Arc<RwLock<ShownMessages>>,
    unable_to_decrypt_session_ids: Arc<RwLock<Vec<String>>>,
    room_key_downloads: rerun::RerunGate,
    pub(super) backwards_pagination: BackwardsPagination,
    /// Set on live thread timelines, whose history comes from the thread's
    /// own pagination.
    live_thread_root_event_id: Option<OwnedEventId>,
    carried: Arc<CarriedHistory>,
    projection_flushes: mpsc::UnboundedSender<oneshot::Sender<Option<TimelineUniqueId>>>,
    /// Live timelines are always at the end; only focused ones paginate
    /// forwards.
    reached_end: AtomicBool,
    /// Held by the forwards pagination in flight, which later ones wait for
    /// before they carry on from where it got to.
    forwards_pagination: Mutex<()>,
    pub(super) pinned_messages: pinned::PinnedMessagesCache,
    subscription: JoinHandle<()>,
    /// Only the main timeline tracks the pins; they belong to the room.
    pinned_messages_subscription: Option<JoinHandle<()>>,
    /// Requests to join are room-wide as well.
    knock_requests_follower: std::sync::Mutex<Option<Arc<knock_requests::KnockRequestsFollower>>>,
}

impl RoomTimelineState {
    /// Waits until `messages` reflects every timeline change the SDK has
    /// already published, e.g. right after a pagination. Returns the first
    /// timeline item the projection shows, which tells how many older items
    /// the SDK still holds back.
    pub(super) async fn flush_projection(&self) -> Option<TimelineUniqueId> {
        let (flushed, done) = oneshot::channel();
        if self.projection_flushes.send(flushed).is_err() {
            return None;
        }
        done.await.ok().flatten()
    }

    fn abort_subscriptions(&self) {
        self.closed.cancel();
        self.subscription.abort();
        if let Some(pinned_messages_subscription) = &self.pinned_messages_subscription {
            pinned_messages_subscription.abort();
        }
        // Released rather than aborted: a rebuilt timeline or an open in
        // progress may share the follower.
        self.knock_requests_follower
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
    }
}

impl Drop for RoomTimelineState {
    fn drop(&mut self) {
        self.abort_subscriptions();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dto::FocusedTimelineData;

    const ROOM: &str = "!room:localhost";
    const ROOT: &str = "$root";
    const EVENT: &str = "$event";

    fn focused(thread_root_event_id: Option<&'static str>) -> TimelineTarget<'static> {
        TimelineTarget {
            room_id: ROOM,
            thread_root_event_id,
            focused_event_id: Some(EVENT),
        }
    }

    #[test]
    fn keys_tell_live_thread_and_focused_timelines_apart() {
        assert_eq!(TimelineTarget::room(ROOM).key(), ROOM);
        assert_eq!(
            TimelineTarget::thread(ROOM, ROOT).key(),
            "!room:localhost|thread|$root"
        );
        assert_eq!(focused(None).key(), "!room:localhost|focus|$event");
        assert_eq!(
            focused(Some(ROOT)).key(),
            "!room:localhost|thread|$root|focus|$event"
        );
    }

    #[test]
    fn room_timeline_keys_cover_every_timeline_of_the_room_only() {
        for target in [
            TimelineTarget::room(ROOM),
            TimelineTarget::thread(ROOM, ROOT),
            focused(None),
            focused(Some(ROOT)),
        ] {
            assert!(is_room_timeline_key(ROOM, &target.key()));
        }
        assert!(!is_room_timeline_key(ROOM, "!room:localhost.other"));
        assert!(!is_room_timeline_key(ROOM, "!other:localhost|focus|$event"));
    }

    #[test]
    fn only_the_live_main_timeline_is_kept_open() {
        assert!(TimelineTarget::room(ROOM).is_live_main());
        assert!(!TimelineTarget::thread(ROOM, ROOT).is_live_main());
        assert!(!focused(None).is_live_main());
        assert!(!focused(Some(ROOT)).is_live_main());
    }

    #[test]
    fn focused_room_timeline_hands_threaded_events_over() {
        let Ok(TimelineFocus::Event {
            target,
            num_context_events,
            thread_mode,
        }) = focused(None).focus()
        else {
            panic!("expected an event focus");
        };
        assert_eq!(target, EVENT);
        assert_eq!(num_context_events, FOCUSED_TIMELINE_CONTEXT_EVENTS);
        assert_eq!(
            thread_mode,
            TimelineEventFocusThreadMode::Automatic {
                hide_threaded_events: true
            }
        );
    }

    #[test]
    fn focused_thread_timeline_stays_on_the_thread() {
        let Ok(TimelineFocus::Event { thread_mode, .. }) = focused(Some(ROOT)).focus() else {
            panic!("expected an event focus");
        };
        assert_eq!(thread_mode, TimelineEventFocusThreadMode::ForceThread);
    }

    #[test]
    fn live_targets_keep_their_focus() {
        assert!(matches!(
            TimelineTarget::room(ROOM).focus(),
            Ok(TimelineFocus::Live {
                hide_threaded_events: true
            })
        ));
        assert!(matches!(
            TimelineTarget::thread(ROOM, ROOT).focus(),
            Ok(TimelineFocus::Thread { root_event_id }) if root_event_id == ROOT
        ));
    }

    #[test]
    fn invalid_focused_event_id_is_rejected() {
        let target = TimelineTarget {
            focused_event_id: Some("not an event id"),
            ..TimelineTarget::room(ROOM)
        };
        assert_eq!(
            target.focus().err().map(|error| error.code),
            Some(crate::error::ErrorCode::Invalid)
        );
    }

    #[test]
    fn focused_timeline_data_is_camel_case() {
        let data = FocusedTimelineData {
            thread_root_event_id: Some(ROOT.to_owned()),
        };
        assert_eq!(
            serde_json::to_string(&data).ok().as_deref(),
            Some(r#"{"threadRootEventId":"$root"}"#)
        );
    }
}
