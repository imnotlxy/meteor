//! Who is typing, as far as the server still says so.

use super::{Chat, ROOM, must, room};
use crate::crypto::test_server::{ALICE, BOB};
use crate::runtime::testing::{member, new_room};
use crate::timelines::Commit;
use meteor_dto::SyncState;
use ruma::RoomId;
use serde_json::{Value, json};

const OTHER_ROOM: &str = "!other:localhost";

fn typing_in(rooms: &[(&str, &[&str])]) -> Value {
    let rooms: serde_json::Map<String, Value> = rooms
        .iter()
        .map(|(room, users)| {
            let event = json!({ "type": "m.typing", "content": { "user_ids": users } });
            ((*room).to_owned(), event)
        })
        .collect();
    json!({ "typing": { "rooms": rooms } })
}

async fn with_bob_typing(name: &str) -> Chat {
    let chat = Chat::start(name, false).await;
    let other = new_room(
        vec![
            member(ALICE, "join", None),
            member(BOB, "join", Some("Bob")),
        ],
        false,
    );
    chat.app
        .sync_response(
            json!({ OTHER_ROOM: other }),
            typing_in(&[(ROOM, &[BOB, ALICE]), (OTHER_ROOM, &[BOB])]),
        )
        .await;
    chat.all_taken().await;
    chat
}

fn typing(chat: &Chat, room: &RoomId) -> Vec<String> {
    let users = chat.session.timelines.room_typing_users(room).users;
    users.into_iter().map(|user| user.user_id).collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_listener_follows_every_room_and_ignores_own_typing() {
    let chat = with_bob_typing("typing-rooms").await;

    assert_eq!(typing(&chat, room()), [BOB]);
    assert_eq!(chat.session.timelines.all_typing_users().len(), 2);
    let names = chat.session.timelines.room_typing_users(room()).users;
    assert_eq!(names[0].display_name, "Bob");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn leaving_a_room_clears_only_its_list() {
    let chat = with_bob_typing("typing-left").await;

    chat.session.timelines.committed(Commit {
        left: vec![room().to_owned()],
        ..Commit::default()
    });
    chat.all_taken().await;

    assert!(typing(&chat, room()).is_empty());
    let other = must(RoomId::parse(OTHER_ROOM));
    assert_eq!(typing(&chat, &other), [BOB]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn connecting_again_clears_every_list() {
    let chat = with_bob_typing("typing-connecting").await;

    chat.session
        .timelines
        .sync_state_changed(SyncState::Connecting);

    assert!(chat.session.timelines.all_typing_users().is_empty());
    let cleared = chat.app.heard.named("typing_users");
    let last = cleared.last().map(|heard| heard["users"].clone());
    assert_eq!(last, Some(json!([])));
}
