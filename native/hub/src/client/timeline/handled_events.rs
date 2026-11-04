//! Tells when an SDK timeline has taken in the events a pagination loaded.
//!
//! The timeline applies event cache updates in a task of its own, after the
//! pagination that caused them has returned, and reports nothing for events
//! that get no item of their own (reactions, edits, hidden state). Its event
//! filter, however, sees every event it handles, and only while it holds the
//! timeline's state for writing. So once the filter has seen one of the loaded
//! events, the next read of the timeline's items waits until the whole update
//! is applied.
//!
//! The filter is also where the timeline learns which events get an item, so
//! it is the SDK's own plus messages of unknown types unless the user hides
//! those, see [`shows_event`]. The SDK applies it to each event once, so a
//! timeline keeps the setting it was built with and is rebuilt when it
//! changes.

use super::unknown_msgtypes;
use matrix_sdk::{
    deserialized_responses::TimelineEvent,
    ruma::{
        OwnedEventId,
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
            room::message::{MessageType, Relation},
        },
        room_version_rules::RoomVersionRules,
    },
};
use matrix_sdk_ui::timeline::default_event_filter;
use std::{
    collections::HashSet,
    sync::{Arc, Mutex, Weak},
};
use tokio::sync::Notify;

/// Fed by the event filter of one SDK timeline, see [`Self::filter`].
pub(in crate::client) struct HandledEvents {
    recordings: Mutex<Vec<Weak<Recording>>>,
    hides_unknown_msgtypes: bool,
}

#[derive(Default)]
struct Recording {
    seen: Mutex<HashSet<OwnedEventId>>,
    handled: Notify,
}

/// Collects the events the timeline handles from its start on.
pub(in crate::client) struct HandledEventsRecording {
    recording: Arc<Recording>,
}

impl HandledEvents {
    /// Takes the current "Hide unknown events" setting.
    pub(in crate::client) fn new() -> Self {
        Self {
            recordings: Mutex::default(),
            hides_unknown_msgtypes: unknown_msgtypes::are_hidden(),
        }
    }

    /// The setting the filter applies.
    pub(in crate::client) fn hides_unknown_msgtypes(&self) -> bool {
        self.hides_unknown_msgtypes
    }

    /// The event filter to build the timeline with: [`shows_event`], which
    /// also records what it is asked about.
    pub(in crate::client) fn filter(
        self: &Arc<Self>,
    ) -> impl Fn(&AnySyncTimelineEvent, &RoomVersionRules) -> bool + Send + Sync + 'static {
        let handled = self.clone();
        move |event, rules| {
            handled.record(event.event_id());
            shows_event(event, rules, handled.hides_unknown_msgtypes)
        }
    }

    fn record(&self, event_id: &matrix_sdk::ruma::EventId) {
        let mut recordings = self
            .recordings
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        recordings.retain(|recording| {
            let Some(recording) = recording.upgrade() else {
                return false;
            };
            recording
                .seen
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .insert(event_id.to_owned());
            recording.handled.notify_waiters();
            true
        });
    }

    /// Starts collecting; start before the pagination, whose update the
    /// timeline may handle before the pagination returns.
    pub(in crate::client) fn record_from_now(&self) -> HandledEventsRecording {
        let recording = Arc::new(Recording::default());
        self.recordings
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .push(Arc::downgrade(&recording));
        HandledEventsRecording { recording }
    }
}

/// The SDK's filter hides messages whose `msgtype` it does not know, while
/// the spec has clients show their `body` like `m.text`, as Element does;
/// `hides_unknown_msgtypes` keeps the SDK's way.
fn shows_event(
    event: &AnySyncTimelineEvent,
    rules: &RoomVersionRules,
    hides_unknown_msgtypes: bool,
) -> bool {
    default_event_filter(event, rules)
        || (!hides_unknown_msgtypes && is_unknown_type_message(event))
}

fn is_unknown_type_message(event: &AnySyncTimelineEvent) -> bool {
    let AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(message),
    )) = event
    else {
        return false;
    };
    matches!(message.content.msgtype, MessageType::_Custom(_))
        && !matches!(message.content.relates_to, Some(Relation::Replacement(_)))
}

impl HandledEventsRecording {
    /// Waits until the timeline handled one of `events`, unless none of them
    /// reaches the filter: an event that does not even deserialize gets at
    /// most an error item, and nothing announces that.
    pub(in crate::client) async fn wait_for_any(&self, events: &[TimelineEvent]) {
        let expected = events
            .iter()
            .filter(|event| event.raw().deserialize().is_ok())
            .filter_map(TimelineEvent::event_id)
            .collect::<HashSet<_>>();
        if expected.is_empty() {
            return;
        }
        loop {
            let handled = self.recording.handled.notified();
            tokio::pin!(handled);
            handled.as_mut().enable();
            let seen = self
                .recording
                .seen
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .iter()
                .any(|event_id| expected.contains(event_id));
            if seen {
                return;
            }
            handled.await;
        }
    }
}
