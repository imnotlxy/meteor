//! Searching on the homeserver, one request to a page.

use super::{Chat, must, room};
use crate::error::OpResult;
use crate::runtime::testing::state_event;
use crate::timelines::{ServerSearchPage, ServerSearchRequest, ServerSearchVerdict};
use meteor_dto::ErrorCode;
use meteor_net::testing::Route;
use ruma::RoomId;
use serde_json::json;

fn found(next_batch: Option<&str>) -> Route {
    found_from("@bob:localhost", next_batch)
}

fn found_from(sender: &str, next_batch: Option<&str>) -> Route {
    Route::ok(json!({
        "search_categories": { "room_events": {
            "count": 1,
            "next_batch": next_batch,
            "results": [{
                "rank": 1.0,
                "result": {
                    "type": "m.room.message",
                    "event_id": "$found",
                    "sender": sender,
                    "origin_server_ts": 1_700_000_000_000_u64,
                    "room_id": room(),
                    "content": { "msgtype": "m.text", "body": "needle" },
                },
            }],
        }},
    }))
}

fn request() -> ServerSearchRequest {
    ServerSearchRequest {
        room_id: room().to_owned(),
        query: "needle".to_owned(),
        senders: Vec::new(),
        limit: 25,
        next_batch: None,
    }
}

async fn page(chat: &Chat, verdict: ServerSearchVerdict) -> OpResult<ServerSearchPage> {
    chat.session
        .timelines
        .search_on_server(request(), |_| verdict)
        .await
}

async fn searching(name: &str, next_batch: Option<&'static str>) -> Chat {
    let chat = Chat::start(name, false).await;
    chat.answer(move |line, _| line.contains("/search").then(|| found(next_batch)));
    chat
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_is_a_single_request_and_hands_back_the_cursor() {
    let chat = searching("search-page", Some("next")).await;

    let page = must(page(&chat, ServerSearchVerdict::Keep).await);

    assert_eq!(page.messages.len(), 1);
    assert_eq!(page.next_batch.as_deref(), Some("next"));
    assert_eq!(chat.requests_with("/search").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_the_filters_emptied_keeps_the_cursor() {
    let chat = searching("search-emptied", Some("next")).await;

    let page = must(page(&chat, ServerSearchVerdict::Skip).await);

    assert!(page.messages.is_empty());
    assert_eq!(page.next_batch.as_deref(), Some("next"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn passing_the_date_range_ends_the_search() {
    let chat = searching("search-range", Some("next")).await;

    let page = must(page(&chat, ServerSearchVerdict::PassedRange).await);

    assert!(page.messages.is_empty());
    assert_eq!(page.next_batch, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failing_page_reports_its_error_by_kind() {
    let chat = Chat::start("search-refused", false).await;
    chat.answer(|line, _| {
        line.contains("/search").then(|| {
            let mut route = Route::ok(json!({ "errcode": "M_FORBIDDEN", "error": "refused" }));
            route.status = "403 Forbidden";
            route
        })
    });

    let error = page(&chat, ServerSearchVerdict::Keep).await.err();

    assert_eq!(error.map(|error| error.code), Some(ErrorCode::Forbidden));
    assert_eq!(chat.requests_with("/search").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sender_the_server_gave_no_profile_for_gets_their_member_event() {
    let chat = Chat::start("search-profile", false).await;
    chat.answer(|line, _| {
        if line.contains("/search") {
            return Some(found_from("@carol:localhost", None));
        }
        line.contains("/state/m.room.member/")
            .then(|| Route::ok(json!({ "membership": "join", "displayname": "Robert" })))
    });

    let page = must(page(&chat, ServerSearchVerdict::Keep).await);

    assert_eq!(page.messages[0].sender_name, "Robert");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_server_reads_only_rooms_known_not_to_be_encrypted() {
    let plain = Chat::start("search-plain", false).await;
    let create = state_event("m.room.create", "", json!({ "room_version": "11" }));
    plain.deliver(json!({ "required_state": [create] })).await;
    let encrypted = Chat::start("search-encrypted", true).await;
    let unknown = must(RoomId::parse("!unknown:localhost"));

    let can_read =
        async |chat: &Chat, room: &RoomId| must(chat.session.timelines.server_can_read(room).await);

    assert!(can_read(&plain, room()).await);
    assert!(!can_read(&encrypted, room()).await);
    assert!(!can_read(&plain, &unknown).await);
}
