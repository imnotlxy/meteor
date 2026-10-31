//! Projecting timeline items and their diffs into the shown messages.

use super::reconnect::InheritedMessageIds;
use crate::client::{
    timeline_projection::{
        PollResultData, RoomMessagePermissions, poll_results_from_timeline_items,
        timeline_item_is_poll_related, timeline_item_is_visible_message,
        timeline_item_to_chat_message,
    },
    timeline_snapshot::MessageListDiff,
};
use crate::dto::ChatMessageData;
use eyeball_im::VectorDiff;
use matrix_sdk::ruma::UserId;
use matrix_sdk_ui::timeline::TimelineItem;
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};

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
    let mut should_rebuild_for_poll_update = false;
    let to_message = |item: &Arc<TimelineItem>| projection.message(item, &HashMap::new());

    for diff in diffs {
        match diff {
            VectorDiff::Append { values } => {
                let index = messages.len();
                let appended = values
                    .iter()
                    .filter_map(|item| {
                        should_rebuild_for_poll_update |= timeline_item_is_poll_related(item);
                        to_message(item)
                    })
                    .collect::<Vec<_>>();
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
                should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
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
                should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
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
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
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
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&items[index]);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                    let previous_message = to_message(&items[index]);
                    let next_message = to_message(&value);
                    items[index] = value;
                    match (previous_message, next_message) {
                        (Some(previous), Some(next)) if previous != next => {
                            messages[message_index] = next.clone();
                            message_diffs.push(MessageListDiff::Set {
                                index: message_index,
                                message: Box::new(next),
                            });
                        }
                        (Some(_), None) => {
                            messages.remove(message_index);
                            message_diffs.push(MessageListDiff::Remove {
                                index: message_index,
                            });
                        }
                        (None, Some(next)) => {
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
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&items[index]);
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
                    let new_message_length = visible_message_count_before(items, length);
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

    if should_rebuild_for_poll_update {
        let rebuilt_messages = timeline_items_to_chat_messages(items, projection);
        if rebuilt_messages != *messages {
            *messages = rebuilt_messages.clone();
            return vec![MessageListDiff::Reset(rebuilt_messages)];
        }
    }

    message_diffs
}

pub(super) fn timeline_items_to_chat_messages(
    items: &[Arc<TimelineItem>],
    projection: &MessageProjection<'_>,
) -> Vec<ChatMessageData> {
    let poll_results = poll_results_from_timeline_items(items);
    items
        .iter()
        .filter_map(|item| projection.message(item, &poll_results))
        .collect()
}

/// Room and timeline state every projected message depends on.
pub(super) struct MessageProjection<'a> {
    pub(super) permissions: RoomMessagePermissions,
    pub(super) own_user_id: &'a UserId,
    pub(super) pinned_event_ids: &'a HashSet<String>,
    pub(super) send_queue_paused: bool,
    pub(super) inherited_ids: &'a InheritedMessageIds,
}

impl MessageProjection<'_> {
    fn message(
        &self,
        item: &TimelineItem,
        poll_results: &HashMap<String, PollResultData>,
    ) -> Option<ChatMessageData> {
        timeline_item_to_chat_message(
            item,
            self.permissions,
            self.own_user_id,
            poll_results,
            self.pinned_event_ids,
            self.send_queue_paused,
        )
        .map(|message| self.inherited_ids.apply(message))
    }
}

fn visible_message_count(items: &[Arc<TimelineItem>]) -> usize {
    items
        .iter()
        .filter(|item| timeline_item_is_visible_message(item))
        .count()
}

fn visible_message_count_before(items: &[Arc<TimelineItem>], index: usize) -> usize {
    visible_message_count(&items[..index.min(items.len())])
}
