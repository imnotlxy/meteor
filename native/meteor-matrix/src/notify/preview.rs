//! The line a notification shows of an event, matching the room list's.

use meteor_rules::preview::{Audience, EventPreview, PreviewOptions, event_preview};
use ruma::{events::AnySyncTimelineEvent, serde::Raw};

/// `None` for an event that shows nothing, like a message the timeline hides
/// by `hides_unknown_msgtypes`. `raw` is what `event` was read from.
pub(super) fn describe(
    raw: &Raw<AnySyncTimelineEvent>,
    event: &AnySyncTimelineEvent,
    hides_unknown_msgtypes: bool,
) -> Option<EventPreview> {
    let options = PreviewOptions {
        audience: Audience::Notification,
        hide_unknown_msgtypes: hides_unknown_msgtypes,
    };
    event_preview(raw, event, || None, &options)
}

#[cfg(test)]
#[path = "preview_tests.rs"]
mod tests;
