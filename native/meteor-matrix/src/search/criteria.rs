//! What a search asks for, apart from where it looks.

use meteor_dto::{ChatMessageData, MessageContentKind, MessageSearchFilterData};
use std::collections::HashSet;

/// The query and filters of one search, all of which a result must match.
/// Without a query any message the kinds cover matches, so a search can list
/// e.g. every image someone sent.
pub(crate) struct MessageSearchCriteria {
    query: Option<MessageSearchQuery>,
    sender_ids: HashSet<String>,
    from_millis: Option<i64>,
    until_millis: Option<i64>,
    kinds: Vec<MessageContentKind>,
}

impl MessageSearchCriteria {
    /// `None` when there is nothing to search for.
    pub(crate) fn new(query: &str, filter: &MessageSearchFilterData) -> Option<Self> {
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

    pub(crate) fn matches(&self, message: &ChatMessageData) -> bool {
        if !self.matches_filters(message) {
            return false;
        }
        match &self.query {
            Some(query) => {
                query.matches(&message.body)
                    || message
                        .content
                        .file()
                        .is_some_and(|file| query.matches(&file.name))
            }
            None => message.content_kind.is_some(),
        }
    }

    /// Everything but the query, for results the server already matched the
    /// query against.
    pub(crate) fn matches_filters(&self, message: &ChatMessageData) -> bool {
        !(message.content.is_system()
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

    pub(crate) fn sender_ids(&self) -> &HashSet<String> {
        &self.sender_ids
    }

    /// Whether `message` is older than the date range. The timeline is in
    /// time order, so everything before it is too.
    pub(crate) fn precedes_date_range(&self, message: &ChatMessageData) -> bool {
        self.starts_after(message.timestamp_millis)
    }

    /// Whether the date range leaves out whatever is as old as this.
    pub(crate) fn starts_after(&self, timestamp_millis: i64) -> bool {
        self.from_millis.is_some_and(|from| timestamp_millis < from)
    }
}

pub(super) struct MessageSearchQuery {
    terms: Vec<String>,
}

impl MessageSearchQuery {
    pub(super) fn new(query: &str) -> Option<Self> {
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

    pub(super) fn matches(&self, text: &str) -> bool {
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
