//! What a search matches, apart from where it looks.

use super::super::criteria::{MessageSearchCriteria, MessageSearchQuery};
use meteor_dto::{
    ChatFileData, ChatMessageData, ChatRedactionData, MessageContent, MessageContentKind,
    MessageSearchFilterData,
};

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
        content: if kind == MessageContentKind::File {
            MessageContent::File {
                file: ChatFileData {
                    source: String::new(),
                    name: format!("report-{index}.pdf"),
                    mime_type: None,
                    size: None,
                },
            }
        } else {
            MessageContent::Text
        },
        ..meteor_dto::test_chat_message(&format!("$e{index}"), &body)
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
        content: MessageContent::UnableToDecrypt,
        content_kind: None,
        ..message(0)
    };
    let system = ChatMessageData {
        content: MessageContent::Redacted {
            redaction: ChatRedactionData {
                redacted_by_id: None,
                redacted_by_name: None,
                is_redacted_by_me: false,
                reason: None,
            },
        },
        ..message(0)
    };
    assert!(criteria.matches(&message(0)));
    assert!(!criteria.matches(&undecryptable));
    assert!(!criteria.matches(&system));
}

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
