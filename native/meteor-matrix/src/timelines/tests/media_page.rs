//! The pages of images the gallery swipes through.

use super::{Chat, event, must, text};
use crate::crypto::test_server::ALICE;
use crate::timelines::{TimelineTarget, lock};
use meteor_dto::{ErrorCode, RoomMediaPageData, RoomMediaPageDirection};
use meteor_net::testing::Route;
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU32, Ordering};

fn image(id: &str, timestamp: u64) -> Value {
    event(
        id,
        ALICE,
        timestamp,
        json!({ "msgtype": "m.image", "body": "a.png", "url": "mxc://localhost/a" }),
    )
}

fn sticker(id: &str, timestamp: u64) -> Value {
    let mut sticker = event(
        id,
        ALICE,
        timestamp,
        json!({ "body": "hi", "url": "mxc://localhost/s", "info": {} }),
    );
    sticker["type"] = json!("m.sticker");
    sticker
}

fn message_id_of(chat: &Chat, target: &TimelineTarget, event_id: &str) -> String {
    chat.shown(target)
        .iter()
        .find(|message| message["eventId"] == event_id)
        .and_then(|message| message["id"].as_str())
        .unwrap_or_default()
        .to_owned()
}

fn events_of(chat: &Chat, target: &TimelineTarget, page: &RoomMediaPageData) -> Vec<String> {
    let shown = chat.shown(target);
    page.items
        .iter()
        .map(|item| {
            shown
                .iter()
                .find(|message| message["id"] == item.message_id.as_str())
                .and_then(|message| message["eventId"].as_str())
                .unwrap_or_default()
                .to_owned()
        })
        .collect()
}

async fn four_images() -> (Chat, TimelineTarget) {
    let chat = Chat::start("media-page", false).await;
    chat.say(vec![
        image("$i1", 1),
        image("$i2", 2),
        text("$words", "words", 3),
        sticker("$sticker", 4),
        image("$i3", 5),
        image("$i4", 6),
    ])
    .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 6).await;
    (chat, target)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pages_hold_the_images_next_to_the_anchor_and_nothing_else() {
    let (chat, target) = four_images().await;
    let anchor = message_id_of(&chat, &target, "$i3");
    let timelines = &chat.session.timelines;

    let older = must(
        timelines
            .room_media_page(
                &target.room_id,
                Some(&anchor),
                RoomMediaPageDirection::Older,
                10,
            )
            .await,
    );
    let newer = must(
        timelines
            .room_media_page(
                &target.room_id,
                Some(&anchor),
                RoomMediaPageDirection::Newer,
                10,
            )
            .await,
    );

    assert_eq!(events_of(&chat, &target, &older), ["$i1", "$i2"]);
    assert!(older.reached_boundary);
    assert_eq!(events_of(&chat, &target, &newer), ["$i4"]);
    assert!(newer.reached_boundary);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_full_page_takes_the_nearest_images_and_leaves_the_boundary_open() {
    let (chat, target) = four_images().await;
    let anchor = message_id_of(&chat, &target, "$i2");
    let timelines = &chat.session.timelines;
    let last = message_id_of(&chat, &target, "$i4");

    let newer = must(
        timelines
            .room_media_page(
                &target.room_id,
                Some(&anchor),
                RoomMediaPageDirection::Newer,
                1,
            )
            .await,
    );
    let older = must(
        timelines
            .room_media_page(
                &target.room_id,
                Some(&last),
                RoomMediaPageDirection::Older,
                1,
            )
            .await,
    );

    assert_eq!(events_of(&chat, &target, &newer), ["$i3"]);
    assert!(!newer.reached_boundary);
    assert_eq!(events_of(&chat, &target, &older), ["$i3"]);
    assert!(!older.reached_boundary);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_anchor_no_longer_shown_is_not_taken_for_either_end() {
    let (chat, target) = four_images().await;
    for direction in [RoomMediaPageDirection::Older, RoomMediaPageDirection::Newer] {
        let page = chat
            .session
            .timelines
            .room_media_page(&target.room_id, Some("gone"), direction, 10)
            .await;
        assert_eq!(
            page.err().map(|error| error.code),
            Some(ErrorCode::NotFound)
        );
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn going_back_fetches_history_and_the_chat_shows_it_too() {
    let chat = Chat::start("media-page-history", false).await;
    chat.deliver(json!({ "timeline": [image("$new", 2)], "prev_batch": "t1", "limited": true }))
        .await;
    chat.answer(|line, _| {
        (line.contains("/messages") && line.contains("from=t1"))
            .then(|| Route::ok(json!({ "chunk": [image("$old", 1)], "start": "t1" })))
    });
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 1).await;
    let anchor = message_id_of(&chat, &target, "$new");

    let page = must(
        chat.session
            .timelines
            .room_media_page(
                &target.room_id,
                Some(&anchor),
                RoomMediaPageDirection::Older,
                10,
            )
            .await,
    );

    assert_eq!(events_of(&chat, &target, &page), ["$old"]);
    assert!(page.reached_boundary);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_long_stretch_without_images_ends_a_page_for_the_gallery_to_ask_again() {
    let chat = Chat::start("media-page-text", false).await;
    chat.deliver(
        json!({ "timeline": [image("$new", 1_000)], "prev_batch": "t0", "limited": true }),
    )
    .await;
    let pages = AtomicU32::new(0);
    chat.answer(move |line, _| {
        line.contains("/messages").then(|| {
            let page = pages.fetch_add(1, Ordering::Relaxed);
            let id = format!("$text{page}");
            Route::ok(json!({
                "chunk": [text(&id, "words", 999 - u64::from(page))],
                "start": format!("t{page}"),
                "end": format!("t{}", page + 1),
            }))
        })
    });
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 1).await;
    let anchor = message_id_of(&chat, &target, "$new");

    let page = must(
        chat.session
            .timelines
            .room_media_page(
                &target.room_id,
                Some(&anchor),
                RoomMediaPageDirection::Older,
                10,
            )
            .await,
    );

    assert!(page.items.is_empty());
    assert!(!page.reached_boundary);
    assert_eq!(chat.requests_with("/messages").len(), 12);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_nobody_has_open_gets_a_timeline_that_can_go_again() {
    let chat = Chat::start("media-page-closed", false).await;
    chat.say(vec![image("$a", 1)]).await;
    let room_id = super::room();

    let page = must(
        chat.session
            .timelines
            .room_media_page(room_id, None, RoomMediaPageDirection::Older, 10)
            .await,
    );

    assert_eq!(page.items.len(), 1);
    assert!(!lock(&chat.session.timelines.inner.retained).is_shown(room_id));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn items_carry_the_picture_and_whether_it_is_a_spoiler() {
    let chat = Chat::start("media-page-spoiler", false).await;
    chat.say(vec![
        event(
            "$plain",
            ALICE,
            1,
            json!({
                "msgtype": "m.image",
                "body": "a.png",
                "url": "mxc://localhost/a",
                "info": { "w": 640, "h": 480, "thumbnail_url": "mxc://localhost/t" },
            }),
        ),
        event(
            "$hidden",
            ALICE,
            2,
            json!({
                "msgtype": "m.image",
                "body": "b.png",
                "url": "mxc://localhost/b",
                "m.spoiler": { "reason": "plot" },
            }),
        ),
    ])
    .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 2).await;

    let page = must(
        chat.session
            .timelines
            .room_media_page(&target.room_id, None, RoomMediaPageDirection::Older, 10)
            .await,
    );

    let [plain, hidden] = page.items.as_slice() else {
        panic!(
            "expected both images, got {:?}",
            events_of(&chat, &target, &page)
        );
    };
    assert_eq!(
        plain.image_source,
        json!({ "url": "mxc://localhost/a" }).to_string()
    );
    assert_eq!(
        plain.image_thumbnail_source.as_deref(),
        Some(json!({ "url": "mxc://localhost/t" }).to_string().as_str())
    );
    assert_eq!(
        (plain.image_width, plain.image_height),
        (Some(640), Some(480))
    );
    assert!(!plain.is_spoiler);
    assert!(hidden.is_spoiler);
}
