//! The room list's side of the rules it shares with the timeline, so that
//! both agree on what shows and how it reads: a preview is what the bubble
//! would say, down to which edits count.

use super::event_log::effective_raw;
use meteor_dto::MessagePreviewData;
use meteor_rules::{
    calls::{CallIntent, invite_of, is_notification_type},
    content::{MediaPreviewHints, poll_start_question, room_preview_from_msgtype, sticker_preview},
    edits::{EditCandidate, EditEvent, check_replacement, valid_edits_latest_first},
    room_events::{RoomEventDraft, sync_state_event},
    unknown_msgtypes::hides_msgtype,
};
use meteor_store::StoredEvent;
use meteor_timeline::event::read_event;
use ruma::{
    MilliSecondsSinceUnixEpoch,
    events::{
        AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
        room::message::{MessageType, OriginalSyncRoomMessageEvent, Relation},
    },
    serde::{JsonObject, Raw},
};
use serde::Deserialize;
use std::sync::atomic::{AtomicBool, Ordering};

/// One line of a stored draft of the room's main timeline. The composer owns
/// what a draft's bytes mean.
pub type DraftWording = fn(&[u8]) -> Option<String>;

/// How an event reads in the room list.
pub(crate) enum RenderedPreview {
    Message(MessagePreviewData),
    /// Names the sender, whose display name is only looked up for the event
    /// that ends up shown.
    RoomEvent(RoomEventDraft),
}

/// What the room list goes by besides the room's own data.
pub struct RoomRules {
    hide_unknown_msgtypes: AtomicBool,
    draft_wording: DraftWording,
}

fn edit_event(event: &StoredEvent) -> EditEvent<'_> {
    EditEvent {
        raw: effective_raw(event),
        encrypted: event.decrypted.is_some(),
    }
}

fn original_message(event: &StoredEvent) -> Option<OriginalSyncRoomMessageEvent> {
    match read_event(effective_raw(event)).ok()? {
        AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
            SyncMessageLikeEvent::Original(message),
        )) => Some(message),
        _ => None,
    }
}

/// A call shows in the room list by the notification that rang others in:
/// its memberships say nothing on their own of whether they started it.
fn call_preview(raw: &Raw<AnySyncTimelineEvent>) -> Option<MessagePreviewData> {
    #[derive(Deserialize)]
    struct Notification {
        origin_server_ts: MilliSecondsSinceUnixEpoch,
        content: JsonObject,
    }
    let event: Notification = raw.deserialize_as_unchecked().ok()?;
    let invite = invite_of(&event.content, event.origin_server_ts)?;
    Some(MessagePreviewData::Call {
        is_video: invite.intent == Some(CallIntent::Video),
    })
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
    ) -> Option<RenderedPreview> {
        let preview = match read_event(effective_raw(event)).ok()? {
            AnySyncTimelineEvent::State(state) => {
                return sync_state_event(&state).map(RenderedPreview::RoomEvent);
            }
            AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
                SyncMessageLikeEvent::Original(message),
            )) => self.message_preview(event, message.content.msgtype, edit)?,
            AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::Sticker(
                SyncMessageLikeEvent::Original(sticker),
            )) => sticker_preview(&sticker.content),
            AnySyncTimelineEvent::MessageLike(other)
                if is_notification_type(&other.event_type().to_string()) =>
            {
                call_preview(effective_raw(event))?
            }
            AnySyncTimelineEvent::MessageLike(other) => MessagePreviewData::Poll {
                question: poll_start_question(&other)?,
            },
        };
        Some(RenderedPreview::Message(preview))
    }

    fn message_preview(
        &self,
        event: &StoredEvent,
        msgtype: MessageType,
        edit: Option<&StoredEvent>,
    ) -> Option<MessagePreviewData> {
        let hidden = self.hide_unknown_msgtypes.load(Ordering::SeqCst);
        if matches!(msgtype, MessageType::VerificationRequest(_)) || hides_msgtype(&msgtype, hidden)
        {
            return None;
        }
        let replaced = edit.and_then(|edit| Some((edit, replacement_msgtype(edit)?)));
        let hints = MediaPreviewHints::for_event(
            effective_raw(event),
            replaced.as_ref().map(|(edit, _)| effective_raw(edit)),
        );
        let is_edited = replaced.is_some();
        let shown = replaced.map_or(msgtype, |(_, msgtype)| msgtype);
        Some(room_preview_from_msgtype(&shown, is_edited, &hints))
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
        valid_edits_latest_first(edit_event(original), edits, |edit: &StoredEvent| {
            EditCandidate {
                event: edit_event(edit),
                ts: edit.ts,
                event_id: &edit.event_id,
            }
        })
        .find(|edit| replacement_msgtype(edit).is_some())
    }

    pub(crate) fn draft_preview(&self, draft: &[u8]) -> Option<String> {
        (self.draft_wording)(draft)
    }
}
