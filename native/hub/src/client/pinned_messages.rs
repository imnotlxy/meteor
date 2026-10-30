//! Pinned messages (`m.room.pinned_events`): pin/unpin commands and the
//! per-room task that resolves the pinned event ids into messages for the
//! chat banner and the pinned messages page.
//!
//! Resolution relies on the SDK's pinned-events focused timeline, which
//! fetches, decrypts and keeps edits of the pinned events up to date. Until it
//! has loaded an event, the copy in the room's live timeline stands in.

use super::{
    session::current_client,
    timeline::ensure_room_timeline,
    timeline_projection::{room_message_permissions, timeline_item_to_chat_message},
};
use crate::dto::{ChatMessageData, PinnedMessageData, PinnedMessagesData};
use crate::error::{HubError, HubResult};
use futures_util::StreamExt;
use matrix_sdk::{Room, ruma::EventId};
use matrix_sdk_ui::timeline::{RoomExt, TimelineFocus, TimelineItem};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};
use tokio::{spawn, sync::RwLock, task::JoinHandle};

/// Last published pinned messages of a room, for `room_pinned_messages`.
pub(super) type PinnedMessagesCache = Arc<RwLock<Option<PinnedMessagesData>>>;

pub(super) fn pinned_event_id_set(room: &Room) -> HashSet<String> {
    room.pinned_event_ids()
        .unwrap_or_default()
        .iter()
        .map(ToString::to_string)
        .collect()
}

pub async fn pin_room_message(room_id: &str, event_id: &str) -> HubResult<()> {
    let (room, event_id) = pinnable_room_event(room_id, event_id).await?;
    room.pin_event(&event_id)
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to pin message", &error))
}

pub async fn unpin_room_message(room_id: &str, event_id: &str) -> HubResult<()> {
    let (room, event_id) = pinnable_room_event(room_id, event_id).await?;
    room.unpin_event(&event_id)
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to unpin message", &error))
}

pub async fn room_pinned_messages(room_id: &str) -> HubResult<PinnedMessagesData> {
    let room_timeline = ensure_room_timeline(room_id)
        .await
        .ok_or_else(|| "Room timeline is not available".to_owned())?;
    let cached = room_timeline.pinned_messages.read().await.clone();
    match cached {
        Some(pinned_messages) => Ok(pinned_messages),
        None => Ok(project_pinned_messages(
            room_timeline.timeline.room(),
            None,
            &room_timeline.messages,
        )
        .await),
    }
}

/// Fails early without permission so the user gets a clear reason instead of
/// the homeserver's generic `M_FORBIDDEN`.
async fn pinnable_room_event(
    room_id: &str,
    event_id: &str,
) -> HubResult<(Room, matrix_sdk::ruma::OwnedEventId)> {
    let client = current_client().await?;
    let room_id = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id)
        .ok_or_else(|| "Room not found".to_owned())?;
    let event_id = EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))?;
    if !room_message_permissions(&room).await.can_pin {
        return Err("You don't have permission to pin messages in this room".into());
    }
    Ok((room, event_id))
}

/// Publishes the room's pinned messages whenever the pinned list, the power
/// levels, or one of the pinned events changes.
pub(super) fn spawn_pinned_messages_task(
    room: Room,
    live_messages: Arc<RwLock<Vec<ChatMessageData>>>,
    cache: PinnedMessagesCache,
) -> JoinHandle<()> {
    spawn(async move {
        let mut room_info_stream = room.subscribe_info();
        publish(&room, None, &live_messages, &cache).await;

        let pinned_timeline = match room
            .timeline_builder()
            .with_focus(TimelineFocus::PinnedEvents)
            .build()
            .await
        {
            Ok(timeline) => Some(timeline),
            Err(error) => {
                eprintln!(
                    "meteor: failed to load pinned messages of {}: {error}",
                    room.room_id()
                );
                None
            }
        };
        let (mut items, mut pinned_stream) = match &pinned_timeline {
            Some(timeline) => {
                let (items, stream) = timeline.subscribe().await;
                (items, Some(stream))
            }
            None => Default::default(),
        };

        loop {
            let snapshot = items.iter().cloned().collect::<Vec<_>>();
            publish(&room, Some(&snapshot), &live_messages, &cache).await;
            tokio::select! {
                diffs = async {
                    match pinned_stream.as_mut() {
                        Some(stream) => stream.next().await,
                        None => std::future::pending().await,
                    }
                } => match diffs {
                    Some(diffs) => diffs.into_iter().for_each(|diff| diff.apply(&mut items)),
                    None => break,
                },
                room_info = room_info_stream.next() => {
                    if room_info.is_none() {
                        break;
                    }
                }
            }
        }
    })
}

/// `pinned_timeline_items` is `None` until the pinned timeline is built.
async fn publish(
    room: &Room,
    pinned_timeline_items: Option<&[Arc<TimelineItem>]>,
    live_messages: &RwLock<Vec<ChatMessageData>>,
    cache: &PinnedMessagesCache,
) {
    let pinned_messages = project_pinned_messages(room, pinned_timeline_items, live_messages).await;
    {
        let mut cache = cache.write().await;
        if cache.as_ref() == Some(&pinned_messages) {
            return;
        }
        *cache = Some(pinned_messages.clone());
    }
    crate::ffi::events::pinned_messages(&pinned_messages);
}

async fn project_pinned_messages(
    room: &Room,
    pinned_timeline_items: Option<&[Arc<TimelineItem>]>,
    live_messages: &RwLock<Vec<ChatMessageData>>,
) -> PinnedMessagesData {
    let permissions = room_message_permissions(room).await;
    let pinned_event_ids = room
        .pinned_event_ids()
        .unwrap_or_default()
        .iter()
        .map(ToString::to_string)
        .collect::<Vec<_>>();
    let pinned_event_id_set = pinned_event_ids.iter().cloned().collect::<HashSet<_>>();
    let own_user_id = room.own_user_id();
    let loaded = pinned_timeline_items
        .unwrap_or_default()
        .iter()
        .filter_map(|item| {
            let event = item.as_event()?;
            let event_id = event.event_id()?.to_string();
            let pinned = if event.content().is_redacted() {
                PinnedMessageData {
                    event_id: event_id.clone(),
                    message: None,
                    is_redacted: true,
                }
            } else {
                PinnedMessageData {
                    event_id: event_id.clone(),
                    message: timeline_item_to_chat_message(
                        item,
                        permissions,
                        own_user_id,
                        &HashMap::new(),
                        &pinned_event_id_set,
                        false,
                    ),
                    is_redacted: false,
                }
            };
            Some((event_id, pinned))
        })
        .collect::<HashMap<_, _>>();
    let messages = {
        let live_messages = live_messages.read().await;
        resolve_pinned_messages(&pinned_event_ids, &loaded, &live_messages)
    };

    PinnedMessagesData {
        room_id: room.room_id().to_string(),
        can_pin: permissions.can_pin,
        is_loading: pinned_timeline_items.is_none(),
        messages,
    }
}

/// Orders the pinned messages like `m.room.pinned_events`, dropping duplicate
/// ids, and falls back to the live timeline for events the pinned timeline has
/// not resolved (yet).
fn resolve_pinned_messages(
    pinned_event_ids: &[String],
    loaded: &HashMap<String, PinnedMessageData>,
    live_messages: &[ChatMessageData],
) -> Vec<PinnedMessageData> {
    let mut seen = HashSet::new();
    pinned_event_ids
        .iter()
        .filter(|event_id| seen.insert(event_id.as_str()))
        .map(|event_id| {
            if let Some(pinned) = loaded
                .get(event_id)
                .filter(|pinned| pinned.message.is_some() || pinned.is_redacted)
            {
                return pinned.clone();
            }
            let live_message = live_messages
                .iter()
                .find(|message| message.event_id.as_deref() == Some(event_id))
                .map(|message| ChatMessageData {
                    is_pinned: true,
                    ..message.clone()
                });
            PinnedMessageData {
                event_id: event_id.clone(),
                message: live_message,
                is_redacted: false,
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::resolve_pinned_messages;
    use crate::dto::{ChatMessageData, MessagePreviewData, PinnedMessageData};
    use std::collections::HashMap;

    fn message(event_id: &str, body: &str) -> ChatMessageData {
        ChatMessageData {
            id: format!("id-{event_id}"),
            event_id: Some(event_id.to_owned()),
            is_system: false,
            sender_id: "@alice:localhost".to_owned(),
            sender_name: "Alice".to_owned(),
            sender_avatar_url: None,
            body: body.to_owned(),
            room_event: None,
            is_unable_to_decrypt: false,
            formatted_body: None,
            image_source: None,
            image_thumbnail_source: None,
            image_blurhash: None,
            image_width: None,
            image_height: None,
            is_sticker: false,
            is_spoiler: false,
            spoiler_reason: None,
            audio_source: None,
            audio_mime_type: None,
            audio_duration_millis: None,
            audio_size: None,
            audio_waveform: Vec::new(),
            is_voice_message: false,
            file_source: None,
            file_name: None,
            file_mime_type: None,
            file_size: None,
            poll: None,
            timestamp_millis: 0,
            is_me: false,
            can_delete: false,
            can_edit: false,
            can_forward: false,
            is_pinned: false,
            can_pin: true,
            is_edited: false,
            reactions: Vec::new(),
            read_receipt_user_ids: Vec::new(),
            reply_to_event_id: None,
            thread_summary: None,
            send_state: None,
            transaction_id: None,
            preview: MessagePreviewData::Message,
            is_highlighted: false,
        }
    }

    fn loaded(
        event_id: &str,
        message: Option<ChatMessageData>,
        is_redacted: bool,
    ) -> PinnedMessageData {
        PinnedMessageData {
            event_id: event_id.to_owned(),
            message,
            is_redacted,
        }
    }

    fn ids(ids: &[&str]) -> Vec<String> {
        ids.iter().map(|id| (*id).to_owned()).collect()
    }

    #[test]
    fn keeps_pinned_event_order_and_drops_duplicates() {
        let resolved = resolve_pinned_messages(
            &ids(&["$b", "$a", "$b"]),
            &HashMap::new(),
            &[message("$a", "first"), message("$b", "second")],
        );

        let order = resolved
            .iter()
            .map(|pinned| pinned.event_id.as_str())
            .collect::<Vec<_>>();
        assert_eq!(order, ["$b", "$a"]);
    }

    #[test]
    fn prefers_the_pinned_timeline_over_the_live_timeline() {
        let mut edited = message("$a", "edited");
        edited.is_pinned = true;
        let loaded = HashMap::from([("$a".to_owned(), loaded("$a", Some(edited), false))]);

        let resolved =
            resolve_pinned_messages(&ids(&["$a"]), &loaded, &[message("$a", "original")]);

        assert_eq!(
            resolved[0]
                .message
                .as_ref()
                .map(|message| message.body.as_str()),
            Some("edited")
        );
    }

    #[test]
    fn falls_back_to_the_live_timeline_and_marks_it_pinned() {
        let resolved = resolve_pinned_messages(
            &ids(&["$a"]),
            &HashMap::from([("$a".to_owned(), loaded("$a", None, false))]),
            &[message("$a", "live")],
        );

        let message = resolved[0].message.as_ref();
        assert_eq!(message.map(|message| message.body.as_str()), Some("live"));
        assert!(message.is_some_and(|message| message.is_pinned));
    }

    #[test]
    fn reports_redacted_and_unavailable_events_without_a_message() {
        let loaded = HashMap::from([("$gone".to_owned(), loaded("$gone", None, true))]);

        let resolved = resolve_pinned_messages(
            &ids(&["$gone", "$missing"]),
            &loaded,
            &[message("$gone", "stale live copy")],
        );

        assert!(resolved[0].is_redacted && resolved[0].message.is_none());
        assert!(!resolved[1].is_redacted && resolved[1].message.is_none());
    }
}
