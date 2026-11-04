//! Projecting timeline items and their diffs into the shown messages.

use super::reconnect::InheritedMessageIds;
use crate::client::{
    timeline::highlights::Highlights,
    timeline::projection::{
        RoomMessagePermissions, timeline_item_is_visible_message, timeline_item_to_chat_message,
    },
    timeline::read_markers::ReadBoundary,
    timeline::snapshot::MessageListDiff,
};
use crate::dto::ChatMessageData;
use eyeball_im::VectorDiff;
use matrix_sdk::ruma::UserId;
use matrix_sdk_ui::timeline::TimelineItem;
use std::{collections::HashSet, sync::Arc};

/// The items a diff batch adds or replaces.
pub(super) fn timeline_diff_items(
    diffs: &[VectorDiff<Arc<TimelineItem>>],
) -> impl Iterator<Item = &TimelineItem> {
    diffs
        .iter()
        .flat_map(|diff| match diff {
            VectorDiff::Append { values } | VectorDiff::Reset { values } => {
                values.iter().collect::<Vec<_>>()
            }
            VectorDiff::PushFront { value }
            | VectorDiff::PushBack { value }
            | VectorDiff::Insert { value, .. }
            | VectorDiff::Set { value, .. } => vec![value],
            VectorDiff::Clear
            | VectorDiff::PopFront
            | VectorDiff::PopBack
            | VectorDiff::Remove { .. }
            | VectorDiff::Truncate { .. } => Vec::new(),
        })
        .map(AsRef::as_ref)
}

/// Applies timeline diffs to both the raw `items` and the visible `messages`
/// list in lock-step, returning the position-based edits to replay onto the
/// published snapshot.
///
/// Maintaining `messages` incrementally avoids rebuilding the entire
/// `Vec<ChatMessageData>` on every diff batch. The invariant
/// `messages.len() == visible_message_count(items)` holds because
/// `timeline_item_to_chat_message` yields `Some` exactly for items that
/// `timeline_item_is_visible_message` accepts.
pub(super) fn apply_timeline_diffs(
    items: &mut Vec<Arc<TimelineItem>>,
    messages: &mut Vec<ChatMessageData>,
    diffs: Vec<VectorDiff<Arc<TimelineItem>>>,
    projection: &MessageProjection<'_>,
) -> Vec<MessageListDiff> {
    let mut message_diffs = Vec::new();
    let to_message = |item: &Arc<TimelineItem>| projection.message(item);

    for diff in diffs {
        match diff {
            VectorDiff::Append { values } => {
                let index = messages.len();
                let appended = values.iter().filter_map(to_message).collect::<Vec<_>>();
                items.extend(values);
                if !appended.is_empty() {
                    messages.extend(appended.iter().cloned());
                    message_diffs.push(MessageListDiff::Insert {
                        index,
                        messages: appended,
                    });
                }
            }
            VectorDiff::Clear => {
                if !items.is_empty() {
                    message_diffs.push(MessageListDiff::Clear);
                }
                items.clear();
                messages.clear();
            }
            VectorDiff::PushFront { value } => {
                let message = to_message(&value);
                items.insert(0, value);
                if let Some(message) = message {
                    messages.insert(0, message.clone());
                    message_diffs.push(MessageListDiff::Insert {
                        index: 0,
                        messages: vec![message],
                    });
                }
            }
            VectorDiff::PushBack { value } => {
                let index = messages.len();
                let message = to_message(&value);
                items.push(value);
                if let Some(message) = message {
                    messages.push(message.clone());
                    message_diffs.push(MessageListDiff::Insert {
                        index,
                        messages: vec![message],
                    });
                }
            }
            VectorDiff::PopFront => {
                if !items.is_empty() {
                    if timeline_item_is_visible_message(&items[0]) {
                        messages.remove(0);
                        message_diffs.push(MessageListDiff::Remove { index: 0 });
                    }
                    items.remove(0);
                }
            }
            VectorDiff::PopBack => {
                if let Some(last_item) = items.last()
                    && timeline_item_is_visible_message(last_item)
                {
                    let index = messages.len().saturating_sub(1);
                    messages.pop();
                    message_diffs.push(MessageListDiff::Remove { index });
                }
                items.pop();
            }
            VectorDiff::Insert { index, value } => {
                if index <= items.len() {
                    let message_index = visible_message_count_before(items, messages, index);
                    let message = to_message(&value);
                    items.insert(index, value);
                    if let Some(message) = message {
                        messages.insert(message_index, message.clone());
                        message_diffs.push(MessageListDiff::Insert {
                            index: message_index,
                            messages: vec![message],
                        });
                    }
                }
            }
            VectorDiff::Set { index, value } => {
                if index < items.len() {
                    let message_index = visible_message_count_before(items, messages, index);
                    // The shown message already is the old item's projection:
                    // whatever else it depends on changes only together with a
                    // full reprojection.
                    let was_visible = timeline_item_is_visible_message(&items[index]);
                    let next_message = to_message(&value);
                    items[index] = value;
                    match (was_visible, next_message) {
                        (true, Some(next)) if messages[message_index] != next => {
                            messages[message_index] = next.clone();
                            message_diffs.push(MessageListDiff::Set {
                                index: message_index,
                                message: Box::new(next),
                            });
                        }
                        (true, None) => {
                            messages.remove(message_index);
                            message_diffs.push(MessageListDiff::Remove {
                                index: message_index,
                            });
                        }
                        (false, Some(next)) => {
                            messages.insert(message_index, next.clone());
                            message_diffs.push(MessageListDiff::Insert {
                                index: message_index,
                                messages: vec![next],
                            });
                        }
                        _ => {}
                    }
                }
            }
            VectorDiff::Remove { index } => {
                if index < items.len() {
                    let message_index = visible_message_count_before(items, messages, index);
                    if timeline_item_is_visible_message(&items[index]) {
                        messages.remove(message_index);
                        message_diffs.push(MessageListDiff::Remove {
                            index: message_index,
                        });
                    }
                    items.remove(index);
                }
            }
            VectorDiff::Truncate { length } => {
                if length < items.len() {
                    let new_message_length = visible_message_count_before(items, messages, length);
                    if new_message_length < messages.len() {
                        messages.truncate(new_message_length);
                        message_diffs.push(MessageListDiff::Truncate {
                            length: new_message_length,
                        });
                    }
                    items.truncate(length);
                }
            }
            VectorDiff::Reset { values } => {
                *items = values.into_iter().collect();
                *messages = timeline_items_to_chat_messages(items, projection);
                message_diffs.push(MessageListDiff::Reset(messages.clone()));
            }
        }
    }

    message_diffs
}

pub(super) fn timeline_items_to_chat_messages(
    items: &[Arc<TimelineItem>],
    projection: &MessageProjection<'_>,
) -> Vec<ChatMessageData> {
    items
        .iter()
        .filter_map(|item| projection.message(item))
        .collect()
}

/// The index among the shown `items`' messages of the oldest unread one: the
/// first from `boundary` on that someone else sent. `None` when nothing
/// unread follows it.
///
/// The SDK's own read marker item is not used: when a backwards pagination
/// loads the `fully_read` event behind messages the timeline already held,
/// the SDK places its marker in front of those, as if they were unread, and
/// never moves it back.
pub(super) fn read_marker_message_index(
    items: &[Arc<TimelineItem>],
    boundary: &ReadBoundary,
    own_user_id: &UserId,
) -> Option<usize> {
    let mut messages_before = 0;
    let mut passed_boundary = false;
    for item in items {
        let event = item.as_event();
        let event_id = event.and_then(|event| event.event_id());
        if let ReadBoundary::From(first) = boundary
            && event_id == Some(first)
        {
            passed_boundary = true;
        }
        if timeline_item_is_visible_message(item) {
            if passed_boundary && event.is_some_and(|event| event.sender() != own_user_id) {
                return Some(messages_before);
            }
            messages_before += 1;
        }
        if let ReadBoundary::After(fully_read) = boundary
            && event_id == Some(fully_read)
        {
            passed_boundary = true;
        }
    }
    None
}

/// Room and timeline state every projected message depends on.
pub(super) struct MessageProjection<'a> {
    pub(super) permissions: RoomMessagePermissions,
    pub(super) own_user_id: &'a UserId,
    pub(super) pinned_event_ids: &'a HashSet<String>,
    pub(super) send_queue_paused: bool,
    pub(super) inherited_ids: &'a InheritedMessageIds,
    pub(super) highlights: &'a Highlights,
}

impl MessageProjection<'_> {
    fn message(&self, item: &TimelineItem) -> Option<ChatMessageData> {
        let mut message = timeline_item_to_chat_message(
            item,
            self.permissions,
            self.own_user_id,
            self.pinned_event_ids,
            self.send_queue_paused,
        )?;
        message.is_highlighted = item
            .as_event()
            .is_some_and(|event| self.highlights.is_highlighted(event));
        Some(self.inherited_ids.apply(message))
    }
}

fn visible_message_count(items: &[Arc<TimelineItem>]) -> usize {
    items
        .iter()
        .filter(|item| timeline_item_is_visible_message(item))
        .count()
}

/// Counts from whichever end is closer: receipts and new messages change the
/// newest items, so most diffs land near the end of a long timeline.
fn visible_message_count_before(
    items: &[Arc<TimelineItem>],
    messages: &[ChatMessageData],
    index: usize,
) -> usize {
    let index = index.min(items.len());
    if index <= items.len() / 2 {
        visible_message_count(&items[..index])
    } else {
        messages.len() - visible_message_count(&items[index..])
    }
}

#[cfg(test)]
mod tests {
    use super::{
        ChatMessageData, MessageListDiff, MessageProjection, apply_timeline_diffs,
        read_marker_message_index, timeline_items_to_chat_messages,
    };
    use crate::client::{
        messages::pinned::pinned_event_id_set,
        testing::homeserver::{
            ROOM_ID, synced_client, synced_client_with_room_account_data, text_event,
        },
        timeline::highlights::Highlights,
        timeline::projection::room_message_permissions,
        timeline::read_markers::ReadBoundary::After,
        timeline::snapshot,
        timeline::{reconnect::InheritedMessageIds, track_live_timeline_for_test},
    };
    use eyeball_im::VectorDiff;
    use matrix_sdk::ruma::{RoomId, event_id};
    use matrix_sdk_ui::timeline::RoomExt;
    use serde_json::json;

    /// Diffs at both ends and in the middle of a timeline that interleaves
    /// shown messages with hidden items (day dividers, the timeline start)
    /// land on the same messages a full projection yields.
    #[tokio::test(flavor = "current_thread")]
    async fn diffs_anywhere_keep_the_messages_in_step_with_the_items() {
        let day = 24 * 60 * 60 * 1000;
        let events = (0..40u64)
            .map(|i| text_event(&format!("${i}"), &format!("message {i}"), i / 8 * day + i))
            .collect();
        let client = synced_client(events, || json!({ "chunk": [], "start": "p0" })).await;
        let Some(room) = RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            panic!("the synced room is missing");
        };
        let Ok(timeline) = room.timeline_builder().build().await else {
            panic!("building the timeline failed");
        };
        while !timeline
            .paginate_backwards(20)
            .await
            .is_ok_and(|start| start)
        {}
        let (items, _stream) = timeline.subscribe().await;
        let mut items = items.into_iter().collect::<Vec<_>>();
        let pinned_event_ids = pinned_event_id_set(&room);
        let inherited_ids = InheritedMessageIds::default();
        let projection = MessageProjection {
            permissions: room_message_permissions(&room).await,
            own_user_id: room.own_user_id(),
            pinned_event_ids: &pinned_event_ids,
            send_queue_paused: false,
            inherited_ids: &inherited_ids,
            highlights: &Highlights::default(),
        };
        let mut messages = timeline_items_to_chat_messages(&items, &projection);
        assert_eq!(messages.len(), 40);
        assert!(items.len() > messages.len());

        let hidden = items
            .iter()
            .position(|item| item.as_event().is_none())
            .unwrap_or_default();
        let last = items.len() - 1;
        let middle = last / 2;
        let mut diffs = (0..items.len())
            .map(|index| VectorDiff::Set {
                index,
                value: items[index].clone(),
            })
            .collect::<Vec<_>>();
        diffs.extend([
            VectorDiff::Set {
                index: last,
                value: items[hidden].clone(),
            },
            VectorDiff::Set {
                index: hidden,
                value: items[middle].clone(),
            },
            VectorDiff::Remove { index: last - 1 },
            VectorDiff::Insert {
                index: middle + 3,
                value: items[2].clone(),
            },
            VectorDiff::Remove { index: 3 },
            VectorDiff::Truncate { length: last - 4 },
        ]);
        let mut replayed = messages.clone();
        for diff in diffs {
            let emitted = apply_timeline_diffs(&mut items, &mut messages, vec![diff], &projection);
            for message_diff in emitted {
                replay(&mut replayed, message_diff);
            }
            let projected = timeline_items_to_chat_messages(&items, &projection);
            assert!(
                messages == projected,
                "the messages left the items' projection"
            );
            assert!(
                replayed == projected,
                "the emitted diffs left the projection"
            );
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn the_read_marker_points_past_hidden_items_and_own_messages_at_the_oldest_unread_one() {
        let room = room_read_up_to(&["$2"], 0..6, &["$3"], || json!({ "chunk": [] })).await;
        let Ok(timeline) = room.timeline_builder().build().await else {
            panic!("building the timeline failed");
        };
        let (items, _stream) = timeline.subscribe().await;
        let items = items.into_iter().collect::<Vec<_>>();
        assert!(items.iter().any(|item| item.is_date_divider()));
        let me = room.own_user_id();

        assert_eq!(
            read_marker_message_index(&items, &After(event_id!("$2").to_owned()), me),
            Some(4)
        );
        assert_eq!(
            read_marker_message_index(&items, &After(event_id!("$0").to_owned()), me),
            Some(1)
        );
        assert_eq!(
            read_marker_message_index(&items, &After(event_id!("$5").to_owned()), me),
            None
        );
        assert_eq!(
            read_marker_message_index(&items, &After(event_id!("$unloaded").to_owned()), me),
            None
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn the_published_snapshot_keeps_the_read_marker() {
        let room = room_read_up_to(&["$2"], 0..6, &[], || json!({ "chunk": [] })).await;
        let _room_timeline = track_live_timeline_for_test(&room).await;

        let Some(snapshot) = snapshot::current(ROOM_ID) else {
            panic!("no snapshot was published");
        };
        assert_eq!(snapshot.items.len(), 6);
        assert_eq!(snapshot.read_marker_index, Some(3));
        let oldest_unread = String::from_utf8_lossy(&snapshot.items[3].encoded);
        assert!(oldest_unread.contains("message 3"));
    }

    /// The SDK's own marker would land in front of the messages the
    /// timeline held before the page, after the last one paginated.
    #[tokio::test(flavor = "current_thread")]
    async fn the_read_marker_stays_on_the_oldest_unread_message_when_a_page_loads_the_fully_read_one()
     {
        let older = || {
            let mut chunk = (0..40u64).map(other_message).collect::<Vec<_>>();
            chunk.reverse();
            json!({ "chunk": chunk, "start": "p0" })
        };
        let room = room_read_up_to(&["$2"], 40..46, &[], older).await;
        let room_timeline = track_live_timeline_for_test(&room).await;
        let marker = || snapshot::current(ROOM_ID).and_then(|s| s.read_marker_index);
        assert_eq!(marker(), None);

        if let Err(error) = room_timeline.timeline.paginate_backwards(100).await {
            panic!("paginating failed: {error:?}");
        }
        room_timeline.flush_projection().await;

        let Some(snapshot) = snapshot::current(ROOM_ID) else {
            panic!("no snapshot was published");
        };
        assert_eq!(snapshot.items.len(), 46);
        assert_eq!(marker(), Some(3));
        let oldest_unread = String::from_utf8_lossy(&snapshot.items[3].encoded);
        assert!(oldest_unread.contains("message 3"));
    }

    const DAY_MILLIS: u64 = 24 * 60 * 60 * 1000;

    /// Message `i` of someone else, a day after the first three.
    fn other_message(i: u64) -> serde_json::Value {
        let mut event = text_event(
            &format!("${i}"),
            &format!("message {i}"),
            i / 3 * DAY_MILLIS + i,
        );
        event["sender"] = json!("@other:localhost");
        event
    }

    /// A room synced with `messages` of someone else, except `own` ones,
    /// whose `m.fully_read` names `fully_read`; `older` answers paginations.
    async fn room_read_up_to(
        fully_read: &[&str],
        messages: std::ops::Range<u64>,
        own: &[&str],
        older: impl Fn() -> serde_json::Value + Send + Sync + 'static,
    ) -> matrix_sdk::Room {
        let events = messages
            .map(|i| {
                let mut event = other_message(i);
                if own.contains(&event["event_id"].as_str().unwrap_or_default()) {
                    event["sender"] = json!("@me:localhost");
                }
                event
            })
            .collect();
        let fully_read = fully_read
            .iter()
            .map(|event_id| json!({ "type": "m.fully_read", "content": { "event_id": event_id } }))
            .collect();
        let client = synced_client_with_room_account_data(events, fully_read, older).await;
        match RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        {
            Some(room) => room,
            None => panic!("the synced room is missing"),
        }
    }

    fn replay(messages: &mut Vec<ChatMessageData>, diff: MessageListDiff) {
        match diff {
            MessageListDiff::Reset(reset) => *messages = reset,
            MessageListDiff::Clear => messages.clear(),
            MessageListDiff::Insert {
                index,
                messages: inserted,
            } => {
                messages.splice(index..index, inserted);
            }
            MessageListDiff::Set { index, message } => messages[index] = *message,
            MessageListDiff::Remove { index } => {
                messages.remove(index);
            }
            MessageListDiff::Truncate { length } => messages.truncate(length),
        }
    }
}
