//! Paginated list of a room's threads, backed by the SDK's `ThreadListService`.

use crate::client::rooms::lookup::known_room;
use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use crate::client::{
    messages::content::{MediaPreviewHints, room_preview_from_msgtype},
    session::lifecycle::current_client,
    timeline::projection::{is_hidden_content, thread_event_preview},
    timeline::unknown_msgtypes,
};
use crate::dto::{MessagePreviewData, RoomThreadData, RoomThreadsPageData, ThreadEventPreviewData};
use crate::error::{HubError, HubResult};
use futures_util::future::join_all;
use matrix_sdk::{
    Room,
    deserialized_responses::TimelineEvent,
    room::{IncludeRelations, RelationsOptions},
    ruma::{
        OwnedEventId,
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
use std::{collections::HashMap, sync::Arc};
use tokio::sync::{Mutex, RwLock};

/// Kept per room so "load more" continues from the previous page, and so the
/// service's live updates keep reply counts fresh between refreshes.
static THREAD_LISTS: SessionLocal<RwLock<HashMap<String, Arc<RoomThreadList>>>> =
    SessionLocal::new(|| RwLock::new(HashMap::new()));

struct RoomThreadList {
    service: ThreadListService,
    /// `ThreadListService::paginate` returns at once while another page is
    /// loading, and `reset` clears the items another request is about to
    /// read, so overlapping requests would answer with an empty or partial
    /// list. Each request holds this from reset to reading the items.
    requests: Mutex<()>,
}

/// Returns the room's threads in the homeserver's order (by latest activity
/// per the spec). Without `load_more` the list is reloaded from the start.
pub async fn room_threads(room_id: &str, load_more: bool) -> HubResult<RoomThreadsPageData> {
    let room = known_room(&*current_client().await?, room_id)?;
    let thread_list = room_thread_list(&room).await;
    let (items, end_reached) = {
        let _request = thread_list.requests.lock().await;
        let service = &thread_list.service;
        if !load_more {
            service.reset().await;
        }
        service
            .paginate()
            .await
            .map_err(|error| HubError::sdk("Failed to load threads", &error))?;
        let end_reached = matches!(
            service.pagination_state(),
            ThreadListPaginationState::Idle { end_reached: true }
        );
        (service.items(), end_reached)
    };
    // Filling in missing replies goes to the network, which the next request
    // need not wait for.
    let threads = join_all(
        items
            .into_iter()
            .filter(|item| {
                item.root_event
                    .content
                    .as_ref()
                    .is_none_or(|content| !is_hidden_content(content))
            })
            .map(|item| room_thread_data(&room, item)),
    )
    .await;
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
    let room = known_room(&*current_client().await?, room_id)?;
    let root_event_id = OwnedEventId::try_from(thread_root_event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))?;
    Ok(fetch_latest_reply(&room, &root_event_id).await)
}

pub(in crate::client) async fn clear_thread_lists(ended: &Session) {
    THREAD_LISTS.of(ended).write().await.clear();
}

async fn room_thread_list(room: &Room) -> Arc<RoomThreadList> {
    let room_id = room.room_id().to_string();
    if let Some(service) = THREAD_LISTS.current().read().await.get(&room_id) {
        return service.clone();
    }
    THREAD_LISTS
        .current()
        .write()
        .await
        .entry(room_id)
        .or_insert_with(|| {
            Arc::new(RoomThreadList {
                service: ThreadListService::new(room.clone()),
                requests: Mutex::new(()),
            })
        })
        .clone()
}

async fn room_thread_data(room: &Room, item: ThreadListItem) -> RoomThreadData {
    let latest_reply = match &item.latest_event {
        Some(event) if event.content.as_ref().is_some_and(is_hidden_content) => None,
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
    if is_hidden_event(&event) {
        return None;
    }
    timeline_event_preview(room, &event).await
}

fn is_hidden_event(event: &TimelineEvent) -> bool {
    matches!(
        event.raw().deserialize(),
        Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
            SyncMessageLikeEvent::Original(message),
        ))) if unknown_msgtypes::hides(&message.content.msgtype)
    )
}

/// One-line preview of an event loaded outside a timeline.
pub(in crate::client) async fn timeline_event_preview(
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
            &MediaPreviewHints::for_event(event.raw(), None),
        );
    }
    Some(preview)
}

#[cfg(test)]
mod tests {
    use super::{clear_thread_lists, room_threads};
    use crate::client::{
        session::lifecycle::{MAIN_SESSION_TESTS, replace_client_for_tests},
        testing::homeserver::{Route, routed_client, text_event},
    };
    use serde_json::json;
    use std::{
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
        time::Duration,
    };

    const ROOM: &str = "!threads:localhost";
    /// Keeps the first page in flight while the second request is made.
    const SLOW: Duration = Duration::from_millis(600);

    #[tokio::test]
    async fn loading_more_during_a_reload_answers_with_the_reloaded_list() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let pages = Arc::new(AtomicUsize::new(0));
        let served = pages.clone();
        let (client, requests) = routed_client(ROOM, move |line| {
            if !line.contains("/threads") {
                return None;
            }
            let mut root = text_event("$root", "Root", 1);
            root["unsigned"] = json!({
                "m.relations": {
                    "m.thread": {
                        "latest_event": text_event("$reply", "Reply", 2),
                        "count": 1,
                        "current_user_participated": true,
                    },
                },
            });
            let mut route = Route::ok(json!({ "chunk": [root] }));
            if served.fetch_add(1, Ordering::SeqCst) == 0 {
                route.delay = SLOW;
            }
            Some(route)
        })
        .await;
        replace_client_for_tests(Some(Arc::new(client))).await;

        let first = tokio::spawn(room_threads(ROOM, false));
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while !requests
            .beyond_sync()
            .iter()
            .any(|line| line.contains("/threads"))
        {
            assert!(tokio::time::Instant::now() < deadline, "no first page");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let second = room_threads(ROOM, true).await;
        let first = first.await;

        clear_thread_lists(&crate::client::session::registry::current()).await;
        replace_client_for_tests(None).await;
        let thread_count = |page: &crate::error::HubResult<crate::dto::RoomThreadsPageData>| {
            page.as_ref().map(|page| page.threads.len()).ok()
        };
        assert_eq!(thread_count(&second), Some(1), "{:?}", second.map(|_| ()));
        match first {
            Ok(first) => assert_eq!(thread_count(&first), Some(1)),
            Err(error) => panic!("the reload panicked: {error:?}"),
        }
    }
}
