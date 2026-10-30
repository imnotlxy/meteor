//! Timeline snapshots, local message search, and room media paging.

use super::backwards_pagination::BackwardsPagination;
use super::timeline::{ensure_room_timeline, paginate_backwards_once};
use crate::dto::{ChatMessageData, RoomMediaItemData, RoomMediaPageDirection};
use crate::error::{HubError, HubResult};
use once_cell::sync::Lazy;
use std::collections::HashMap;
use std::future::Future;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard};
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

pub async fn search_room_messages(
    room_id: &str,
    query: &str,
    anchor_message_id: Option<&str>,
    limit: u32,
    search_backwards_limit: u32,
) -> HubResult<(Vec<ChatMessageData>, bool)> {
    let Some(search_query) = MessageSearchQuery::new(query) else {
        return Ok((Vec::new(), true));
    };
    let limit = limit.clamp(1, 50) as usize;
    let window = search_backwards_limit.max(limit as u32).clamp(
        MESSAGE_SEARCH_MIN_BACKWARDS_LIMIT,
        MESSAGE_SEARCH_MAX_BACKWARDS_LIMIT,
    ) as usize;
    let search = MessageSearch {
        query: &search_query,
        anchor_message_id,
        limit,
        window,
    };
    run_registered_search(
        room_id,
        async {
            ensure_room_timeline(room_id)
                .await
                .ok_or_else(|| HubError::from("Room timeline is not available"))
        },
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

/// Registers the search before waiting for `prepare` (e.g. the timeline
/// being created), so closing the search page during that wait cancels it
/// too.
async fn run_registered_search<T, Fut>(
    room_id: &str,
    prepare: impl Future<Output = HubResult<T>>,
    search: impl FnOnce(T, CancellationToken) -> Fut,
) -> HubResult<(Vec<ChatMessageData>, bool)>
where
    Fut: Future<Output = HubResult<(Vec<ChatMessageData>, bool)>>,
{
    let registration = MessageSearchRegistration::begin(room_id);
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
static MESSAGE_SEARCHES: Lazy<Mutex<HashMap<String, (u64, CancellationToken)>>> =
    Lazy::new(Default::default);
static NEXT_MESSAGE_SEARCH_ID: AtomicU64 = AtomicU64::new(0);

fn lock_message_searches() -> MutexGuard<'static, HashMap<String, (u64, CancellationToken)>> {
    MESSAGE_SEARCHES
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

struct MessageSearchRegistration<'a> {
    room_id: &'a str,
    id: u64,
    cancel: CancellationToken,
}

impl<'a> MessageSearchRegistration<'a> {
    fn begin(room_id: &'a str) -> Self {
        let id = NEXT_MESSAGE_SEARCH_ID.fetch_add(1, Ordering::Relaxed);
        let cancel = CancellationToken::new();
        if let Some((_, superseded)) =
            lock_message_searches().insert(room_id.to_owned(), (id, cancel.clone()))
        {
            superseded.cancel();
        }
        Self {
            room_id,
            id,
            cancel,
        }
    }
}

impl Drop for MessageSearchRegistration<'_> {
    fn drop(&mut self) {
        let mut searches = lock_message_searches();
        if searches
            .get(self.room_id)
            .is_some_and(|(id, _)| *id == self.id)
        {
            searches.remove(self.room_id);
        }
    }
}

struct MessageSearch<'a> {
    query: &'a MessageSearchQuery,
    anchor_message_id: Option<&'a str>,
    limit: usize,
    window: usize,
}

/// Backfills until the newest `limit` matches are found or the window is
/// covered. The window counts both loaded messages and requested events, so
/// history full of hidden events cannot make the search page back forever.
async fn search_with_backfill<E, Fut>(
    messages: &RwLock<Vec<ChatMessageData>>,
    pagination: &BackwardsPagination,
    search: &MessageSearch<'_>,
    cancel: &CancellationToken,
    paginate: impl Fn(u16) -> Fut,
) -> Result<(Vec<ChatMessageData>, bool), E>
where
    Fut: Future<Output = Result<bool, E>>,
{
    loop {
        let (results, loaded_messages) = {
            let messages = messages.read().await;
            (search.results_in(&messages), messages.len())
        };
        if results.len() >= search.limit {
            return Ok((results, false));
        }
        let covered = loaded_messages.max(pagination.requested_events());
        if pagination.reached_start() || covered >= search.window {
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
    fn results_in(&self, messages: &[ChatMessageData]) -> Vec<ChatMessageData> {
        let anchor_index = message_search_anchor_index(messages, self.anchor_message_id);
        room_message_search_results(messages, anchor_index, self.query, self.limit, self.window)
    }
}

fn message_search_anchor_index(
    messages: &[ChatMessageData],
    anchor_message_id: Option<&str>,
) -> usize {
    anchor_message_id
        .and_then(|anchor| messages.iter().position(|message| message.id == anchor))
        .unwrap_or(messages.len())
}

fn room_message_search_results(
    messages: &[ChatMessageData],
    anchor_index: usize,
    query: &MessageSearchQuery,
    limit: usize,
    search_backwards_limit: usize,
) -> Vec<ChatMessageData> {
    let search_start_index = messages.len().saturating_sub(search_backwards_limit);
    if anchor_index <= search_start_index {
        return Vec::new();
    }

    messages[search_start_index..anchor_index]
        .iter()
        .rev()
        .filter(|message| message_is_searchable(message))
        .filter(|message| {
            query.matches(&message.body)
                || message
                    .file_name
                    .as_deref()
                    .is_some_and(|file_name| query.matches(file_name))
        })
        .take(limit)
        .cloned()
        .collect()
}

fn message_is_searchable(message: &ChatMessageData) -> bool {
    !message.is_system
        && (!message.body.trim().is_empty()
            || message
                .file_name
                .as_deref()
                .is_some_and(|file_name| !file_name.trim().is_empty()))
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
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".into());
    };
    let limit = limit.clamp(1, 100) as usize;

    match direction {
        RoomMediaPageDirection::Older => {
            for _ in 0..ROOM_MEDIA_PAGE_MAX_BACKFILL_BATCHES {
                let items = room_media_items_before_anchor(
                    &room_timeline.messages.read().await,
                    anchor_message_id,
                    limit,
                );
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
                        items: room_media_items_before_anchor(&messages, anchor_message_id, limit),
                        reached_boundary: true,
                    });
                }
            }

            let messages = room_timeline.messages.read().await;
            Ok(RoomMediaPage {
                items: room_media_items_before_anchor(&messages, anchor_message_id, limit),
                reached_boundary: false,
            })
        }
        RoomMediaPageDirection::Newer => {
            let messages = room_timeline.messages.read().await;
            let items = room_media_items_after_anchor(&messages, anchor_message_id, limit);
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
) -> Vec<RoomMediaItemData> {
    let anchor_index = anchor_message_id
        .and_then(|anchor| messages.iter().position(|message| message.id == anchor))
        .unwrap_or(messages.len());
    let mut items = messages[..anchor_index]
        .iter()
        .rev()
        .filter_map(chat_message_to_room_media_item)
        .take(limit)
        .collect::<Vec<_>>();
    items.reverse();
    items
}

fn room_media_items_after_anchor(
    messages: &[ChatMessageData],
    anchor_message_id: Option<&str>,
    limit: usize,
) -> Vec<RoomMediaItemData> {
    let start_index = anchor_message_id
        .and_then(|anchor| messages.iter().position(|message| message.id == anchor))
        .map(|index| index + 1)
        .unwrap_or(0);
    messages[start_index..]
        .iter()
        .filter_map(chat_message_to_room_media_item)
        .take(limit)
        .collect()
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
        BackwardsPagination, MESSAGE_SEARCH_BACKFILL_BATCH_SIZE, MessageSearch, MessageSearchQuery,
        MessageSearchRegistration, cancel_message_search, run_registered_search,
        search_with_backfill,
    };
    use crate::dto::{ChatMessageData, test_chat_message};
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
                                Ok::<_, ()>(false)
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
                            let Some(query) = MessageSearchQuery::new("message") else {
                                panic!("query should parse");
                            };
                            let search = MessageSearch {
                                query: &query,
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
                                    async { Ok::<_, ()>(true) }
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
        let Some(query) = MessageSearchQuery::new("message") else {
            panic!("query should parse");
        };
        let window = 500;
        let search = MessageSearch {
            query: &query,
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
                async { Ok::<_, ()>(false) }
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
        let Some(query) = MessageSearchQuery::new("message") else {
            panic!("query should parse");
        };
        let search = MessageSearch {
            query: &query,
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
                async { Ok::<_, ()>(false) }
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
                        run_registered_search(
                            room_id,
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
                        let Some(query) = MessageSearchQuery::new("needle") else {
                            panic!("query should parse");
                        };
                        let search = MessageSearch {
                            query: &query,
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
                                    Ok::<_, ()>(false)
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
                                async { Ok::<_, ()>(false) }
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
mod live_pagination_tests {
    use super::{MessageSearch, MessageSearchQuery, paginate_backwards_once, search_with_backfill};
    use crate::client::test_homeserver::{ROOM_ID, synced_client, text_event};
    use crate::client::timeline::{RoomTimelineState, track_live_timeline_for_test};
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
        let Some(query) = MessageSearchQuery::new(query) else {
            panic!("query should parse");
        };
        let search = MessageSearch {
            query: &query,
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
}
