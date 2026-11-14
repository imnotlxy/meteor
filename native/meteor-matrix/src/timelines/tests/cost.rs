//! What a server repeats costs nothing that grows with the room, and what
//! really changes still shows everywhere.

use super::{Chat, room, text};
use crate::crypto::test_server::BOB;
use crate::runtime::testing::member;
use serde_json::{Value, json};

const MESSAGES: usize = 30;

fn messages() -> Vec<Value> {
    (0..MESSAGES)
        .map(|index| text(&format!("$m{index}"), "said", index as u64 + 1))
        .collect()
}

/// Bob said all of [`messages`], and the view shows that.
async fn shown(name: &str) -> (Chat, super::TimelineTarget) {
    let chat = Chat::start(name, false).await;
    chat.say(messages()).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == MESSAGES)
        .await;
    chat.session.timelines.take_largest_refresh(room());
    (chat, target)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sender_repeated_with_a_message_projects_only_that_message() {
    let (chat, target) = shown("cost-member").await;

    chat.deliver(json!({
        "required_state": [member(BOB, "join", Some("Bob"))],
        "timeline": [text("$new", "new", 100)],
    }))
    .await;
    chat.until_shown(&target, |shown| shown.len() == MESSAGES + 1)
        .await;

    assert!(chat.session.timelines.take_largest_refresh(room()) < MESSAGES);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_shows_on_all_that_its_owner_said() {
    let (chat, target) = shown("cost-rename").await;

    chat.deliver(json!({ "required_state": [member(BOB, "join", Some("Robert"))] }))
        .await;

    chat.until_shown(&target, |shown| {
        shown
            .iter()
            .all(|message| message["senderName"] == "Robert")
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn account_data_repeated_with_a_message_projects_only_that_message() {
    let (chat, target) = shown("cost-account-data").await;
    let list = json!({
        "type": "m.ignored_user_list",
        "content": { "ignored_users": { "@carol:localhost": {} } },
    });
    let repeated = json!({ "account_data": { "global": [list] } });
    chat.app.sync_response(json!({}), repeated.clone()).await;
    chat.say(vec![text("$first", "first", 100)]).await;
    chat.until_shown(&target, |shown| shown.len() == MESSAGES + 1)
        .await;
    chat.session.timelines.take_largest_refresh(room());

    chat.app.sync_response(json!({}), repeated).await;
    chat.say(vec![text("$second", "second", 101)]).await;
    chat.until_shown(&target, |shown| shown.len() == MESSAGES + 2)
        .await;

    assert!(chat.session.timelines.take_largest_refresh(room()) < MESSAGES);
}
