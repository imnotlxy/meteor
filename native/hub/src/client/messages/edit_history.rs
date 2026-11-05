//! The edit history of a message: its original event and every `m.replace`
//! edit of it, read from the homeserver's relations API and decrypted where
//! needed.

use super::html::{is_plain_text_html, sanitized_message_html};
use crate::client::rooms::lookup::known_room;
use crate::client::session::lifecycle::current_client;
use crate::client::timeline::projection::html_formatted_body;
use crate::dto::{MessageEditHistoryData, MessageVersionData};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Room, check_validity_of_replacement_events,
    deserialized_responses::{TimelineEvent, TimelineEventKind},
    room::{IncludeRelations, RelationsOptions},
    ruma::{
        EventId, OwnedEventId, OwnedUserId,
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
            relation::RelationType,
            room::message::{
                FormattedBody, MessageType, Relation, sanitize::remove_plain_reply_fallback,
            },
        },
        html::RemoveReplyFallback,
    },
};
use serde::Deserialize;
use std::cmp::Reverse;
use std::collections::HashSet;

pub async fn message_edit_history(
    room_id: &str,
    event_id: &str,
    shown_edit_event_id: Option<&str>,
) -> HubResult<MessageEditHistoryData> {
    let client = current_client().await?;
    let room = known_room(&client, room_id)?;
    let event_id = parse_event_id(event_id)?;
    let shown_edit_event_id = shown_edit_event_id.map(parse_event_id).transpose()?;
    edit_history(&room, &event_id, shown_edit_event_id.as_deref()).await
}

fn parse_event_id(event_id: &str) -> HubResult<OwnedEventId> {
    EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))
}

/// [shown_edit_event_id] is the edit the timeline item applies, whose version
/// is marked current; `None` when the item shows a local echo of an edit, so
/// no version from the homeserver is.
pub(in crate::client) async fn edit_history(
    room: &Room,
    event_id: &EventId,
    shown_edit_event_id: Option<&EventId>,
) -> HubResult<MessageEditHistoryData> {
    let original = room
        .load_or_fetch_event(event_id, None)
        .await
        .map_err(|error| HubError::sdk("Failed to load the message", &error))?;
    let edits = if is_unable_to_decrypt(&original) {
        // Without the original's type and content no edit can be validated,
        // and the timeline does not apply any either.
        Vec::new()
    } else {
        replacements(room, event_id).await?
    };
    history_of(&original, event_id, edits, shown_edit_event_id)
}

pub(in crate::client) fn history_of(
    original: &TimelineEvent,
    original_id: &EventId,
    edits: Vec<TimelineEvent>,
    shown_edit_event_id: Option<&EventId>,
) -> HubResult<MessageEditHistoryData> {
    let original_version = original_version(original, original_id)?;
    let mut seen = HashSet::new();
    let mut versions = edits
        .iter()
        .filter_map(|edit| edit_version(original, original_id, edit))
        .filter(|version| seen.insert(version.event_id.clone()))
        .collect::<Vec<_>>();
    versions.sort_by_key(|version| Reverse(version.timestamp_millis));
    versions.push(original_version);
    if let Some(shown) = shown_edit_event_id
        && let Some(version) = versions
            .iter_mut()
            .find(|version| !version.is_unable_to_decrypt && version.event_id == shown.as_str())
    {
        version.is_current = true;
    }
    Ok(MessageEditHistoryData { versions })
}

/// Every event that claims to replace [event_id], following the pagination
/// tokens until the homeserver has no more.
async fn replacements(room: &Room, event_id: &EventId) -> HubResult<Vec<TimelineEvent>> {
    let mut events = Vec::new();
    let mut from = None;
    loop {
        let options = RelationsOptions {
            from: from.clone(),
            include_relations: IncludeRelations::RelationsOfType(RelationType::Replacement),
            ..Default::default()
        };
        let page = room
            .relations(event_id.to_owned(), options)
            .await
            .map_err(|error| HubError::sdk("Failed to load the edit history", &error))?;
        events.extend(page.chunk);
        match page.next_batch_token {
            // A token that leads back to the same page would never end.
            Some(next) if from.as_ref() != Some(&next) => from = Some(next),
            _ => return Ok(events),
        }
    }
}

fn timestamp_millis(event: &TimelineEvent) -> u64 {
    event
        .timestamp()
        .map_or(0, |timestamp| timestamp.get().into())
}

fn is_unable_to_decrypt(event: &TimelineEvent) -> bool {
    matches!(event.kind, TimelineEventKind::UnableToDecrypt { .. })
}

fn undecryptable_version(event_id: OwnedEventId, event: &TimelineEvent) -> MessageVersionData {
    MessageVersionData {
        event_id: event_id.to_string(),
        timestamp_millis: timestamp_millis(event),
        body: String::new(),
        formatted_body: None,
        is_unable_to_decrypt: true,
        is_current: false,
    }
}

fn original_version(event: &TimelineEvent, event_id: &EventId) -> HubResult<MessageVersionData> {
    if is_unable_to_decrypt(event) {
        return Ok(undecryptable_version(event_id.to_owned(), event));
    }
    let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(message),
    ))) = event.raw().deserialize()
    else {
        return Err(HubError::invalid("Only messages have an edit history"));
    };
    let reply_fallback = if matches!(message.content.relates_to, Some(Relation::Reply { .. })) {
        RemoveReplyFallback::Yes
    } else {
        RemoveReplyFallback::No
    };
    Ok(version(
        event_id.to_owned(),
        timestamp_millis(event),
        &message.content.msgtype,
        reply_fallback,
    ))
}

/// `None` for events the timeline would not apply as an edit of [original],
/// by the same spec rules the SDK's timeline checks.
fn edit_version(
    original: &TimelineEvent,
    original_id: &EventId,
    edit: &TimelineEvent,
) -> Option<MessageVersionData> {
    let event_id = edit.event_id()?;
    if is_unable_to_decrypt(edit) {
        return is_plausible_undecryptable_edit(original, original_id, edit)
            .then(|| undecryptable_version(event_id, edit));
    }
    check_validity_of_replacement_events(
        original.raw(),
        original.encryption_info().map(AsRef::as_ref),
        edit.raw(),
        edit.encryption_info().map(AsRef::as_ref),
    )
    .ok()?;
    let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(message),
    ))) = edit.raw().deserialize()
    else {
        return None;
    };
    let Some(Relation::Replacement(replacement)) = message.content.relates_to else {
        return None;
    };
    // Edits never carry a reply fallback of their own.
    Some(version(
        event_id,
        timestamp_millis(edit),
        &replacement.new_content.msgtype,
        RemoveReplyFallback::No,
    ))
}

/// An undecryptable edit cannot be validated fully, as its type and new
/// content are encrypted. It is listed as an undecryptable version, never the
/// current one, when what the clear text shows is valid: the sender of the
/// original, a replacement relation to it, and no state key.
fn is_plausible_undecryptable_edit(
    original: &TimelineEvent,
    original_id: &EventId,
    edit: &TimelineEvent,
) -> bool {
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
    let (Ok(original), Ok(edit)) = (
        original.raw().deserialize_as_unchecked::<ClearEvent>(),
        edit.raw().deserialize_as_unchecked::<ClearEvent>(),
    ) else {
        return false;
    };
    let is_replacement = |relation: &Option<ClearRelation>| {
        relation
            .as_ref()
            .is_some_and(|relation| relation.rel_type.as_deref() == Some("m.replace"))
    };
    original.sender == edit.sender
        && original.state_key.is_none()
        && edit.state_key.is_none()
        && !is_replacement(&original.content.relates_to)
        && is_replacement(&edit.content.relates_to)
        && edit
            .content
            .relates_to
            .and_then(|relation| relation.event_id)
            .is_some_and(|target| target == original_id)
}

fn version(
    event_id: OwnedEventId,
    timestamp_millis: u64,
    msgtype: &MessageType,
    reply_fallback: RemoveReplyFallback,
) -> MessageVersionData {
    let (body, formatted) = text_of(msgtype);
    let body = if reply_fallback == RemoveReplyFallback::Yes && is_text_like(msgtype) {
        remove_plain_reply_fallback(body)
    } else {
        body
    };
    MessageVersionData {
        event_id: event_id.to_string(),
        timestamp_millis,
        body: body.to_owned(),
        formatted_body: formatted
            .and_then(html_formatted_body)
            .map(|html| sanitized_message_html(&html, reply_fallback))
            .filter(|html| !is_plain_text_html(html, body)),
        is_unable_to_decrypt: false,
        is_current: false,
    }
}

/// The SDK only strips reply fallbacks from these, as the spec only defines
/// them there.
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
