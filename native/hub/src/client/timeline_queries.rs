//! Timeline snapshots, local message search, and room media paging.

use super::timeline::{TimelineTarget, ensure_room_timeline, load_previous_room_messages};
use crate::dto::{ChatMessageData, RoomMediaItemData, RoomMediaPageDirection};
use crate::error::HubResult;
use std::sync::atomic::Ordering;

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
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".into());
    };

    let limit = limit.clamp(1, 50) as usize;
    let search_backwards_limit = search_backwards_limit.max(limit as u32).clamp(
        MESSAGE_SEARCH_MIN_BACKWARDS_LIMIT,
        MESSAGE_SEARCH_MAX_BACKWARDS_LIMIT,
    ) as usize;

    loop {
        let messages = room_timeline.messages.read().await.clone();
        let anchor_index = message_search_anchor_index(&messages, anchor_message_id);
        let searched_messages = messages.len().min(search_backwards_limit);
        let results = room_message_search_results(
            &messages,
            anchor_index,
            &search_query,
            limit,
            search_backwards_limit,
        );
        if room_timeline.reached_start.load(Ordering::Acquire)
            || searched_messages >= search_backwards_limit
        {
            let reached_search_boundary = results.len() < limit;
            return Ok((results, reached_search_boundary));
        }

        let remaining_search_messages = search_backwards_limit - searched_messages;
        let backfill_limit = remaining_search_messages
            .min(MESSAGE_SEARCH_BACKFILL_BATCH_SIZE as usize)
            .max(1) as u32;
        let reached_start =
            load_previous_room_messages(TimelineTarget::room(room_id), backfill_limit).await?;
        tokio::task::yield_now().await;
        if reached_start {
            let messages = room_timeline.messages.read().await.clone();
            let anchor_index = message_search_anchor_index(&messages, anchor_message_id);
            let results = room_message_search_results(
                &messages,
                anchor_index,
                &search_query,
                limit,
                search_backwards_limit,
            );
            let reached_search_boundary = results.len() < limit;
            return Ok((results, reached_search_boundary));
        }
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
                let messages = room_timeline.messages.read().await.clone();
                let items = room_media_items_before_anchor(&messages, anchor_message_id, limit);
                if items.len() >= limit {
                    return Ok(RoomMediaPage {
                        items,
                        reached_boundary: false,
                    });
                }
                if room_timeline.reached_start.load(Ordering::Acquire) {
                    return Ok(RoomMediaPage {
                        items,
                        reached_boundary: true,
                    });
                }

                let reached_start = load_previous_room_messages(
                    TimelineTarget::room(room_id),
                    ROOM_MEDIA_PAGE_BACKFILL_BATCH_SIZE,
                )
                .await?;
                tokio::task::yield_now().await;
                if reached_start {
                    let messages = room_timeline.messages.read().await.clone();
                    return Ok(RoomMediaPage {
                        items: room_media_items_before_anchor(&messages, anchor_message_id, limit),
                        reached_boundary: true,
                    });
                }
            }

            let messages = room_timeline.messages.read().await.clone();
            Ok(RoomMediaPage {
                items: room_media_items_before_anchor(&messages, anchor_message_id, limit),
                reached_boundary: false,
            })
        }
        RoomMediaPageDirection::Newer => {
            let messages = room_timeline.messages.read().await.clone();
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
