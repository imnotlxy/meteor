use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room, state_event};
use serde_json::{Value, json};

const ROOM: &str = "!room:localhost";
const OTHER: &str = "!other:localhost";

async fn two_rooms(test: &str) -> App {
    let app = App::start(test).await;
    app.login("alice").await;
    app.sync_rooms(json!({
        ROOM: new_room(vec![member(ALICE, "join", None)], false),
        OTHER: new_room(vec![member(ALICE, "join", None)], false),
    }))
    .await;
    until_told(&app, ROOM, 1).await;
    until_told(&app, OTHER, 1).await;
    app
}

fn message(id: &str) -> Value {
    json!({
        "type": "m.room.message",
        "event_id": id,
        "sender": "@bob:localhost",
        "origin_server_ts": 5,
        "content": { "msgtype": "m.text", "body": "hello" },
    })
}

async fn until_told(app: &App, room: &str, times: usize) {
    app.heard
        .until(|heard| {
            let told = heard
                .iter()
                .filter(|heard| heard.name == "room_details_changed" && heard.data == room);
            told.count() >= times
        })
        .await;
}

fn told(app: &App, room: &str) -> usize {
    let told = app.heard.named("room_details_changed");
    told.iter().filter(|told| *told == room).count()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_rooms_whose_state_changed_need_reloading() {
    let app = two_rooms("only_rooms_whose_state_changed_need_reloading").await;
    let renamed = state_event("m.room.name", "", json!({ "name": "Lounge" }));

    app.sync_rooms(json!({
        ROOM: { "required_state": [], "timeline": [renamed] },
        OTHER: { "required_state": [], "timeline": [message("$hello")] },
    }))
    .await;

    until_told(&app, ROOM, 2).await;
    assert_eq!(told(&app, OTHER), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_alone_reloads_its_room() {
    let app = two_rooms("a_redaction_alone_reloads_its_room").await;
    let redaction = json!({
        "type": "m.room.redaction",
        "event_id": "$gone",
        "sender": ALICE,
        "redacts": "$name",
        "origin_server_ts": 6,
        "content": { "redacts": "$name" },
    });

    app.sync_rooms(json!({ ROOM: { "required_state": [], "timeline": [redaction] } }))
        .await;

    until_told(&app, ROOM, 2).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_the_user_left_is_not_reloaded() {
    let app = two_rooms("a_room_the_user_left_is_not_reloaded").await;
    let left = member(ALICE, "leave", None);
    let renamed = state_event("m.room.name", "", json!({ "name": "Other" }));

    app.sync_rooms(json!({
        ROOM: { "required_state": [left], "timeline": [] },
        OTHER: { "required_state": [renamed], "timeline": [] },
    }))
    .await;

    until_told(&app, OTHER, 2).await;
    assert_eq!(told(&app, ROOM), 1);
}
