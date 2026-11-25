//! What a timeline calls members before their member events arrive, as on a
//! server that ignores `$LAZY` and lists a room with only its latest message.

use super::{Chat, ROOM, event, room, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::runtime::{reload_members, testing::member};
use meteor_net::SendOptions;
use serde_json::{Value, json};

const CAROL: &str = "@carol:localhost";

fn by_carol(shown: &[Value]) -> Option<&Value> {
    shown.iter().find(|message| message["eventId"] == "$carol")
}

fn deleted(shown: &[Value]) -> Option<&Value> {
    shown.iter().find(|message| message["eventId"] == "$bob")
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unnamed_member_shows_by_their_localpart_until_their_name_comes() {
    let chat = Chat::start("names-first-frame", false).await;
    chat.say(vec![
        text("$bob", "soon gone", 1),
        event(
            "$carol",
            CAROL,
            2,
            json!({ "msgtype": "m.text", "body": "hi" }),
        ),
        json!({
            "type": "m.room.redaction",
            "event_id": "$gone",
            "sender": CAROL,
            "origin_server_ts": 3,
            "redacts": "$bob",
            "content": { "redacts": "$bob" },
        }),
    ])
    .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| by_carol(shown).is_some())
        .await;

    let first = chat.shown(&target);
    assert_eq!(
        by_carol(&first).map(|message| &message["senderName"]),
        Some(&json!("carol"))
    );
    assert_eq!(
        deleted(&first).map(|message| &message["content"]["redaction"]["redactedByName"]),
        Some(&json!("carol"))
    );

    chat.deliver(json!({ "required_state": [member(CAROL, "join", Some("Carol"))] }))
        .await;
    chat.until_shown(&target, |shown| {
        by_carol(shown).is_some_and(|message| message["senderName"] == "Carol")
            && deleted(shown)
                .is_some_and(|message| message["content"]["redaction"]["redactedByName"] == "Carol")
    })
    .await;
}

/// Opening a room fetches its members while the timeline shows already, and
/// sync won't bring them again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn members_fetched_after_opening_name_what_the_timeline_shows() {
    let chat = Chat::start("names-from-members", false).await;
    chat.say(vec![event(
        "$carol",
        CAROL,
        2,
        json!({ "msgtype": "m.text", "body": "hi" }),
    )])
    .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| by_carol(shown).is_some())
        .await;
    assert_eq!(
        by_carol(&chat.shown(&target)).map(|message| &message["senderName"]),
        Some(&json!("carol"))
    );

    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
        member(CAROL, "join", Some("Carol")),
    ];
    chat.app
        .server
        .state()
        .members
        .insert(ROOM.to_owned(), members);
    let reloaded = reload_members(&chat.session, room(), SendOptions::until_cancelled()).await;
    assert!(reloaded.is_ok(), "{reloaded:?}");
    chat.until_shown(&target, |shown| {
        by_carol(shown).is_some_and(|message| message["senderName"] == "Carol")
    })
    .await;
}
