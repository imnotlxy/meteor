//! Message search through the local index of an encrypted room. Results come
//! from the store, or the homeserver for a message the store lacks, so the
//! index never has to store what a result shows.

use super::analyzer::query_groups;
use super::criteria::MessageSearchCriteria;
use super::index::{HitPosition, IndexHit};
use super::{MessageSearchRequest, Search};
use crate::error::{OpError, OpResult};
use crate::timelines::{HitLoader, Timelines};
use meteor_dto::{ChatMessageData, MessageSearchPage};
use ruma::{EventId, RoomId};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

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

impl Search {
    /// `None` when the search has to run another way: the room is readable by
    /// the server, the query is only filters or symbols, or there is no usable
    /// index. A cancelled search gets an empty page nobody is waiting for any
    /// more.
    pub(super) async fn search_on_index(
        &self,
        room_id: &RoomId,
        request: &MessageSearchRequest,
        cancel: &CancellationToken,
    ) -> OpResult<Option<MessageSearchPage>> {
        let query = request.query.trim();
        let groups = query_groups(query);
        let criteria = MessageSearchCriteria::new(query, &request.filter);
        let (false, Some(criteria)) = (groups.is_empty(), criteria) else {
            return Ok(None);
        };
        let search = async {
            if self.timelines.server_can_read(room_id).await? {
                return Ok(None);
            }
            let Some(index) = self.index().await else {
                return Ok(None);
            };
            if let Err(error) = index.catch_up(room_id).await {
                eprintln!("meteor: indexing before a search failed: {error}");
                return Ok(None);
            }
            index.prefer_for_backfill(room_id);
            let groups = Arc::new(groups);
            let mut pages = IndexPages {
                timelines: &self.timelines,
                room_id,
                criteria: &criteria,
                loader: self.timelines.hit_loader().await?,
                limit: request.limit.clamp(1, 50) as usize,
                messages: Vec::new(),
                position: position_in(request.server_next_batch.as_deref()),
            };
            loop {
                let hits = index
                    .search(room_id, groups.clone(), pages.position.clone(), pages.limit)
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
            Ok::<_, OpError>(Some(pages.finish()))
        };
        cancel
            .run_until_cancelled(search)
            .await
            .unwrap_or_else(|| Ok(Some(cancelled_page())))
    }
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
    timelines: &'a Timelines,
    room_id: &'a RoomId,
    criteria: &'a MessageSearchCriteria,
    loader: HitLoader,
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

    /// `None` for a message that went away since it was indexed, that the
    /// homeserver and this device both cannot produce any more, or whose
    /// sender the user ignores: the index keeps those, for when that ends.
    async fn load(&mut self, event_id: &str) -> Option<ChatMessageData> {
        let event_id = EventId::parse(event_id).ok()?;
        self.loader
            .load(self.timelines, self.room_id, &event_id)
            .await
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
