//! Room timeline lifecycle, subscriptions, incremental diffs, decryption, and pagination.

use super::{
    rooms::{push_room_list_update, push_room_summary_update},
    session::current_client,
    timeline_projection::{
        RoomMessagePermissions, poll_results_from_timeline_items, room_message_permissions,
        timeline_item_is_poll_related, timeline_item_is_visible_message,
        timeline_item_to_chat_message,
    },
};
use crate::signals::{ChatMessageData, ChatMessagesDiffKind, ChatMessagesDiffResponse};
use eyeball_im::VectorDiff;
use futures_util::{
    StreamExt,
    future::{BoxFuture, FutureExt, Shared},
};
use matrix_sdk::ruma::UserId;
use matrix_sdk_ui::timeline::{Timeline, TimelineItem, TimelineReadReceiptTracking};
use once_cell::sync::Lazy;
use rinf::RustSignal;
use std::{
    collections::{BTreeSet, HashMap},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::{spawn, sync::RwLock, task::JoinHandle};

static ROOM_TIMELINES: Lazy<RwLock<HashMap<String, RoomTimelineEntry>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));
static IS_RETRYING_TIMELINE_DECRYPTION: AtomicBool = AtomicBool::new(false);

pub(super) struct RoomTimelineState {
    pub(super) timeline: Arc<Timeline>,
    pub(super) messages: Arc<RwLock<Vec<ChatMessageData>>>,
    unable_to_decrypt_session_ids: Arc<RwLock<Vec<String>>>,
    pub(super) reached_start: AtomicBool,
    pub(super) is_paginating_backwards: AtomicBool,
    subscription: JoinHandle<()>,
}

impl Drop for RoomTimelineState {
    fn drop(&mut self) {
        self.subscription.abort();
    }
}

enum RoomTimelineEntry {
    Ready(Arc<RoomTimelineState>),
    Creating(Shared<BoxFuture<'static, Option<Arc<RoomTimelineState>>>>),
}

pub(super) async fn cached_last_message(room_id: &str) -> Option<ChatMessageData> {
    let timeline = {
        let timelines = ROOM_TIMELINES.read().await;
        match timelines.get(room_id) {
            Some(RoomTimelineEntry::Ready(timeline)) => Some(timeline.clone()),
            _ => None,
        }
    }?;
    timeline.messages.read().await.last().cloned()
}

pub(super) async fn clear_room_timelines() {
    let mut timelines = ROOM_TIMELINES.write().await;
    for timeline in timelines.drain().filter_map(|(_, entry)| match entry {
        RoomTimelineEntry::Ready(timeline) => Some(timeline),
        RoomTimelineEntry::Creating(_) => None,
    }) {
        timeline.subscription.abort();
    }
}

pub(super) async fn remove_room_timeline(room_id: &str) {
    let entry = {
        let mut timelines = ROOM_TIMELINES.write().await;
        timelines.remove(room_id)
    };

    if let Some(RoomTimelineEntry::Ready(timeline)) = entry {
        timeline.subscription.abort();
    }
}

pub(super) async fn ensure_room_timeline(room_id: &str) -> Option<Arc<RoomTimelineState>> {
    let room_id = room_id.to_owned();
    let creation = {
        let mut timelines = ROOM_TIMELINES.write().await;
        match timelines.get(&room_id) {
            Some(RoomTimelineEntry::Ready(timeline)) => return Some(timeline.clone()),
            Some(RoomTimelineEntry::Creating(creation)) => creation.clone(),
            None => {
                let creation = create_room_timeline(room_id.clone()).boxed().shared();
                timelines.insert(
                    room_id.clone(),
                    RoomTimelineEntry::Creating(creation.clone()),
                );
                creation
            }
        }
    };

    let timeline = creation.await;

    let mut timelines = ROOM_TIMELINES.write().await;
    match timelines.get(&room_id) {
        Some(RoomTimelineEntry::Ready(existing)) => Some(existing.clone()),
        Some(RoomTimelineEntry::Creating(_)) => {
            if let Some(timeline) = timeline {
                timelines.insert(room_id, RoomTimelineEntry::Ready(timeline.clone()));
                Some(timeline)
            } else {
                timelines.remove(&room_id);
                None
            }
        }
        None => timeline,
    }
}

async fn create_room_timeline(room_id: String) -> Option<Arc<RoomTimelineState>> {
    let client = current_client().await.ok()?;

    let room_id_parsed = match matrix_sdk::ruma::RoomId::parse(&room_id) {
        Ok(id) => id,
        Err(_) => return None,
    };

    let room = client.get_room(&room_id_parsed)?;

    let timeline = Arc::new(
        matrix_sdk_ui::timeline::RoomExt::timeline_builder(&room)
            .track_read_marker_and_receipts(TimelineReadReceiptTracking::MessageLikeEvents)
            .build()
            .await
            .ok()?,
    );
    let (initial_items, mut timeline_stream) = timeline.subscribe().await;
    let mut items = initial_items.into_iter().collect::<Vec<_>>();
    let permissions = room_message_permissions(&room).await;
    let own_user_id = room.own_user_id().to_owned();
    let messages = Arc::new(RwLock::new(timeline_items_to_chat_messages(
        &items,
        permissions,
        &own_user_id,
    )));
    let unable_to_decrypt_session_ids = Arc::new(RwLock::new(
        timeline_items_to_unable_to_decrypt_session_ids(&items),
    ));
    let stream_messages = messages.clone();
    let stream_unable_to_decrypt_session_ids = unable_to_decrypt_session_ids.clone();
    let stream_room = room.clone();
    let stream_room_id = room_id.clone();
    let stream_own_user_id = own_user_id.clone();

    let subscription = spawn(async move {
        while let Some(diffs) = timeline_stream.next().await {
            let permissions = room_message_permissions(&stream_room).await;
            let message_diffs = {
                let mut messages = stream_messages.write().await;
                apply_timeline_diffs(
                    &stream_room_id,
                    &mut items,
                    &mut messages,
                    diffs,
                    Vec::new(),
                    permissions,
                    &stream_own_user_id,
                )
            };
            {
                let mut unable_to_decrypt_session_ids =
                    stream_unable_to_decrypt_session_ids.write().await;
                *unable_to_decrypt_session_ids =
                    timeline_items_to_unable_to_decrypt_session_ids(&items);
            }

            for diff in coalesce_message_diffs(message_diffs) {
                diff.send_signal_to_dart();
            }

            push_room_summary_update(&stream_room_id).await;
        }
    });

    Some(Arc::new(RoomTimelineState {
        timeline,
        messages,
        unable_to_decrypt_session_ids,
        reached_start: AtomicBool::new(false),
        is_paginating_backwards: AtomicBool::new(false),
        subscription,
    }))
}

/// Applies timeline diffs to both the raw `items` and the visible `messages`
/// snapshot in lock-step, returning the incremental diffs to forward to Dart.
///
/// Maintaining `messages` incrementally avoids rebuilding the entire
/// `Vec<ChatMessageData>` on every diff batch. The invariant
/// `messages.len() == visible_message_count(items)` holds because
/// `timeline_item_to_chat_message` yields `Some` exactly for items that
/// `timeline_item_is_visible_message` accepts.
fn apply_timeline_diffs(
    room_id: &str,
    items: &mut Vec<Arc<TimelineItem>>,
    messages: &mut Vec<ChatMessageData>,
    diffs: Vec<VectorDiff<Arc<TimelineItem>>>,
    typing_users: Vec<String>,
    permissions: RoomMessagePermissions,
    own_user_id: &UserId,
) -> Vec<ChatMessagesDiffResponse> {
    let mut message_diffs = Vec::new();
    let mut should_rebuild_for_poll_update = false;

    for diff in diffs {
        match diff {
            VectorDiff::Append { values } => {
                let index = messages.len() as u32;
                let appended = values
                    .iter()
                    .filter_map(|item| {
                        should_rebuild_for_poll_update |= timeline_item_is_poll_related(item);
                        timeline_item_to_chat_message(
                            item,
                            permissions,
                            own_user_id,
                            &HashMap::new(),
                        )
                    })
                    .collect::<Vec<_>>();
                items.extend(values);
                if !appended.is_empty() {
                    messages.extend(appended.iter().cloned());
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Append,
                        index,
                        0,
                        appended,
                        &typing_users,
                    ));
                }
            }
            VectorDiff::Clear => {
                if !items.is_empty() {
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Clear,
                        0,
                        0,
                        Vec::new(),
                        &typing_users,
                    ));
                }
                items.clear();
                messages.clear();
            }
            VectorDiff::PushFront { value } => {
                should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                let message = timeline_item_to_chat_message(
                    &value,
                    permissions,
                    own_user_id,
                    &HashMap::new(),
                );
                items.insert(0, value);
                if let Some(message) = message {
                    messages.insert(0, message.clone());
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Prepend,
                        0,
                        0,
                        vec![message],
                        &typing_users,
                    ));
                }
            }
            VectorDiff::PushBack { value } => {
                let index = messages.len() as u32;
                should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                let message = timeline_item_to_chat_message(
                    &value,
                    permissions,
                    own_user_id,
                    &HashMap::new(),
                );
                items.push(value);
                if let Some(message) = message {
                    messages.push(message.clone());
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Append,
                        index,
                        0,
                        vec![message],
                        &typing_users,
                    ));
                }
            }
            VectorDiff::PopFront => {
                if !items.is_empty() {
                    if timeline_item_is_visible_message(&items[0]) {
                        messages.remove(0);
                        message_diffs.push(chat_messages_diff(
                            room_id,
                            ChatMessagesDiffKind::Remove,
                            0,
                            1,
                            Vec::new(),
                            &typing_users,
                        ));
                    }
                    items.remove(0);
                }
            }
            VectorDiff::PopBack => {
                if let Some(last_item) = items.last()
                    && timeline_item_is_visible_message(last_item)
                {
                    let index = messages.len().saturating_sub(1) as u32;
                    messages.pop();
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Remove,
                        index,
                        1,
                        Vec::new(),
                        &typing_users,
                    ));
                }
                items.pop();
            }
            VectorDiff::Insert { index, value } => {
                if index <= items.len() {
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                    let message = timeline_item_to_chat_message(
                        &value,
                        permissions,
                        own_user_id,
                        &HashMap::new(),
                    );
                    items.insert(index, value);
                    if let Some(message) = message {
                        messages.insert(message_index, message.clone());
                        message_diffs.push(chat_messages_diff(
                            room_id,
                            ChatMessagesDiffKind::Insert,
                            message_index as u32,
                            0,
                            vec![message],
                            &typing_users,
                        ));
                    }
                }
            }
            VectorDiff::Set { index, value } => {
                if index < items.len() {
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&items[index]);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                    let previous_message = timeline_item_to_chat_message(
                        &items[index],
                        permissions,
                        own_user_id,
                        &HashMap::new(),
                    );
                    let next_message = timeline_item_to_chat_message(
                        &value,
                        permissions,
                        own_user_id,
                        &HashMap::new(),
                    );
                    items[index] = value;
                    match (previous_message, next_message) {
                        (Some(previous), Some(next)) if previous != next => {
                            messages[message_index] = next.clone();
                            message_diffs.push(chat_messages_diff(
                                room_id,
                                ChatMessagesDiffKind::Set,
                                message_index as u32,
                                1,
                                vec![next],
                                &typing_users,
                            ));
                        }
                        (Some(_), None) => {
                            messages.remove(message_index);
                            message_diffs.push(chat_messages_diff(
                                room_id,
                                ChatMessagesDiffKind::Remove,
                                message_index as u32,
                                1,
                                Vec::new(),
                                &typing_users,
                            ));
                        }
                        (None, Some(next)) => {
                            messages.insert(message_index, next.clone());
                            message_diffs.push(chat_messages_diff(
                                room_id,
                                ChatMessagesDiffKind::Insert,
                                message_index as u32,
                                0,
                                vec![next],
                                &typing_users,
                            ));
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
                        message_diffs.push(chat_messages_diff(
                            room_id,
                            ChatMessagesDiffKind::Remove,
                            message_index as u32,
                            1,
                            Vec::new(),
                            &typing_users,
                        ));
                    }
                    items.remove(index);
                }
            }
            VectorDiff::Truncate { length } => {
                if length < items.len() {
                    let new_message_length = visible_message_count_before(items, length);
                    if new_message_length < messages.len() {
                        messages.truncate(new_message_length);
                        message_diffs.push(chat_messages_diff(
                            room_id,
                            ChatMessagesDiffKind::Truncate,
                            0,
                            new_message_length as u32,
                            Vec::new(),
                            &typing_users,
                        ));
                    }
                    items.truncate(length);
                }
            }
            VectorDiff::Reset { values } => {
                *items = values.into_iter().collect();
                *messages = timeline_items_to_chat_messages(items, permissions, own_user_id);
                message_diffs.push(chat_messages_diff(
                    room_id,
                    ChatMessagesDiffKind::Reset,
                    0,
                    0,
                    messages.clone(),
                    &typing_users,
                ));
            }
        }
    }

    if should_rebuild_for_poll_update {
        let rebuilt_messages = timeline_items_to_chat_messages(items, permissions, own_user_id);
        if rebuilt_messages != *messages {
            *messages = rebuilt_messages.clone();
            return vec![chat_messages_diff(
                room_id,
                ChatMessagesDiffKind::Reset,
                0,
                0,
                rebuilt_messages,
                &typing_users,
            )];
        }
    }

    message_diffs
}

/// Merges runs of adjacent insertions/appends into a single diff.
///
/// Back-pagination arrives as one `Insert` per event; forwarding each one as
/// its own signal makes Dart rebuild the message list once per event. Every
/// merged diff yields the same final list as applying the run one by one.
fn coalesce_message_diffs(diffs: Vec<ChatMessagesDiffResponse>) -> Vec<ChatMessagesDiffResponse> {
    let mut merged: Vec<ChatMessagesDiffResponse> = Vec::with_capacity(diffs.len());
    for diff in diffs {
        let was_merged = merged
            .last_mut()
            .is_some_and(|previous| try_merge_message_diff(previous, &diff));
        if !was_merged {
            merged.push(diff);
        }
    }
    for diff in &mut merged {
        if matches!(diff.kind, ChatMessagesDiffKind::Insert) && diff.index == 0 {
            diff.kind = ChatMessagesDiffKind::Prepend;
        }
    }
    merged
}

fn try_merge_message_diff(
    previous: &mut ChatMessagesDiffResponse,
    next: &ChatMessagesDiffResponse,
) -> bool {
    use ChatMessagesDiffKind::{Append, Insert, Prepend};

    if previous.room_id != next.room_id || previous.typing_users != next.typing_users {
        return false;
    }

    match (&previous.kind, &next.kind) {
        (Append, Append) => {
            previous.messages.extend(next.messages.iter().cloned());
            true
        }
        (Insert | Prepend, Insert | Prepend) => {
            let previous_end = previous.index + previous.messages.len() as u32;
            if next.index < previous.index || next.index > previous_end {
                return false;
            }
            let position = (next.index - previous.index) as usize;
            previous
                .messages
                .splice(position..position, next.messages.iter().cloned());
            previous.kind = Insert;
            true
        }
        _ => false,
    }
}

fn timeline_items_to_chat_messages(
    items: &[Arc<TimelineItem>],
    permissions: RoomMessagePermissions,
    own_user_id: &UserId,
) -> Vec<ChatMessageData> {
    let poll_results = poll_results_from_timeline_items(items);
    items
        .iter()
        .filter_map(|item| {
            timeline_item_to_chat_message(item, permissions, own_user_id, &poll_results)
        })
        .collect()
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

fn chat_messages_diff(
    room_id: &str,
    kind: ChatMessagesDiffKind,
    index: u32,
    length: u32,
    messages: Vec<ChatMessageData>,
    typing_users: &[String],
) -> ChatMessagesDiffResponse {
    ChatMessagesDiffResponse {
        room_id: room_id.to_owned(),
        kind,
        index,
        length,
        messages,
        typing_users: typing_users.to_vec(),
    }
}

fn timeline_items_to_unable_to_decrypt_session_ids(items: &[Arc<TimelineItem>]) -> Vec<String> {
    items
        .iter()
        .filter_map(|item| {
            let event = item.as_event()?;
            if !event.content().is_unable_to_decrypt() {
                return None;
            }
            event_original_json_session_id(event)
        })
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect()
}

fn event_original_json_session_id(
    event: &matrix_sdk_ui::timeline::EventTimelineItem,
) -> Option<String> {
    let raw_json = event.original_json()?.json().get();
    let raw_event: serde_json::Value = serde_json::from_str(raw_json).ok()?;
    raw_event
        .get("content")?
        .get("session_id")?
        .as_str()
        .map(str::to_owned)
}

pub(super) fn spawn_active_timeline_decryption_retry() {
    spawn(async {
        retry_active_timeline_decryption().await;
        push_room_list_update().await;
    });
}

pub(super) async fn retry_active_timeline_decryption() {
    if IS_RETRYING_TIMELINE_DECRYPTION.swap(true, Ordering::AcqRel) {
        return;
    }

    let timelines = {
        let timelines = ROOM_TIMELINES.read().await;
        timelines
            .values()
            .filter_map(|entry| match entry {
                RoomTimelineEntry::Ready(timeline) => Some(timeline.clone()),
                RoomTimelineEntry::Creating(_) => None,
            })
            .collect::<Vec<_>>()
    };

    for room_timeline in timelines {
        let session_ids = room_timeline
            .unable_to_decrypt_session_ids
            .read()
            .await
            .clone();
        if session_ids.is_empty() {
            continue;
        }
        let room = room_timeline.timeline.room();
        let room_id = room.room_id();
        let backups = room.client().encryption().backups();
        for session_id in &session_ids {
            let _ = backups.download_room_key(room_id, session_id).await;
        }
        room_timeline.timeline.retry_decryption(session_ids).await;
    }

    IS_RETRYING_TIMELINE_DECRYPTION.store(false, Ordering::Release);
}

pub async fn load_previous_room_messages(room_id: &str, limit: u32) -> Result<bool, String> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };

    if room_timeline.reached_start.load(Ordering::Acquire) {
        return Ok(true);
    }

    if room_timeline
        .is_paginating_backwards
        .swap(true, Ordering::AcqRel)
    {
        return Ok(room_timeline.reached_start.load(Ordering::Acquire));
    }

    let event_limit = limit.clamp(1, 100) as u16;
    let result = room_timeline.timeline.paginate_backwards(event_limit).await;
    room_timeline
        .is_paginating_backwards
        .store(false, Ordering::Release);

    match result {
        Ok(reached_start) => {
            if reached_start {
                room_timeline.reached_start.store(true, Ordering::Release);
            }
            Ok(reached_start)
        }
        Err(error) => Err(format!("Failed to load previous messages: {error}")),
    }
}
