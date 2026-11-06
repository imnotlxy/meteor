//! Which timeline of a room a command means.

use meteor_dto::{HubError, HubResult};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId};

const THREAD_KEY_SEPARATOR: &str = "|thread|";
const FOCUS_KEY_SEPARATOR: &str = "|focus|";

/// A room's main timeline or the timeline of one of its threads, following
/// the live end or, with `focused`, loaded around that event.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct TimelineTarget {
    pub room_id: OwnedRoomId,
    pub thread_root: Option<OwnedEventId>,
    /// Focused timelines are fetched with `/context`, a single request no
    /// matter how old the event is, and paginate in both directions. Dart
    /// switches back to the live timeline once it has paginated forwards to
    /// the end.
    pub focused: Option<OwnedEventId>,
}

impl TimelineTarget {
    pub fn room(room_id: &RoomId) -> Self {
        Self {
            room_id: room_id.to_owned(),
            thread_root: None,
            focused: None,
        }
    }

    /// As commands name it.
    pub fn parse(
        room_id: &str,
        thread_root: Option<&str>,
        focused: Option<&str>,
    ) -> HubResult<Self> {
        let event_id = |event_id: &str| {
            EventId::parse(event_id)
                .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))
        };
        Ok(Self {
            room_id: RoomId::parse(room_id)
                .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?,
            thread_root: thread_root.map(event_id).transpose()?,
            focused: focused.map(event_id).transpose()?,
        })
    }

    pub(super) fn is_live_main(&self) -> bool {
        self.thread_root.is_none() && self.focused.is_none()
    }

    /// Also identifies the published snapshot and the `timeline_changed`
    /// events, which is how Dart tells the timelines apart. Mirrored by
    /// `NativeTimeline` on the Dart side.
    pub fn key(&self) -> String {
        let mut key = self.room_id.to_string();
        if let Some(root) = &self.thread_root {
            key.push_str(THREAD_KEY_SEPARATOR);
            key.push_str(root.as_str());
        }
        if let Some(event_id) = &self.focused {
            key.push_str(FOCUS_KEY_SEPARATOR);
            key.push_str(event_id.as_str());
        }
        key
    }
}

#[cfg(test)]
mod tests {
    use super::TimelineTarget;
    use meteor_dto::ErrorCode;
    use ruma::{event_id, room_id};

    fn focused(root: bool) -> TimelineTarget {
        TimelineTarget {
            thread_root: root.then(|| event_id!("$root").to_owned()),
            focused: Some(event_id!("$event").to_owned()),
            ..TimelineTarget::room(room_id!("!room:localhost"))
        }
    }

    #[test]
    fn keys_tell_live_thread_and_focused_timelines_apart() {
        let room = TimelineTarget::room(room_id!("!room:localhost"));
        assert_eq!(room.key(), "!room:localhost");
        let thread = TimelineTarget {
            thread_root: Some(event_id!("$root").to_owned()),
            ..room
        };
        assert_eq!(thread.key(), "!room:localhost|thread|$root");
        assert_eq!(focused(false).key(), "!room:localhost|focus|$event");
        assert_eq!(
            focused(true).key(),
            "!room:localhost|thread|$root|focus|$event"
        );
    }

    #[test]
    fn only_the_live_main_timeline_is_kept_open() {
        assert!(TimelineTarget::room(room_id!("!room:localhost")).is_live_main());
        assert!(!focused(false).is_live_main());
        assert!(!focused(true).is_live_main());
    }

    #[test]
    fn invalid_ids_are_rejected() {
        let code =
            |target: Result<TimelineTarget, meteor_dto::HubError>| target.err().map(|e| e.code);
        assert_eq!(
            code(TimelineTarget::parse("not a room", None, None)),
            Some(ErrorCode::Invalid)
        );
        assert_eq!(
            code(TimelineTarget::parse(
                "!room:localhost",
                None,
                Some("not an event id")
            )),
            Some(ErrorCode::Invalid)
        );
    }
}
