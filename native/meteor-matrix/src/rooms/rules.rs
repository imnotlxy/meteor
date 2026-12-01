//! The room list's side of the rules it shares with the timeline, so that
//! both agree on what shows and how it reads: a preview is what the bubble
//! would say, down to which edits count.

use super::event_log::{edit_event, effective_raw, valid_edits};
use meteor_rules::{
    edits::check_replacement,
    preview::{AppliedEdit, Audience, EventPreview, PreviewOptions, event_preview},
};
use meteor_store::StoredEvent;
use meteor_timeline::event::read_event;
use ruma::events::{
    AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
    room::message::{MessageType, OriginalSyncRoomMessageEvent, Relation},
};
use std::sync::atomic::{AtomicBool, Ordering};

/// One line of a stored draft of the room's main timeline. The composer owns
/// what a draft's bytes mean.
pub type DraftWording = fn(&[u8]) -> Option<String>;

/// What the room list goes by besides the room's own data.
pub struct RoomRules {
    hide_unknown_msgtypes: AtomicBool,
    draft_wording: DraftWording,
}

fn original_message(event: &StoredEvent) -> Option<OriginalSyncRoomMessageEvent> {
    match read_event(effective_raw(event)).ok()? {
        AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
            SyncMessageLikeEvent::Original(message),
        )) => Some(message),
        _ => None,
    }
}

fn replacement_msgtype(edit: &StoredEvent) -> Option<MessageType> {
    match original_message(edit)?.content.relates_to? {
        Relation::Replacement(replacement) => Some(replacement.new_content.msgtype),
        _ => None,
    }
}

impl RoomRules {
    pub fn new(hide_unknown_msgtypes: bool, draft_wording: DraftWording) -> Self {
        Self {
            hide_unknown_msgtypes: AtomicBool::new(hide_unknown_msgtypes),
            draft_wording,
        }
    }

    pub(crate) fn hides_unknown_msgtypes(&self) -> bool {
        self.hide_unknown_msgtypes.load(Ordering::SeqCst)
    }

    pub(crate) fn set_hide_unknown_msgtypes(&self, hidden: bool) {
        self.hide_unknown_msgtypes.store(hidden, Ordering::SeqCst);
    }

    /// `None` for what the timeline does not show either. `edit` has passed
    /// [`Self::edit_applies`].
    pub(crate) fn preview(
        &self,
        event: &StoredEvent,
        edit: Option<&StoredEvent>,
    ) -> Option<EventPreview> {
        let raw = effective_raw(event);
        let parsed = read_event(raw).ok()?;
        let edit_in_effect = || {
            let edit = edit?;
            Some(AppliedEdit {
                raw: effective_raw(edit),
                new_msgtype: replacement_msgtype(edit)?,
            })
        };
        let options = PreviewOptions {
            audience: Audience::RoomList,
            hide_unknown_msgtypes: self.hides_unknown_msgtypes(),
        };
        event_preview(raw, &parsed, edit_in_effect, &options)
    }

    /// Whether `edit` is a valid replacement of `original`.
    pub(crate) fn edit_applies(&self, original: &StoredEvent, edit: &StoredEvent) -> bool {
        check_replacement(edit_event(original), edit_event(edit)).is_ok()
            && replacement_msgtype(edit).is_some()
    }

    /// The edit in effect on `original`, out of what relates to it, by the
    /// same choice as the timeline's. Redacted edits are out before it.
    pub(crate) fn latest_edit<'e>(
        &self,
        original: &'e StoredEvent,
        edits: impl IntoIterator<Item = &'e StoredEvent>,
    ) -> Option<&'e StoredEvent> {
        valid_edits(edit_event(original), edits).find(|edit| replacement_msgtype(edit).is_some())
    }

    pub(crate) fn draft_preview(&self, draft: &[u8]) -> Option<String> {
        (self.draft_wording)(draft)
    }
}
