//! Timeline snapshots, local message search, and room media paging.

use super::backwards_pagination::BackwardsPagination;
use super::{TimelineTarget, ensure_room_timeline, ensure_timeline, paginate_backwards_once};
use crate::client::session::registry::{SessionGuard, SessionLocal};
use crate::dto::{
    ChatMessageData, MessageContentKind, MessageSearchFilterData, RoomMediaItemData,
    RoomMediaPageDirection,
};
use crate::error::{HubError, HubResult};
use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::ops::Deref;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tokio::sync::RwLock;
use tokio_util::sync::CancellationToken;

const ROOM_MEDIA_PAGE_BACKFILL_BATCH_SIZE: u32 = 100;
const ROOM_MEDIA_PAGE_MAX_BACKFILL_BATCHES: u8 = 12;
const MESSAGE_SEARCH_BACKFILL_BATCH_SIZE: u32 = 100;
const MESSAGE_SEARCH_MIN_BACKWARDS_LIMIT: u32 = 100;
const MESSAGE_SEARCH_MAX_BACKWARDS_LIMIT: u32 = 5000;

pub struct RoomMediaPage {
    pub items: Vec<RoomMediaItemData>,
    pub reached_boundary: bool,
}

/// Searches the room's timeline, backfilling it as far as
/// `search_backwards_limit` allows, for as long as `registration` stands.
pub(super) async fn search_room_timeline(
    room_id: &str,
    query: &str,
    filter: &MessageSearchFilterData,
    anchor_message_id: Option<&str>,
    limit: u32,
    search_backwards_limit: u32,
    registration: &MessageSearchRegistration<'_>,
) -> HubResult<(Vec<ChatMessageData>, bool)> {
    let Some(criteria) = MessageSearchCriteria::new(query, filter) else {
        return Ok((Vec::new(), true));
    };
    let limit = limit.clamp(1, 50) as usize;
    let window = search_backwards_limit.max(limit as u32).clamp(
        MESSAGE_SEARCH_MIN_BACKWARDS_LIMIT,
        MESSAGE_SEARCH_MAX_BACKWARDS_LIMIT,
    ) as usize;
    let search = MessageSearch {
        criteria: &criteria,
        anchor_message_id,
        limit,
        window,
    };
    run_registered_search(
        registration,
        ensure_timeline(TimelineTarget::room(room_id)),
        |room_timeline, cancel| async move {
            search_with_backfill(
                &room_timeline.messages,
                &room_timeline.backwards_pagination,
                &search,
                &cancel,
                |event_limit| paginate_backwards_once(&room_timeline, event_limit),
            )
            .await
        },
    )
    .await
}

/// Takes a search registered before waiting for `prepare` (e.g. the timeline
/// being created), so closing the search page during that wait cancels it
/// too.
async fn run_registered_search<T, Fut>(
    registration: &MessageSearchRegistration<'_>,
    prepare: impl Future<Output = HubResult<T>>,
    search: impl FnOnce(T, CancellationToken) -> Fut,
) -> HubResult<(Vec<ChatMessageData>, bool)>
where
    Fut: Future<Output = HubResult<(Vec<ChatMessageData>, bool)>>,
{
    let prepared = prepare.await?;
    if registration.cancel.is_cancelled() {
        return Ok((Vec::new(), false));
    }
    search(prepared, registration.cancel.clone()).await
}

/// Cancels the room's in-flight search, e.g. once its page closes.
pub fn cancel_message_search(room_id: &str) {
    if let Some((_, cancel)) = lock_message_searches().remove(room_id) {
        cancel.cancel();
    }
}

/// One search per room: the search page only shows its latest request, so a
/// new one supersedes whatever is still backfilling.
static MESSAGE_SEARCHES: SessionLocal<MessageSearches> = SessionLocal::new(Default::default);
/// Process-wide: ids only need to be unique, and never repeat across sessions.
static NEXT_MESSAGE_SEARCH_ID: AtomicU64 = AtomicU64::new(0);

type MessageSearches = parking_lot::Mutex<HashMap<String, (u64, CancellationToken)>>;

fn lock_message_searches() -> SessionGuard<HashMap<String, (u64, CancellationToken)>> {
    MESSAGE_SEARCHES.current().lock_arc()
}

pub(super) struct MessageSearchRegistration<'a> {
    room_id: &'a str,
    id: u64,
    pub(super) cancel: CancellationToken,
    /// Of the session the search started in, whichever is current on drop.
    searches: Arc<MessageSearches>,
}

impl<'a> MessageSearchRegistration<'a> {
    pub(super) fn begin(room_id: &'a str) -> Self {
        let id = NEXT_MESSAGE_SEARCH_ID.fetch_add(1, Ordering::Relaxed);
        let cancel = CancellationToken::new();
        let searches = MESSAGE_SEARCHES.current();
        let superseded = searches
            .lock()
            .insert(room_id.to_owned(), (id, cancel.clone()));
        if let Some((_, superseded)) = superseded {
            superseded.cancel();
        }
        Self {
            room_id,
            id,
            cancel,
            searches,
        }
    }
}

impl Drop for MessageSearchRegistration<'_> {
    fn drop(&mut self) {
        let mut searches = self.searches.lock();
        if searches
            .get(self.room_id)
            .is_some_and(|(id, _)| *id == self.id)
        {
            searches.remove(self.room_id);
        }
    }
}

struct MessageSearch<'a> {
    criteria: &'a MessageSearchCriteria,
    anchor_message_id: Option<&'a str>,
    limit: usize,
    window: usize,
}

/// Backfills until the newest `limit` matches are found or the window is
/// covered. The window counts both loaded messages and requested events, so
/// history full of hidden events cannot make the search page back forever.
async fn search_with_backfill<E, Fut>(
    messages: &RwLock<impl Deref<Target = [ChatMessageData]>>,
    pagination: &BackwardsPagination,
    search: &MessageSearch<'_>,
    cancel: &CancellationToken,
    paginate: impl Fn(u16) -> Fut,
) -> Result<(Vec<ChatMessageData>, bool), E>
where
    Fut: Future<Output = Result<bool, E>>,
    E: From<HubError>,
{
    loop {
        let (results, passed_date_range, loaded_messages) = {
            let messages = messages.read().await;
            let (results, passed_date_range) = search.results_in(&messages)?;
            (results, passed_date_range, messages.len())
        };
        if results.len() >= search.limit {
            return Ok((results, false));
        }
        let covered = loaded_messages.max(pagination.requested_events());
        // Timestamps come from the senders' servers and can be out of order,
        // so this may miss an in-range message behind a skewed older one;
        // accepted so a date range never pages through all older history.
        if passed_date_range || pagination.reached_start() || covered >= search.window {
            return Ok((results, true));
        }
        if cancel.is_cancelled() {
            return Ok((results, false));
        }

        let event_limit =
            (search.window - covered).min(MESSAGE_SEARCH_BACKFILL_BATCH_SIZE as usize) as u16;
        if let Some(result) = pagination
            .paginate(event_limit, cancel.cancelled(), &paginate)
            .await
        {
            result?;
        }
    }
}

impl MessageSearch<'_> {
    /// The newest matches before the anchor, and whether the searched part of
    /// the history already reaches back past the date range, so older history
    /// cannot match.
    fn results_in(&self, messages: &[ChatMessageData]) -> HubResult<(Vec<ChatMessageData>, bool)> {
        let search_start_index = messages.len().saturating_sub(self.window);
        let anchor_index =
            anchor_index(messages, self.anchor_message_id)?.unwrap_or(messages.len());
        let passed_date_range = messages
            .get(search_start_index)
            .is_some_and(|oldest| self.criteria.precedes_date_range(oldest));
        if anchor_index <= search_start_index {
            return Ok((Vec::new(), passed_date_range));
        }

        let results = messages[search_start_index..anchor_index]
            .iter()
            .rev()
            .filter(|message| self.criteria.matches(message))
            .take(self.limit)
            .cloned()
            .collect();
        Ok((results, passed_date_range))
    }
}

/// Where the anchor Dart names is shown, if it names one. An anchor that is
/// gone is reported rather than taken for the newest or the oldest message.
fn anchor_index(
    messages: &[ChatMessageData],
    anchor_message_id: Option<&str>,
) -> HubResult<Option<usize>> {
    let Some(anchor) = anchor_message_id else {
        return Ok(None);
    };
    messages
        .iter()
        .position(|message| message.id == anchor)
        .map(Some)
        .ok_or_else(|| HubError::not_found("The anchor message is no longer in the timeline"))
}

/// The query and filters of one search, all of which a result must match.
/// Without a query any message the kinds cover matches, so a search can list
/// e.g. every image someone sent.
pub(super) struct MessageSearchCriteria {
    query: Option<MessageSearchQuery>,
    sender_ids: HashSet<String>,
    from_millis: Option<i64>,
    until_millis: Option<i64>,
    kinds: Vec<MessageContentKind>,
}

impl MessageSearchCriteria {
    /// `None` when there is nothing to search for.
    pub(super) fn new(query: &str, filter: &MessageSearchFilterData) -> Option<Self> {
        let criteria = Self {
            query: MessageSearchQuery::new(query),
            sender_ids: filter.sender_ids.iter().cloned().collect(),
            from_millis: filter.from_millis,
            until_millis: filter.until_millis,
            kinds: filter.kinds.clone(),
        };
        let has_filters = !criteria.sender_ids.is_empty()
            || criteria.from_millis.is_some()
            || criteria.until_millis.is_some()
            || !criteria.kinds.is_empty();
        (criteria.query.is_some() || has_filters).then_some(criteria)
    }

    fn matches(&self, message: &ChatMessageData) -> bool {
        if !self.matches_filters(message) {
            return false;
        }
        match &self.query {
            Some(query) => {
                query.matches(&message.body)
                    || message
                        .file_name
                        .as_deref()
                        .is_some_and(|file_name| query.matches(file_name))
            }
            None => message.content_kind.is_some(),
        }
    }

    /// Everything but the query, for results the server already matched the
    /// query against.
    pub(super) fn matches_filters(&self, message: &ChatMessageData) -> bool {
        !(message.is_system
            || (!self.sender_ids.is_empty() && !self.sender_ids.contains(&message.sender_id))
            || self.precedes_date_range(message)
            || self
                .until_millis
                .is_some_and(|until| message.timestamp_millis >= until)
            || (!self.kinds.is_empty()
                && !message
                    .content_kind
                    .is_some_and(|kind| self.kinds.contains(&kind))))
    }

    pub(super) fn sender_ids(&self) -> &HashSet<String> {
        &self.sender_ids
    }

    /// Whether `message` is older than the date range. The timeline is in
    /// time order, so everything before it is too.
    pub(super) fn precedes_date_range(&self, message: &ChatMessageData) -> bool {
        self.from_millis
            .is_some_and(|from| message.timestamp_millis < from)
    }
}

struct MessageSearchQuery {
    terms: Vec<String>,
}

impl MessageSearchQuery {
    fn new(query: &str) -> Option<Self> {
        let normalized = normalize_search_text(query);
        if normalized.is_empty() {
            return None;
        }

        let mut terms = search_terms(&normalized);
        if terms.is_empty() {
            terms.push(normalized);
        }

        Some(Self { terms })
    }

    fn matches(&self, text: &str) -> bool {
        let haystack = normalize_search_text(text);
        self.terms.iter().all(|term| haystack.contains(term))
    }
}

fn normalize_search_text(text: &str) -> String {
    text.trim().chars().flat_map(char::to_lowercase).collect()
}

fn search_terms(text: &str) -> Vec<String> {
    let mut terms = Vec::new();
    let mut current = String::new();

    for character in text.chars() {
        if is_search_token_character(character) {
            current.push(character);
            continue;
        }

        if !current.is_empty() {
            terms.push(std::mem::take(&mut current));
        }
    }

    if !current.is_empty() {
        terms.push(current);
    }

    terms
}

fn is_search_token_character(character: char) -> bool {
    character.is_alphanumeric() || is_cjk_character(character)
}

fn is_cjk_character(character: char) -> bool {
    let value = character as u32;
    matches!(
        value,
        0x1100..=0x11FF
            | 0x2E80..=0x2EFF
            | 0x2F00..=0x2FDF
            | 0x3040..=0x309F
            | 0x30A0..=0x30FF
            | 0x3130..=0x318F
            | 0x31F0..=0x31FF
            | 0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xAC00..=0xD7AF
            | 0xF900..=0xFAFF
            | 0x20000..=0x2FA1F
    )
}

pub async fn load_room_media_page(
    room_id: &str,
    anchor_message_id: Option<&str>,
    direction: RoomMediaPageDirection,
    limit: u32,
) -> HubResult<RoomMediaPage> {
    let room_timeline = ensure_room_timeline(room_id).await?;
    let limit = limit.clamp(1, 100) as usize;

    match direction {
        RoomMediaPageDirection::Older => {
            for _ in 0..ROOM_MEDIA_PAGE_MAX_BACKFILL_BATCHES {
                let items = room_media_items_before_anchor(
                    &room_timeline.messages.read().await,
                    anchor_message_id,
                    limit,
                )?;
                if items.len() >= limit {
                    return Ok(RoomMediaPage {
                        items,
                        reached_boundary: false,
                    });
                }
                if room_timeline.backwards_pagination.reached_start() {
                    return Ok(RoomMediaPage {
                        items,
                        reached_boundary: true,
                    });
                }

                let reached_start = room_timeline
                    .backwards_pagination
                    .paginate(
                        ROOM_MEDIA_PAGE_BACKFILL_BATCH_SIZE as u16,
                        std::future::pending(),
                        |event_limit| paginate_backwards_once(&room_timeline, event_limit),
                    )
                    .await
                    .unwrap_or(Ok(false))?;
                if reached_start {
                    let messages = room_timeline.messages.read().await;
                    return Ok(RoomMediaPage {
                        items: room_media_items_before_anchor(&messages, anchor_message_id, limit)?,
                        reached_boundary: true,
                    });
                }
            }

            let messages = room_timeline.messages.read().await;
            Ok(RoomMediaPage {
                items: room_media_items_before_anchor(&messages, anchor_message_id, limit)?,
                reached_boundary: false,
            })
        }
        RoomMediaPageDirection::Newer => {
            let messages = room_timeline.messages.read().await;
            let items = room_media_items_after_anchor(&messages, anchor_message_id, limit)?;
            let reached_boundary = items.len() < limit;
            Ok(RoomMediaPage {
                items,
                reached_boundary,
            })
        }
    }
}

fn room_media_items_before_anchor(
    messages: &[ChatMessageData],
    anchor_message_id: Option<&str>,
    limit: usize,
) -> HubResult<Vec<RoomMediaItemData>> {
    let end_index = anchor_index(messages, anchor_message_id)?.unwrap_or(messages.len());
    let mut items = messages[..end_index]
        .iter()
        .rev()
        .filter_map(chat_message_to_room_media_item)
        .take(limit)
        .collect::<Vec<_>>();
    items.reverse();
    Ok(items)
}

fn room_media_items_after_anchor(
    messages: &[ChatMessageData],
    anchor_message_id: Option<&str>,
    limit: usize,
) -> HubResult<Vec<RoomMediaItemData>> {
    let start_index = anchor_index(messages, anchor_message_id)?.map_or(0, |index| index + 1);
    Ok(messages[start_index..]
        .iter()
        .filter_map(chat_message_to_room_media_item)
        .take(limit)
        .collect())
}

fn chat_message_to_room_media_item(message: &ChatMessageData) -> Option<RoomMediaItemData> {
    if message.is_sticker {
        return None;
    }
    Some(RoomMediaItemData {
        message_id: message.id.clone(),
        image_source: message.image_source.clone()?,
        image_thumbnail_source: message.image_thumbnail_source.clone(),
        image_blurhash: message.image_blurhash.clone(),
        image_width: message.image_width,
        image_height: message.image_height,
        is_spoiler: message.is_spoiler,
        timestamp_millis: message.timestamp_millis,
    })
}

#[cfg(test)]
mod media_page_anchor_tests {
    use super::{room_media_items_after_anchor, room_media_items_before_anchor};
    use crate::dto::{ChatMessageData, test_chat_message};
    use crate::error::ErrorCode;

    fn image(index: usize) -> ChatMessageData {
        ChatMessageData {
            image_source: Some(format!("mxc://localhost/{index}")),
            ..test_chat_message(&format!("$e{index}"), "")
        }
    }

    #[test]
    fn a_missing_anchor_is_not_taken_for_either_end() {
        let messages = (0..4).map(image).collect::<Vec<_>>();
        let before = room_media_items_before_anchor(&messages, Some("id-$gone"), 10);
        let after = room_media_items_after_anchor(&messages, Some("id-$gone"), 10);
        assert_eq!(
            before.err().map(|error| error.code),
            Some(ErrorCode::NotFound)
        );
        assert_eq!(
            after.err().map(|error| error.code),
            Some(ErrorCode::NotFound)
        );
    }

    #[test]
    fn pages_around_a_shown_anchor() {
        let messages = (0..4).map(image).collect::<Vec<_>>();
        let ids = |items: Vec<crate::dto::RoomMediaItemData>| {
            items
                .into_iter()
                .map(|item| item.message_id)
                .collect::<Vec<_>>()
        };
        let before = room_media_items_before_anchor(&messages, Some("id-$e2"), 10);
        let after = room_media_items_after_anchor(&messages, Some("id-$e2"), 10);
        assert_eq!(
            before.map(ids).ok(),
            Some(vec!["id-$e0".to_owned(), "id-$e1".to_owned()])
        );
        assert_eq!(after.map(ids).ok(), Some(vec!["id-$e3".to_owned()]));
    }
}

#[cfg(test)]
mod message_search_tests {
    use super::MessageSearchQuery;

    #[test]
    fn matches_chinese_substrings_without_spaces() {
        let Some(query) = MessageSearchQuery::new("天气") else {
            panic!("query should parse");
        };

        assert!(query.matches("今天上海天气不错"));
        assert!(!query.matches("今天上海下雨"));
    }

    #[test]
    fn matches_japanese_and_korean_text() {
        let Some(japanese_query) = MessageSearchQuery::new("検索") else {
            panic!("query should parse");
        };
        let Some(korean_query) = MessageSearchQuery::new("메시지") else {
            panic!("query should parse");
        };

        assert!(japanese_query.matches("ローカル検索を追加した"));
        assert!(korean_query.matches("메시지를 로컬에서 찾기"));
    }

    #[test]
    fn matches_all_terms_across_latin_and_cjk_text() {
        let Some(query) = MessageSearchQuery::new("matrix 加密") else {
            panic!("query should parse");
        };

        assert!(query.matches("Matrix 加密消息需要本地搜索"));
        assert!(!query.matches("Matrix message search"));
    }

    #[test]
    fn falls_back_to_raw_query_for_symbols() {
        let Some(query) = MessageSearchQuery::new("🔐") else {
            panic!("query should parse");
        };

        assert!(query.matches("E2EE 🔐 enabled"));
        assert!(!query.matches("E2EE enabled"));
    }
}

#[cfg(test)]
mod search_backfill_tests {
    use super::{
        BackwardsPagination, MESSAGE_SEARCH_BACKFILL_BATCH_SIZE, MessageSearch,
        MessageSearchCriteria, MessageSearchRegistration, cancel_message_search,
        run_registered_search, search_with_backfill,
    };
    use crate::dto::{ChatMessageData, MessageSearchFilterData, test_chat_message};
    use crate::error::HubError;
    use std::cell::{Cell, RefCell};
    use std::future::{Future, pending};
    use std::pin::Pin;
    use std::rc::Rc;
    use std::task::{Context, Poll};
    use tokio::sync::{RwLock, oneshot};
    use tokio_util::sync::CancellationToken;

    struct CountPolls<F> {
        inner: Pin<Box<F>>,
        polls: Rc<Cell<usize>>,
    }

    impl<F: Future> Future for CountPolls<F> {
        type Output = F::Output;

        fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<F::Output> {
            self.polls.set(self.polls.get() + 1);
            self.inner.as_mut().poll(cx)
        }
    }

    fn messages(count: usize) -> RwLock<Vec<ChatMessageData>> {
        RwLock::new(
            (0..count)
                .map(|index| test_chat_message(&format!("${index}"), &format!("message {index}")))
                .collect(),
        )
    }

    async fn settle() {
        for _ in 0..64 {
            tokio::task::yield_now().await;
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn search_parks_while_another_pagination_is_in_flight() {
        let local = tokio::task::LocalSet::new();
        local
            .run_until(async {
                let messages = Rc::new(messages(10));
                let pagination = Rc::new(BackwardsPagination::default());
                let (release_chat, chat_released) = oneshot::channel::<()>();
                let chat_pagination = tokio::task::spawn_local({
                    let pagination = pagination.clone();
                    async move {
                        pagination
                            .paginate(50, pending(), |_| async {
                                let _ = chat_released.await;
                                Ok::<_, HubError>(false)
                            })
                            .await
                    }
                });
                settle().await;

                let polls = Rc::new(Cell::new(0));
                let search_paginations = Rc::new(Cell::new(0));
                let search = tokio::task::spawn_local({
                    let messages = messages.clone();
                    let pagination = pagination.clone();
                    let search_paginations = search_paginations.clone();
                    CountPolls {
                        polls: polls.clone(),
                        inner: Box::pin(async move {
                            let Some(query) = MessageSearchCriteria::new(
                                "message",
                                &MessageSearchFilterData::default(),
                            ) else {
                                panic!("query should parse");
                            };
                            let search = MessageSearch {
                                criteria: &query,
                                anchor_message_id: None,
                                limit: 50,
                                window: 100,
                            };
                            search_with_backfill(
                                &messages,
                                &pagination,
                                &search,
                                &CancellationToken::new(),
                                |_| {
                                    search_paginations.set(search_paginations.get() + 1);
                                    async { Ok::<_, HubError>(true) }
                                },
                            )
                            .await
                        }),
                    }
                });
                settle().await;
                assert!(
                    polls.get() <= 2,
                    "search was polled {} times while waiting for the chat's pagination",
                    polls.get()
                );
                assert_eq!(search_paginations.get(), 0);

                let _ = release_chat.send(());
                assert!(matches!(chat_pagination.await, Ok(Some(Ok(false)))));
                let Ok(Ok((results, reached_boundary))) = search.await else {
                    panic!("search should succeed");
                };
                assert_eq!(search_paginations.get(), 1);
                assert_eq!(results.len(), 10);
                assert_eq!(results[0].body, "message 9");
                assert!(reached_boundary);
            })
            .await;
    }

    #[tokio::test(flavor = "current_thread")]
    async fn search_window_bounds_requested_events_when_history_is_hidden() {
        let messages = messages(3);
        let pagination = BackwardsPagination::default();
        let Some(query) =
            MessageSearchCriteria::new("message", &MessageSearchFilterData::default())
        else {
            panic!("query should parse");
        };
        let window = 500;
        let search = MessageSearch {
            criteria: &query,
            anchor_message_id: None,
            limit: 25,
            window,
        };
        let requested = Cell::new(0usize);
        let batches = Cell::new(0usize);

        let Ok((results, reached_boundary)) = search_with_backfill(
            &messages,
            &pagination,
            &search,
            &CancellationToken::new(),
            |event_limit| {
                batches.set(batches.get() + 1);
                requested.set(requested.get() + event_limit as usize);
                assert!(batches.get() < 1000, "search kept paginating without bound");
                async { Ok::<_, HubError>(false) }
            },
        )
        .await
        else {
            panic!("search should succeed");
        };

        assert_eq!(results.len(), 3);
        assert!(reached_boundary);
        assert!(
            requested.get() <= window,
            "requested {} events",
            requested.get()
        );
        assert_eq!(
            batches.get(),
            window.div_ceil(MESSAGE_SEARCH_BACKFILL_BATCH_SIZE as usize)
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn search_stops_paginating_once_cancelled() {
        let messages = messages(3);
        let pagination = BackwardsPagination::default();
        let Some(query) =
            MessageSearchCriteria::new("message", &MessageSearchFilterData::default())
        else {
            panic!("query should parse");
        };
        let search = MessageSearch {
            criteria: &query,
            anchor_message_id: None,
            limit: 25,
            window: 5000,
        };
        let cancel = CancellationToken::new();
        let batches = Cell::new(0usize);

        let Ok((results, reached_boundary)) =
            search_with_backfill(&messages, &pagination, &search, &cancel, |_| {
                batches.set(batches.get() + 1);
                if batches.get() == 2 {
                    cancel.cancel();
                }
                assert!(batches.get() < 1000, "search ignored cancellation");
                async { Ok::<_, HubError>(false) }
            })
            .await
        else {
            panic!("search should succeed");
        };

        assert_eq!(batches.get(), 2);
        assert_eq!(results.len(), 3);
        assert!(!reached_boundary);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn closing_the_page_while_the_timeline_is_created_cancels_the_search() {
        let local = tokio::task::LocalSet::new();
        local
            .run_until(async {
                let room_id = "!search-while-creating:localhost";
                let (timeline_created, creating) = oneshot::channel::<()>();
                let searched = Rc::new(Cell::new(false));
                let search = tokio::task::spawn_local({
                    let searched = searched.clone();
                    async move {
                        let registration = MessageSearchRegistration::begin(room_id);
                        run_registered_search(
                            &registration,
                            async {
                                let _ = creating.await;
                                Ok(())
                            },
                            |(), _cancel| async move {
                                searched.set(true);
                                Ok((Vec::new(), true))
                            },
                        )
                        .await
                    }
                });
                settle().await;

                cancel_message_search(room_id);
                let _ = timeline_created.send(());
                let result = search.await;
                assert!(matches!(result, Ok(Ok((ref results, false))) if results.is_empty()));
                assert!(!searched.get(), "a cancelled search must not backfill");
            })
            .await;
    }

    #[tokio::test(flavor = "current_thread")]
    async fn chat_pagination_gets_in_between_search_steps() {
        let local = tokio::task::LocalSet::new();
        local
            .run_until(async {
                let messages = Rc::new(messages(3));
                let pagination = Rc::new(BackwardsPagination::default());
                let order = Rc::new(RefCell::new(Vec::new()));
                let (release_step, step_released) = oneshot::channel::<()>();
                let step_released = Rc::new(RefCell::new(Some(step_released)));
                let search = tokio::task::spawn_local({
                    let messages = messages.clone();
                    let pagination = pagination.clone();
                    let order = order.clone();
                    async move {
                        let Some(query) = MessageSearchCriteria::new(
                            "needle",
                            &MessageSearchFilterData::default(),
                        ) else {
                            panic!("query should parse");
                        };
                        let search = MessageSearch {
                            criteria: &query,
                            anchor_message_id: None,
                            limit: 1,
                            window: 300,
                        };
                        search_with_backfill(
                            &messages,
                            &pagination,
                            &search,
                            &CancellationToken::new(),
                            |_| {
                                order.borrow_mut().push("search");
                                let step_released = step_released.borrow_mut().take();
                                async move {
                                    if let Some(step_released) = step_released {
                                        let _ = step_released.await;
                                    }
                                    Ok::<_, HubError>(false)
                                }
                            },
                        )
                        .await
                    }
                });
                settle().await;

                let chat = tokio::task::spawn_local({
                    let pagination = pagination.clone();
                    let order = order.clone();
                    async move {
                        pagination
                            .paginate(50, pending(), |_| {
                                order.borrow_mut().push("chat");
                                async { Ok::<_, HubError>(false) }
                            })
                            .await
                    }
                });
                settle().await;
                let _ = release_step.send(());
                assert!(matches!(chat.await, Ok(Some(Ok(false)))));
                assert!(search.await.is_ok());
                assert_eq!(order.borrow()[..2], ["search", "chat"]);
            })
            .await;
    }

    #[test]
    fn newer_search_or_closing_the_page_cancels_the_room_search() {
        let first = MessageSearchRegistration::begin("!search-a:localhost");
        let other_room = MessageSearchRegistration::begin("!search-b:localhost");
        let second = MessageSearchRegistration::begin("!search-a:localhost");
        assert!(first.cancel.is_cancelled());
        assert!(!second.cancel.is_cancelled());

        drop(first);
        cancel_message_search("!search-a:localhost");
        assert!(second.cancel.is_cancelled());
        assert!(!other_room.cancel.is_cancelled());
    }
}

#[cfg(test)]
mod message_filter_tests {
    use super::{BackwardsPagination, MessageSearch, MessageSearchCriteria, search_with_backfill};
    use crate::dto::{
        ChatMessageData, MessageContentKind, MessageSearchFilterData, test_chat_message,
    };
    use crate::error::HubError;
    use std::cell::Cell;
    use std::collections::HashSet;
    use tokio::sync::RwLock;
    use tokio_util::sync::CancellationToken;

    const ALICE: &str = "@alice:localhost";
    const BOB: &str = "@bob:localhost";
    const DAY: i64 = 86_400_000;

    /// Message `index` was sent on day `index / 4`; its sender and kind cycle
    /// so that every combination occurs on every few days.
    fn message(index: usize) -> ChatMessageData {
        let sender = if index.is_multiple_of(2) { ALICE } else { BOB };
        let (kind, body) = match index % 3 {
            0 => (MessageContentKind::Text, format!("note {index}")),
            1 => (MessageContentKind::Image, String::new()),
            _ => (MessageContentKind::File, String::new()),
        };
        ChatMessageData {
            sender_id: sender.to_owned(),
            content_kind: Some(kind),
            timestamp_millis: (index as i64 / 4) * DAY + 1,
            file_name: (kind == MessageContentKind::File).then(|| format!("report-{index}.pdf")),
            ..test_chat_message(&format!("$e{index}"), &body)
        }
    }

    fn criteria(query: &str, filter: MessageSearchFilterData) -> MessageSearchCriteria {
        let Some(criteria) = MessageSearchCriteria::new(query, &filter) else {
            panic!("the search should have criteria");
        };
        criteria
    }

    fn matching_indices(criteria: &MessageSearchCriteria, count: usize) -> Vec<usize> {
        (0..count)
            .rev()
            .filter(|&index| criteria.matches(&message(index)))
            .collect()
    }

    #[test]
    fn neither_query_nor_filters_is_no_search() {
        assert!(MessageSearchCriteria::new("  ", &MessageSearchFilterData::default()).is_none());
    }

    #[test]
    fn filters_by_sender() {
        let criteria = criteria(
            "",
            MessageSearchFilterData {
                sender_ids: vec![BOB.to_owned()],
                ..Default::default()
            },
        );
        assert_eq!(matching_indices(&criteria, 6), [5, 3, 1]);
    }

    #[test]
    fn filters_by_several_senders() {
        let criteria = criteria(
            "",
            MessageSearchFilterData {
                sender_ids: vec![ALICE.to_owned(), BOB.to_owned()],
                ..Default::default()
            },
        );
        assert_eq!(matching_indices(&criteria, 4), [3, 2, 1, 0]);
    }

    #[test]
    fn filters_by_date_range_with_an_exclusive_end() {
        let criteria = criteria(
            "",
            MessageSearchFilterData {
                from_millis: Some(DAY),
                until_millis: Some(2 * DAY),
                ..Default::default()
            },
        );
        assert_eq!(matching_indices(&criteria, 12), [7, 6, 5, 4]);
    }

    #[test]
    fn filters_by_kinds() {
        let criteria = criteria(
            "",
            MessageSearchFilterData {
                kinds: vec![MessageContentKind::Image, MessageContentKind::File],
                ..Default::default()
            },
        );
        assert_eq!(matching_indices(&criteria, 6), [5, 4, 2, 1]);
    }

    #[test]
    fn combines_query_sender_date_and_kind() {
        let criteria = criteria(
            "report",
            MessageSearchFilterData {
                sender_ids: vec![ALICE.to_owned()],
                from_millis: Some(DAY),
                until_millis: Some(5 * DAY),
                kinds: vec![MessageContentKind::File],
            },
        );
        // Files are every third message from 2; Alice's are the even ones.
        assert_eq!(matching_indices(&criteria, 24), [14, 8]);
    }

    #[test]
    fn filters_without_a_query_skip_messages_no_kind_covers() {
        let criteria = criteria(
            "",
            MessageSearchFilterData {
                sender_ids: vec![ALICE.to_owned()],
                ..Default::default()
            },
        );
        let undecryptable = ChatMessageData {
            is_unable_to_decrypt: true,
            content_kind: None,
            ..message(0)
        };
        let system = ChatMessageData {
            is_system: true,
            ..message(0)
        };
        assert!(criteria.matches(&message(0)));
        assert!(!criteria.matches(&undecryptable));
        assert!(!criteria.matches(&system));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn pages_keep_the_filters_without_duplicates_or_gaps() {
        const TOTAL: usize = 120;
        const LOADED: usize = 30;
        // The timeline starts with the newest messages and each pagination
        // prepends older ones, as the SDK does.
        let messages = RwLock::new((TOTAL - LOADED..TOTAL).map(message).collect::<Vec<_>>());
        let oldest_loaded = Cell::new(TOTAL - LOADED);
        let pagination = BackwardsPagination::default();
        let criteria = criteria(
            "",
            MessageSearchFilterData {
                sender_ids: vec![BOB.to_owned()],
                kinds: vec![MessageContentKind::Image],
                ..Default::default()
            },
        );
        let expected = matching_indices(&criteria, TOTAL);
        assert!(
            expected.len() > 3 * 4,
            "the search should span several pages"
        );

        let mut found = Vec::new();
        let mut anchor = None;
        loop {
            let search = MessageSearch {
                criteria: &criteria,
                anchor_message_id: anchor.as_deref(),
                limit: 4,
                window: 1000,
            };
            let Ok((page, reached_start)) = search_with_backfill(
                &messages,
                &pagination,
                &search,
                &CancellationToken::new(),
                |event_limit| {
                    let end = oldest_loaded.get();
                    let start = end.saturating_sub(event_limit as usize);
                    oldest_loaded.set(start);
                    let messages = &messages;
                    async move {
                        let mut messages = messages.write().await;
                        let older = (start..end).map(message).collect::<Vec<_>>();
                        messages.splice(0..0, older);
                        Ok::<_, HubError>(start == 0)
                    }
                },
            )
            .await
            else {
                panic!("the search should succeed");
            };
            assert!(page.iter().all(|message| criteria.matches(message)));
            anchor = page.last().map(|message| message.id.clone());
            found.extend(page);
            if reached_start {
                break;
            }
        }

        let found_ids = found
            .iter()
            .map(|message| message.id.as_str())
            .collect::<Vec<_>>();
        let unique = found_ids.iter().collect::<HashSet<_>>();
        assert_eq!(unique.len(), found_ids.len(), "pages repeated a result");
        let expected_ids = expected
            .iter()
            .map(|&index| message(index).id)
            .collect::<Vec<_>>();
        assert_eq!(found_ids, expected_ids);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn stops_backfilling_once_history_is_older_than_the_date_range() {
        let messages = RwLock::new((90..100).map(message).collect::<Vec<_>>());
        let oldest_loaded = Cell::new(90usize);
        let pagination = BackwardsPagination::default();
        let criteria = criteria(
            "",
            MessageSearchFilterData {
                from_millis: Some(22 * DAY),
                ..Default::default()
            },
        );
        let search = MessageSearch {
            criteria: &criteria,
            anchor_message_id: None,
            limit: 25,
            window: 5000,
        };
        let batches = Cell::new(0);

        let Ok((results, reached_start)) = search_with_backfill(
            &messages,
            &pagination,
            &search,
            &CancellationToken::new(),
            |_| {
                batches.set(batches.get() + 1);
                let end = oldest_loaded.get();
                let start = end.saturating_sub(5);
                oldest_loaded.set(start);
                let messages = &messages;
                async move {
                    let older = (start..end).map(message).collect::<Vec<_>>();
                    messages.write().await.splice(0..0, older);
                    Ok::<_, HubError>(start == 0)
                }
            },
        )
        .await
        else {
            panic!("the search should succeed");
        };

        // Day 22 starts with message 88; message 85 shows the range is passed.
        assert_eq!(batches.get(), 1);
        assert!(reached_start);
        assert_eq!(
            results
                .iter()
                .map(|message| message.id.clone())
                .collect::<Vec<_>>(),
            (88..100)
                .rev()
                .map(|index| message(index).id)
                .collect::<Vec<_>>()
        );
    }
}

#[cfg(test)]
mod live_pagination_tests {
    use super::{
        MessageSearch, MessageSearchCriteria, paginate_backwards_once, search_with_backfill,
    };
    use crate::client::session::lifecycle::MAIN_SESSION_TESTS;
    use crate::client::testing::homeserver::{ROOM_ID, synced_client, text_event};
    use crate::client::timeline::{RoomTimelineState, track_live_timeline_for_test};
    use crate::dto::{MessageContentKind, MessageSearchFilterData};
    use matrix_sdk::ruma::RoomId;
    use serde_json::json;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;
    use tokio_util::sync::CancellationToken;

    async fn live_timeline(client: &matrix_sdk::Client) -> Arc<RoomTimelineState> {
        let room_id = match RoomId::parse(ROOM_ID) {
            Ok(room_id) => room_id,
            Err(error) => panic!("invalid room id: {error:?}"),
        };
        let Some(room) = client.get_room(&room_id) else {
            panic!("the synced room is missing");
        };
        track_live_timeline_for_test(&room).await
    }

    async fn search(
        room_timeline: &Arc<RoomTimelineState>,
        query: &str,
        window: usize,
    ) -> (Vec<String>, bool) {
        let Some(query) = MessageSearchCriteria::new(query, &MessageSearchFilterData::default())
        else {
            panic!("query should parse");
        };
        let search = MessageSearch {
            criteria: &query,
            anchor_message_id: None,
            limit: 1,
            window,
        };
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            search_with_backfill(
                &room_timeline.messages,
                &room_timeline.backwards_pagination,
                &search,
                &CancellationToken::new(),
                |event_limit| paginate_backwards_once(room_timeline, event_limit),
            ),
        )
        .await;
        match result {
            Ok(Ok((results, reached_start))) => (
                results.into_iter().map(|message| message.body).collect(),
                reached_start,
            ),
            Ok(Err(error)) => panic!("the search failed: {error:?}"),
            Err(_) => panic!("the search did not finish"),
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn search_sees_history_the_timeline_held_back() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        // One full event cache chunk: far more than the SDK shows at first,
        // so the whole search window is revealed without any request.
        let timeline = (0..128)
            .map(|index| {
                let body = if index == 60 {
                    "the needle".to_owned()
                } else {
                    format!("message {index}")
                };
                text_event(&format!("$e{index}"), &body, 1_000 + index)
            })
            .collect();
        let client = synced_client(timeline, || json!({ "chunk": [], "start": "p0" })).await;
        let room_timeline = live_timeline(&client).await;
        room_timeline.flush_projection().await;
        assert!(
            room_timeline.messages.read().await.len() < 40,
            "the SDK should hold back most of the cached history"
        );

        let (results, _) = search(&room_timeline, "needle", 100).await;
        assert_eq!(results, ["the needle"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn search_reads_older_cached_chunks_before_deciding() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        // More than one event cache chunk: the older one is loaded from the
        // cache by a real pagination, not revealed.
        let timeline = (0..200)
            .map(|index| {
                let body = if index == 10 {
                    "the needle".to_owned()
                } else {
                    format!("message {index}")
                };
                text_event(&format!("$e{index}"), &body, 1_000 + index)
            })
            .collect();
        let client = synced_client(timeline, || json!({ "chunk": [], "start": "p0" })).await;
        let room_timeline = live_timeline(&client).await;

        let (results, _) = search(&room_timeline, "needle", 300).await;
        assert_eq!(results, ["the needle"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn empty_server_pages_count_against_the_window_one_request_each() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let requests = Arc::new(AtomicUsize::new(0));
        let counter = requests.clone();
        let client = synced_client(vec![text_event("$e0", "hello", 1_000)], move || {
            let page = counter.fetch_add(1, Ordering::SeqCst);
            json!({ "chunk": [], "start": format!("p{page}"), "end": format!("p{}", page + 1) })
        })
        .await;
        let room_timeline = live_timeline(&client).await;

        let (results, window_covered) = search(&room_timeline, "needle", 300).await;
        assert!(results.is_empty());
        assert!(window_covered);
        assert_eq!(requests.load(Ordering::SeqCst), 3);
    }

    fn event(
        event_id: &str,
        sender: &str,
        content: serde_json::Value,
        timestamp: u64,
    ) -> serde_json::Value {
        json!({
            "type": "m.room.message",
            "sender": sender,
            "event_id": event_id,
            "origin_server_ts": timestamp,
            "content": content,
        })
    }

    /// Every fifth event is Bob's image, and one of Bob's events could not be
    /// decrypted, the others are files and text of mine.
    fn mixed_history() -> Vec<serde_json::Value> {
        (0..200)
            .map(|index| {
                let event_id = format!("$e{index}");
                let timestamp = 1_000 + index;
                if index == 150 {
                    return json!({
                        "type": "m.room.encrypted",
                        "sender": "@bob:localhost",
                        "event_id": event_id,
                        "origin_server_ts": timestamp,
                        "content": {
                            "algorithm": "m.megolm.v1.aes-sha2",
                            "ciphertext": "AwgAEnACgAkLmt6qF84IK++J7UDH2Za1YVchHyprqTqsg",
                            "device_id": "BOBDEVICE",
                            "sender_key": "aV9BpqYFqJpKYmgERyGv/6QyKMcgLqxM05V0gvzg9Yk",
                            "session_id": "mHRq8aX9vY0qP8C3EVpBKlkbqVLGsWgaRF5e0aq7xpI",
                        },
                    });
                }
                match index % 5 {
                    0 => event(
                        &event_id,
                        "@bob:localhost",
                        json!({ "msgtype": "m.image", "body": format!("photo-{index}.png"), "url": "mxc://localhost/image" }),
                        timestamp,
                    ),
                    1 => event(
                        &event_id,
                        "@me:localhost",
                        json!({ "msgtype": "m.file", "body": format!("notes-{index}.txt"), "url": "mxc://localhost/file" }),
                        timestamp,
                    ),
                    _ => text_event(&event_id, &format!("message {index}"), timestamp),
                }
            })
            .collect()
    }

    async fn search_pages(
        room_timeline: &Arc<RoomTimelineState>,
        criteria: &MessageSearchCriteria,
    ) -> Vec<String> {
        let mut found = Vec::new();
        let mut anchor = None::<String>;
        loop {
            let search = MessageSearch {
                criteria,
                anchor_message_id: anchor.as_deref(),
                limit: 10,
                window: 1000,
            };
            let result = tokio::time::timeout(
                Duration::from_secs(10),
                search_with_backfill(
                    &room_timeline.messages,
                    &room_timeline.backwards_pagination,
                    &search,
                    &CancellationToken::new(),
                    |event_limit| paginate_backwards_once(room_timeline, event_limit),
                ),
            )
            .await;
            let (page, reached_start) = match result {
                Ok(Ok(page)) => page,
                Ok(Err(error)) => panic!("the search failed: {error:?}"),
                Err(_) => panic!("the search did not finish"),
            };
            anchor = page.last().map(|message| message.id.clone());
            found.extend(page.into_iter().filter_map(|message| message.event_id));
            if reached_start {
                return found;
            }
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn filters_real_timeline_items_across_pages() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let client = synced_client(mixed_history(), || json!({ "chunk": [], "start": "p0" })).await;
        let room_timeline = live_timeline(&client).await;
        let Some(criteria) = MessageSearchCriteria::new(
            "",
            &MessageSearchFilterData {
                sender_ids: vec!["@bob:localhost".to_owned()],
                kinds: vec![MessageContentKind::Image],
                ..Default::default()
            },
        ) else {
            panic!("the filters should make a search");
        };

        let found = search_pages(&room_timeline, &criteria).await;

        let expected = (0..200)
            .rev()
            .filter(|index| index % 5 == 0 && *index != 150)
            .map(|index| format!("$e{index}"))
            .collect::<Vec<_>>();
        assert_eq!(found, expected);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn filters_find_nothing_in_undecryptable_events() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let client = synced_client(mixed_history(), || json!({ "chunk": [], "start": "p0" })).await;
        let room_timeline = live_timeline(&client).await;
        let Some(criteria) = MessageSearchCriteria::new(
            "",
            &MessageSearchFilterData {
                sender_ids: vec!["@bob:localhost".to_owned()],
                from_millis: Some(1_146),
                until_millis: Some(1_156),
                ..Default::default()
            },
        ) else {
            panic!("the filters should make a search");
        };

        let found = search_pages(&room_timeline, &criteria).await;

        assert!(
            room_timeline
                .messages
                .read()
                .await
                .iter()
                .any(|message| message.event_id.as_deref() == Some("$e150")
                    && message.is_unable_to_decrypt),
            "the encrypted event should be in the timeline, undecryptable"
        );
        assert_eq!(found, ["$e155"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn kind_filter_narrows_a_query() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let client = synced_client(mixed_history(), || json!({ "chunk": [], "start": "p0" })).await;
        let room_timeline = live_timeline(&client).await;
        let Some(criteria) = MessageSearchCriteria::new(
            "19",
            &MessageSearchFilterData {
                kinds: vec![MessageContentKind::File],
                ..Default::default()
            },
        ) else {
            panic!("the query should make a search");
        };

        let found = search_pages(&room_timeline, &criteria).await;

        // Texts like "message 192" and images like "photo-195.png" match too.
        assert_eq!(found, ["$e196", "$e191"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn only_voice_messages_are_voice_and_other_audio_is_a_file() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let history = vec![
            event(
                "$voice",
                "@bob:localhost",
                json!({
                    "msgtype": "m.audio",
                    "body": "Voice message",
                    "url": "mxc://localhost/voice",
                    "org.matrix.msc1767.audio": { "duration": 2_000, "waveform": [] },
                    "org.matrix.msc3245.voice": {},
                }),
                1_000,
            ),
            event(
                "$song",
                "@bob:localhost",
                json!({ "msgtype": "m.audio", "body": "song.mp3", "url": "mxc://localhost/song" }),
                1_001,
            ),
            event(
                "$notes",
                "@bob:localhost",
                json!({ "msgtype": "m.file", "body": "notes.txt", "url": "mxc://localhost/notes" }),
                1_002,
            ),
            event(
                "$clip",
                "@bob:localhost",
                json!({ "msgtype": "m.video", "body": "clip.mp4", "url": "mxc://localhost/clip" }),
                1_003,
            ),
        ];
        let client = synced_client(history, || json!({ "chunk": [], "start": "p0" })).await;
        let room_timeline = live_timeline(&client).await;
        let found = |kind| {
            let room_timeline = room_timeline.clone();
            async move {
                let Some(criteria) = MessageSearchCriteria::new(
                    "",
                    &MessageSearchFilterData {
                        kinds: vec![kind],
                        ..Default::default()
                    },
                ) else {
                    panic!("the filters should make a search");
                };
                search_pages(&room_timeline, &criteria).await
            }
        };

        assert_eq!(found(MessageContentKind::Voice).await, ["$voice"]);
        assert_eq!(found(MessageContentKind::File).await, ["$notes", "$song"]);
        assert_eq!(found(MessageContentKind::Video).await, ["$clip"]);
    }
}
