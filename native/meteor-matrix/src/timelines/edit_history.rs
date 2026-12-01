//! The edit history of a message: its original event and every `m.replace`
//! edit of it, read from the homeserver's relations API and decrypted where
//! needed.

use super::{Timelines, pagination::store_error};
use meteor_dto::{HubError, HubResult, MessageEditHistoryData, MessageVersionData};
use meteor_rules::html::{is_plain_text_html, shown_body_and_document};
use meteor_rules::reply_quote::without_plain_reply_quote;
use meteor_store::StoredEvent;
use meteor_timeline::event::read_event;
use ruma::{
    EventId, OwnedEventId, OwnedUserId, RoomId,
    api::client::relations::get_relating_events_with_rel_type,
    events::{
        AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
        relation::RelationType,
        room::message::{FormattedBody, MessageType, Relation},
    },
    html::RemoveReplyFallback,
    serde::Raw,
};
use serde::Deserialize;
use std::{cmp::Reverse, collections::HashSet};

impl Timelines {
    /// `shown_edit` is the edit the timeline item applies, whose version is
    /// marked current; `None` when the item shows a local echo of an edit, so
    /// no version from the homeserver is.
    pub async fn message_edit_history(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
        shown_edit: Option<&EventId>,
    ) -> HubResult<MessageEditHistoryData> {
        let original = self.load_original(room_id, event_id).await?;
        // Without the original's type and content no edit can be validated,
        // and the timeline does not apply any either.
        let edits = if is_unable_to_decrypt(&original) {
            Vec::new()
        } else {
            self.replacements(room_id, event_id).await?
        };
        let rules = self.inner.rooms.rules();
        history_of(&original, &edits, shown_edit, |original, edit| {
            rules.edit_applies(original, edit)
        })
    }

    async fn load_original(&self, room_id: &RoomId, event_id: &EventId) -> HubResult<StoredEvent> {
        if let Some(event) = self.stored_event(room_id, event_id).await? {
            return Ok(event);
        }
        self.fetch_event(room_id, event_id).await?;
        self.stored_event(room_id, event_id)
            .await?
            .ok_or_else(|| HubError::invalid("Only messages have an edit history"))
    }

    pub(super) async fn stored_event(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> HubResult<Option<StoredEvent>> {
        let (room_id, event_id) = (room_id.to_owned(), event_id.to_owned());
        self.inner
            .store
            .read(move |tx| tx.event(&room_id, &event_id))
            .await
            .map_err(store_error)
    }

    /// Every event that claims to replace `event_id`, following the
    /// pagination tokens until the homeserver has no more.
    async fn replacements(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> HubResult<Vec<StoredEvent>> {
        let mut raws: Vec<Raw<AnySyncTimelineEvent>> = Vec::new();
        let mut from = None;
        loop {
            let mut request = get_relating_events_with_rel_type::v1::Request::new(
                room_id.to_owned(),
                event_id.to_owned(),
                RelationType::Replacement,
            );
            request.from.clone_from(&from);
            let page = self
                .inner
                .net
                .send(request)
                .await
                .map_err(|error| error.to_hub("Failed to load the edit history"))?;
            raws.extend(page.chunk.into_iter().map(Raw::cast_unchecked));
            match page.next_batch {
                // A token that leads back to the same page would never end.
                Some(next) if from.as_ref() != Some(&next) => from = Some(next),
                _ => break,
            }
        }
        self.store_events(room_id, &raws).await?;
        let ids = super::pagination::ids_of(room_id, &raws);
        let wanted = room_id.to_owned();
        self.inner
            .store
            .read(move |tx| {
                let mut edits = Vec::with_capacity(ids.len());
                for id in &ids {
                    edits.extend(tx.event(&wanted, id)?);
                }
                Ok(edits)
            })
            .await
            .map_err(store_error)
    }
}

fn clear_raw(event: &StoredEvent) -> &Raw<AnySyncTimelineEvent> {
    event.decrypted.as_ref().unwrap_or(&event.raw)
}

fn is_unable_to_decrypt(event: &StoredEvent) -> bool {
    event.utd_session_id.is_some()
}

fn timestamp_millis(event: &StoredEvent) -> u64 {
    event.ts.get().into()
}

pub(super) fn history_of(
    original: &StoredEvent,
    edits: &[StoredEvent],
    shown_edit: Option<&EventId>,
    edit_applies: impl Fn(&StoredEvent, &StoredEvent) -> bool,
) -> HubResult<MessageEditHistoryData> {
    let original_version = original_version(original)?;
    let mut seen = HashSet::new();
    let mut versions: Vec<_> = edits
        .iter()
        .filter_map(|edit| edit_version(original, edit, &edit_applies))
        .filter(|version| seen.insert(version.event_id.clone()))
        .collect();
    versions.sort_by_key(|version| Reverse(version.timestamp_millis));
    versions.push(original_version);
    if let Some(shown) = shown_edit
        && let Some(version) = versions
            .iter_mut()
            .find(|version| !version.is_unable_to_decrypt && version.event_id == shown.as_str())
    {
        version.is_current = true;
    }
    Ok(MessageEditHistoryData { versions })
}

fn undecryptable_version(event: &StoredEvent) -> MessageVersionData {
    MessageVersionData {
        event_id: event.event_id.to_string(),
        timestamp_millis: timestamp_millis(event),
        body: String::new(),
        formatted_body: None,
        document: None,
        is_unable_to_decrypt: true,
        is_current: false,
    }
}

fn original_version(event: &StoredEvent) -> HubResult<MessageVersionData> {
    if is_unable_to_decrypt(event) {
        return Ok(undecryptable_version(event));
    }
    let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(message),
    ))) = read_event(clear_raw(event))
    else {
        return Err(HubError::invalid("Only messages have an edit history"));
    };
    let reply_fallback = if matches!(message.content.relates_to, Some(Relation::Reply { .. })) {
        RemoveReplyFallback::Yes
    } else {
        RemoveReplyFallback::No
    };
    Ok(version(
        event.event_id.clone(),
        timestamp_millis(event),
        &message.content.msgtype,
        reply_fallback,
    ))
}

/// `None` for events the timeline would not apply as an edit of `original`.
fn edit_version(
    original: &StoredEvent,
    edit: &StoredEvent,
    edit_applies: &impl Fn(&StoredEvent, &StoredEvent) -> bool,
) -> Option<MessageVersionData> {
    if is_unable_to_decrypt(edit) {
        return is_plausible_undecryptable_edit(original, edit)
            .then(|| undecryptable_version(edit));
    }
    if !edit_applies(original, edit) {
        return None;
    }
    let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(message),
    ))) = read_event(clear_raw(edit))
    else {
        return None;
    };
    let Some(Relation::Replacement(replacement)) = message.content.relates_to else {
        return None;
    };
    // Edits never carry a reply fallback of their own.
    Some(version(
        edit.event_id.clone(),
        timestamp_millis(edit),
        &replacement.new_content.msgtype,
        RemoveReplyFallback::No,
    ))
}

/// An undecryptable edit cannot be validated fully, as its type and new
/// content are encrypted. It is listed as an undecryptable version, never the
/// current one, when what the clear text shows is valid: the sender of the
/// original, a replacement relation to it, and no state key.
fn is_plausible_undecryptable_edit(original: &StoredEvent, edit: &StoredEvent) -> bool {
    #[derive(Deserialize)]
    struct ClearEvent {
        sender: OwnedUserId,
        state_key: Option<serde::de::IgnoredAny>,
        content: ClearContent,
    }
    #[derive(Deserialize)]
    struct ClearContent {
        #[serde(rename = "m.relates_to")]
        relates_to: Option<ClearRelation>,
    }
    #[derive(Deserialize)]
    struct ClearRelation {
        rel_type: Option<String>,
        event_id: Option<OwnedEventId>,
    }
    let (Ok(clear_original), Ok(clear_edit)) = (
        clear_raw(original).deserialize_as_unchecked::<ClearEvent>(),
        edit.raw.deserialize_as_unchecked::<ClearEvent>(),
    ) else {
        return false;
    };
    let is_replacement = |relation: &Option<ClearRelation>| {
        relation
            .as_ref()
            .is_some_and(|relation| relation.rel_type.as_deref() == Some("m.replace"))
    };
    clear_original.sender == clear_edit.sender
        && clear_original.state_key.is_none()
        && clear_edit.state_key.is_none()
        && !is_replacement(&clear_original.content.relates_to)
        && is_replacement(&clear_edit.content.relates_to)
        && clear_edit
            .content
            .relates_to
            .and_then(|relation| relation.event_id)
            .is_some_and(|target| target == original.event_id)
}

fn version(
    event_id: OwnedEventId,
    timestamp_millis: u64,
    msgtype: &MessageType,
    reply_fallback: RemoveReplyFallback,
) -> MessageVersionData {
    let (body, formatted) = text_of(msgtype);
    let body = if reply_fallback == RemoveReplyFallback::Yes && is_text_like(msgtype) {
        without_plain_reply_quote(body)
    } else {
        body
    };
    let (body, shown) =
        match formatted.filter(|formatted| formatted.format.as_str() == "org.matrix.custom.html") {
            Some(formatted) => shown_body_and_document(body, &formatted.body, reply_fallback),
            None => (body.to_owned(), None),
        };
    let (formatted_body, document) = match shown {
        Some(shown) if !is_plain_text_html(&shown.html, &body) => {
            (Some(shown.html), Some(shown.document))
        }
        _ => (None, None),
    };
    MessageVersionData {
        event_id: event_id.to_string(),
        timestamp_millis,
        formatted_body,
        document,
        body,
        is_unable_to_decrypt: false,
        is_current: false,
    }
}

/// Reply fallbacks only exist on these, as the spec only defines them there.
fn is_text_like(msgtype: &MessageType) -> bool {
    matches!(
        msgtype,
        MessageType::Text(_) | MessageType::Notice(_) | MessageType::Emote(_)
    )
}

/// The text the timeline shows for a message: the body, or the caption of a
/// media message.
fn text_of(msgtype: &MessageType) -> (&str, Option<&FormattedBody>) {
    match msgtype {
        MessageType::Text(text) => (&text.body, text.formatted.as_ref()),
        MessageType::Notice(notice) => (&notice.body, notice.formatted.as_ref()),
        MessageType::Emote(emote) => (&emote.body, emote.formatted.as_ref()),
        MessageType::Image(image) => (image.caption().unwrap_or(""), image.formatted_caption()),
        MessageType::Video(video) => (video.caption().unwrap_or(""), video.formatted_caption()),
        MessageType::Audio(audio) => (audio.caption().unwrap_or(""), audio.formatted_caption()),
        MessageType::File(file) => (file.caption().unwrap_or(""), file.formatted_caption()),
        other => (other.body(), None),
    }
}
