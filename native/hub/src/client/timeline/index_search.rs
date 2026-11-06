//! Message search through the local index of an encrypted room. Results come
//! from the event cache, or the homeserver for a message the cache lost, so
//! the index never has to store what a result shows.

use super::{
    projection::search_result_to_chat_message,
    queries::{MessageSearchCriteria, MessageSearchRegistration},
    server_search::{MessageSearchRequest, SenderProfiles, server_can_read},
};
use crate::client::{
    rooms::lookup::known_room,
    search_index::{HitPosition, IndexHit, account_index, latest_version, query_groups},
    session::{
        lifecycle::{check_issuing_session, current_client},
        registry,
    },
};
use crate::dto::{ChatMessageData, MessageSearchPage};
use crate::error::{ErrorCode, HubError, HubResult};
use matrix_sdk::{
    Room,
    ruma::{EventId, UserId, events::relation::RelationType},
};
use std::{collections::BTreeMap, sync::Arc};

/// Tells the cursors of this search from the server's: a room that turned
/// encrypted between pages still gets asked to continue with one of those.
const CURSOR_PREFIX: &str = "index:";

fn cursor_of(position: &HitPosition) -> Option<String> {
    serde_json::to_string(position)
        .ok()
        .map(|position| format!("{CURSOR_PREFIX}{position}"))
}

fn position_in(cursor: Option<&str>) -> Option<HitPosition> {
    serde_json::from_str(cursor?.strip_prefix(CURSOR_PREFIX)?).ok()
}

/// `None` when the search has to run another way: the room is readable by the
/// server, the query is only filters or symbols, or there is no usable index.
/// A cancelled search gets an empty page nobody is waiting for any more.
pub(super) async fn search_on_index(
    request: &MessageSearchRequest<'_>,
    registration: &MessageSearchRegistration<'_>,
) -> HubResult<Option<MessageSearchPage>> {
    let query = request.query.trim();
    let groups = query_groups(query);
    let criteria = MessageSearchCriteria::new(query, request.filter);
    let (false, Some(criteria)) = (groups.is_empty(), criteria) else {
        return Ok(None);
    };
    let search = async {
        let client = current_client().await?;
        let room = known_room(&client, request.room_id)?;
        if server_can_read(&room).await {
            return Ok(None);
        }
        let session = registry::running();
        let Some(index) = account_index(&session).await else {
            return Ok(None);
        };
        if let Err(error) = index.catch_up(&room).await {
            eprintln!("meteor: indexing before a search failed: {error}");
            return Ok(None);
        }
        index.prefer_for_backfill(room.room_id());
        let own_user_id = client
            .user_id()
            .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))?
            .to_owned();
        let groups = Arc::new(groups);
        let mut pages = IndexPages {
            room: &room,
            criteria: &criteria,
            own_user_id: &own_user_id,
            senders: SenderProfiles::default(),
            limit: request.limit.clamp(1, 50) as usize,
            messages: Vec::new(),
            position: position_in(request.server_next_batch),
        };
        loop {
            let hits = index
                .search(
                    room.room_id(),
                    groups.clone(),
                    pages.position.clone(),
                    pages.limit,
                )
                .await;
            let hits = match hits {
                Ok(hits) => hits,
                Err(error) => {
                    eprintln!("meteor: searching the index failed: {error}");
                    return Ok(None);
                }
            };
            if !pages.take(hits).await {
                break;
            }
        }
        Ok::<_, HubError>(Some(pages.finish()))
    };
    let page = registration
        .cancel
        .run_until_cancelled(search)
        .await
        .unwrap_or_else(|| Ok(Some(cancelled_page())))?;
    check_issuing_session()?;
    Ok(page)
}

fn cancelled_page() -> MessageSearchPage {
    MessageSearchPage {
        messages: Vec::new(),
        reached_start: false,
        server_next_batch: None,
        searched_on_server: false,
        searched_index: true,
    }
}

/// Turns hits into a page. Filters only apply here, so it can take several
/// rounds of hits to fill a page.
struct IndexPages<'a> {
    room: &'a Room,
    criteria: &'a MessageSearchCriteria,
    own_user_id: &'a UserId,
    senders: SenderProfiles,
    limit: usize,
    messages: Vec<ChatMessageData>,
    /// After the last hit taken; `None` for a search that has ended.
    position: Option<HitPosition>,
}

impl IndexPages<'_> {
    /// Whether another round of hits is wanted.
    async fn take(&mut self, hits: Vec<IndexHit>) -> bool {
        let exhausted = hits.len() < self.limit;
        for hit in hits {
            let position = self.position.get_or_insert_with(HitPosition::default);
            if position.timestamp != hit.timestamp {
                position.timestamp = hit.timestamp;
                position.seen_at_timestamp.clear();
            }
            position.seen_at_timestamp.push(hit.event_id.clone());

            let Some(message) = self.load(&hit.event_id).await else {
                continue;
            };
            // Hits come newest first, so none after this is in range.
            if self.criteria.precedes_date_range(&message) {
                self.position = None;
                return false;
            }
            if self.criteria.matches_filters(&message) {
                self.messages.push(message);
                if self.messages.len() == self.limit {
                    return false;
                }
            }
        }
        if exhausted {
            self.position = None;
        }
        !exhausted
    }

    /// `None` for a message that went away since it was indexed, or that the
    /// homeserver and this device both cannot produce any more.
    async fn load(&mut self, event_id: &str) -> Option<ChatMessageData> {
        let event_id = EventId::parse(event_id).ok()?;
        let (event, edits) = self
            .room
            .load_or_fetch_event_with_relations(
                &event_id,
                Some(vec![RelationType::Replacement]),
                None,
            )
            .await
            .ok()?;
        let raw = latest_version(&event, &edits)?;
        let sender_id = event.sender()?;
        let (name, avatar_url) = self
            .senders
            .resolve(self.room, &sender_id, &BTreeMap::new())
            .await;
        search_result_to_chat_message(&raw, name, avatar_url, self.own_user_id)
    }

    fn finish(self) -> MessageSearchPage {
        let server_next_batch = self.position.as_ref().and_then(cursor_of);
        MessageSearchPage {
            messages: self.messages,
            reached_start: server_next_batch.is_none(),
            server_next_batch,
            searched_on_server: false,
            searched_index: true,
        }
    }
}
