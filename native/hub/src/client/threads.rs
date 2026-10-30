//! Paginated list of a room's threads, backed by the SDK's `ThreadListService`.

use super::{
    room_latest_message::{MediaPreviewHints, room_preview_from_msgtype},
    session::current_client,
    timeline_projection::thread_event_preview,
};
use crate::dto::{MessagePreviewData, RoomThreadData, RoomThreadsPageData, ThreadEventPreviewData};
use crate::error::{HubError, HubResult};
use futures_util::future::join_all;
use matrix_sdk::{
    Room,
    deserialized_responses::TimelineEvent,
    room::{IncludeRelations, RelationsOptions},
    ruma::{
        OwnedEventId, RoomId,
        api::Direction,
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
            relation::RelationType,
        },
        uint,
    },
};
use matrix_sdk_ui::timeline::{
    Profile, TimelineDetails,
    thread_list_service::{
        ThreadListItem, ThreadListItemEvent, ThreadListPaginationState, ThreadListService,
    },
};
use once_cell::sync::Lazy;
use std::{collections::HashMap, sync::Arc};
use tokio::sync::RwLock;

/// Kept per room so "load more" continues from the previous page, and so the
/// service's live updates keep reply counts fresh between refreshes.
static THREAD_LISTS: Lazy<RwLock<HashMap<String, Arc<ThreadListService>>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

/// Returns the room's threads in the homeserver's order (by latest activity
/// per the spec). Without `load_more` the list is reloaded from the start.
pub async fn room_threads(room_id: &str, load_more: bool) -> HubResult<RoomThreadsPageData> {
    let room = joined_room(room_id).await?;
    let service = thread_list_service(&room).await;
    if !load_more {
        service.reset().await;
    }
    service
        .paginate()
        .await
        .map_err(|error| HubError::sdk("Failed to load threads", &error))?;

    let threads = join_all(
        service
            .items()
            .into_iter()
            .map(|item| room_thread_data(&room, item)),
    )
    .await;
    let end_reached = matches!(
        service.pagination_state(),
        ThreadListPaginationState::Idle { end_reached: true }
    );
    Ok(RoomThreadsPageData {
        threads,
        end_reached,
    })
}

/// Fallback for thread summaries whose latest reply the SDK could not build,
/// because some homeservers (e.g. continuwuity) bundle only its content.
pub async fn thread_latest_reply(
    room_id: &str,
    thread_root_event_id: &str,
) -> HubResult<Option<ThreadEventPreviewData>> {
    let room = joined_room(room_id).await?;
    let root_event_id = OwnedEventId::try_from(thread_root_event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))?;
    Ok(fetch_latest_reply(&room, &root_event_id).await)
}

pub(super) async fn clear_thread_lists() {
    THREAD_LISTS.write().await.clear();
}

async fn joined_room(room_id: &str) -> HubResult<Room> {
    let client = current_client().await?;
    let room_id = RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    client
        .get_room(&room_id)
        .ok_or_else(|| HubError::not_found("Room is not available"))
}

async fn thread_list_service(room: &Room) -> Arc<ThreadListService> {
    let room_id = room.room_id().to_string();
    if let Some(service) = THREAD_LISTS.read().await.get(&room_id) {
        return service.clone();
    }
    THREAD_LISTS
        .write()
        .await
        .entry(room_id)
        .or_insert_with(|| Arc::new(ThreadListService::new(room.clone())))
        .clone()
}

async fn room_thread_data(room: &Room, item: ThreadListItem) -> RoomThreadData {
    let latest_reply = match &item.latest_event {
        Some(event) => Some(thread_list_event_preview(event)),
        None if item.num_replies > 0 => fetch_latest_reply(room, &item.root_event.event_id).await,
        None => None,
    };
    RoomThreadData {
        root: thread_list_event_preview(&item.root_event),
        num_replies: item.num_replies,
        latest_reply,
    }
}

fn thread_list_event_preview(event: &ThreadListItemEvent) -> ThreadEventPreviewData {
    thread_event_preview(
        Some(event.event_id.to_string()),
        event.sender.as_str(),
        &event.sender_profile,
        event.content.as_ref(),
        event.timestamp.get().into(),
    )
}

async fn fetch_latest_reply(
    room: &Room,
    root_event_id: &OwnedEventId,
) -> Option<ThreadEventPreviewData> {
    let options = RelationsOptions {
        dir: Direction::Backward,
        limit: Some(uint!(1)),
        include_relations: IncludeRelations::RelationsOfType(RelationType::Thread),
        ..Default::default()
    };
    let relations = room.relations(root_event_id.clone(), options).await.ok()?;
    let event = relations.chunk.into_iter().next()?;
    timeline_event_preview(room, &event).await
}

/// One-line preview of an event loaded outside a timeline.
pub(super) async fn timeline_event_preview(
    room: &Room,
    event: &TimelineEvent,
) -> Option<ThreadEventPreviewData> {
    let sender = event.sender()?;
    let sender_profile = match room.get_member_no_sync(&sender).await.ok().flatten() {
        Some(member) => TimelineDetails::Ready(Profile {
            display_name: member.display_name().map(str::to_owned),
            display_name_ambiguous: false,
            avatar_url: member.avatar_url().map(ToOwned::to_owned),
        }),
        None => TimelineDetails::Unavailable,
    };
    let timestamp_millis = event
        .timestamp()
        .map(|timestamp| timestamp.get().into())
        .unwrap_or_default();
    let mut preview = thread_event_preview(
        event.event_id().map(|event_id| event_id.to_string()),
        sender.as_str(),
        &sender_profile,
        None,
        timestamp_millis,
    );
    if event.kind.is_utd() {
        preview.preview = MessagePreviewData::UnableToDecrypt;
    } else if let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(message),
    ))) = event.raw().deserialize()
    {
        preview.preview = room_preview_from_msgtype(
            &message.content.msgtype,
            false,
            &MediaPreviewHints::from_raw_event(event.raw()),
        );
    }
    Some(preview)
}
