//! What the room's state makes of the messages around it, however wild the
//! server's idea of that state is.

use super::{Chat, ROOM, event, must, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::runtime::testing::{member, new_room, state_event};
use crate::timelines::TimelineTarget;
use meteor_net::testing::Route;
use serde_json::{Value, json};

const MALLORY: &str = "@mallory:localhost";
const LATER_ROOM: &str = "!later:localhost";

fn poll_start() -> Value {
    let mut start = event(
        "$poll",
        BOB,
        1,
        json!({
            "org.matrix.msc1767.text": "Lunch?",
            "org.matrix.msc3381.poll.start": {
                "question": { "org.matrix.msc1767.text": "Lunch?" },
                "kind": "org.matrix.msc3381.poll.disclosed",
                "max_selections": 1,
                "answers": [
                    { "id": "a", "org.matrix.msc1767.text": "Yes" },
                    { "id": "b", "org.matrix.msc1767.text": "No" },
                ],
            },
        }),
    );
    start["type"] = json!("org.matrix.msc3381.poll.start");
    start
}

fn poll_end() -> Value {
    let mut end = event(
        "$end",
        MALLORY,
        2,
        json!({
            "org.matrix.msc1767.text": "Ended",
            "org.matrix.msc3381.poll.end": {},
            "m.relates_to": { "rel_type": "m.reference", "event_id": "$poll" },
        }),
    );
    end["type"] = json!("org.matrix.msc3381.poll.end");
    end
}

fn levels(content: Value) -> Value {
    state_event("m.room.power_levels", "", content)
}

/// A focused timeline can show a room before it is known: what its power
/// levels would allow is decided only once they arrive.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_end_of_a_poll_is_judged_once_the_power_levels_arrive() {
    let chat = Chat::start("poll-settles", false).await;
    chat.answer(|line, _| {
        line.contains("/context/").then(|| {
            Route::ok(json!({
                "event": poll_start(),
                "events_before": [],
                "events_after": [poll_end()],
                "start": "b0",
                "end": "f0",
                "state": [],
            }))
        })
    });
    let target = must(TimelineTarget::parse(LATER_ROOM, None, Some("$poll")));
    must(chat.session.timelines.open_focused(&target).await);
    chat.until_shown(&target, |shown| shown.len() == 1).await;
    assert_eq!(chat.shown(&target)[0]["content"]["poll"]["isClosed"], false);

    let arrived = json!({ "users": { ALICE: 100, MALLORY: 50 }, "redact": 50 });
    let mut room = new_room(vec![member(ALICE, "join", None)], false);
    if let Some(state) = room["required_state"].as_array_mut() {
        state.push(levels(arrived));
    }
    chat.app.sync_rooms(json!({ LATER_ROOM: room })).await;

    chat.until_shown(&target, |shown| {
        shown[0]["content"]["poll"]["isClosed"] == true
    })
    .await;
}

/// CVE-2025-59047 took clients down from a timeline's power level lookups.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_timeline_shows_messages_under_wild_power_levels() {
    let chat = Chat::start("wild-levels", false).await;
    let wild = json!({
        "users_default": 9_007_199_254_740_993_u64,
        "users": { ALICE: "a lot", BOB: -9_007_199_254_740_993_i64 },
        "notifications": "none",
    });
    chat.deliver(json!({
        "required_state": [levels(wild)],
        "timeline": [text("$a", "a", 1)],
    }))
    .await;

    let target = chat.open().await;

    chat.until_bodies(&target, &["a"]).await;
    chat.say(vec![text("$b", "b", 2)]).await;
    chat.until_bodies(&target, &["a", "b"]).await;
}

/// CVE-2025-66622 stalled accounts on a join rule that didn't read back.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_timeline_opens_on_a_room_with_a_custom_join_rule_and_a_bad_invite_beside_it() {
    let chat = Chat::start("custom-join-rule", false).await;
    let bad_invite = json!({
        "initial": true,
        "invite_state": [
            { "type": "m.room.join_rules", "state_key": "", "sender": 7,
              "content": { "join_rule": { "custom": true } } },
            "not an event",
        ],
    });
    let rule = state_event(
        "m.room.join_rules",
        "",
        json!({ "join_rule": "org.example.custom" }),
    );
    chat.app
        .sync_rooms(json!({
            "!bad:localhost": bad_invite,
            ROOM: { "required_state": [rule], "timeline": [text("$a", "a", 1)] },
        }))
        .await;

    let target = chat.open().await;
    chat.until_bodies(&target, &["a"]).await;

    let bad = must(ruma::RoomId::parse("!bad:localhost"));
    let invited = chat
        .session
        .timelines
        .open(&TimelineTarget::room(&bad))
        .await;
    assert!(invited.is_ok(), "{invited:?}");
    let next = new_room(vec![member(ALICE, "join", None)], false);
    chat.app
        .sync_rooms(json!({ "!next:localhost": next }))
        .await;
}

mod highlights {
    use super::*;

    fn mentioning_alice(mut message: Value) -> Value {
        message["content"]["m.mentions"] = json!({ "user_ids": [ALICE] });
        message
    }

    fn highlighted(chat: &Chat, target: &TimelineTarget) -> Vec<String> {
        chat.shown(target)
            .iter()
            .filter(|message| message["isHighlighted"] == true)
            .map(|message| message["body"].as_str().unwrap_or_default().to_owned())
            .collect()
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn mentions_of_others_highlight_and_own_messages_never_do() {
        let chat = Chat::start("highlights", false).await;
        let mut own = mentioning_alice(text("$own", "note to me", 3));
        own["sender"] = json!(ALICE);
        chat.say(vec![
            mentioning_alice(text("$mention", "hi me", 1)),
            text("$plain", "hello there", 2),
            own,
        ])
        .await;

        let target = chat.open().await;
        chat.until_shown(&target, |shown| shown.len() == 3).await;

        assert_eq!(highlighted(&chat, &target), ["hi me"]);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_room_mention_highlights_only_from_whoever_may_notify_the_room() {
        let chat = Chat::start("room_mention_highlights", false).await;
        let power = levels(json!({ "users": { BOB: 50 }, "notifications": { "room": 50 } }));
        chat.deliver(json!({ "required_state": [power] })).await;
        let room_mention = |id: &str, sender: &str, ts: u64| {
            let mut message = text(id, "@room lunch", ts);
            message["sender"] = json!(sender);
            message["content"]["m.mentions"] = json!({ "room": true });
            message
        };
        chat.say(vec![
            room_mention("$bob", BOB, 1),
            room_mention("$mallory", MALLORY, 2),
            text("$plain", "@room without the mention", 3),
        ])
        .await;

        let target = chat.open().await;
        chat.until_shown(&target, |shown| shown.len() == 3).await;

        let senders: Vec<_> = chat
            .shown(&target)
            .iter()
            .filter(|message| message["isHighlighted"] == true)
            .map(|message| message["senderId"].as_str().unwrap_or_default().to_owned())
            .collect();
        assert_eq!(senders, [BOB]);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_new_keyword_rule_highlights_loaded_messages() {
        let chat = Chat::start("keyword", false).await;
        chat.say(vec![text("$a", "a needle here", 1), text("$b", "hay", 2)])
            .await;
        let target = chat.open().await;
        chat.until_shown(&target, |shown| shown.len() == 2).await;
        assert!(highlighted(&chat, &target).is_empty());

        let rule = json!({
            "rule_id": "needle",
            "pattern": "needle",
            "default": false,
            "enabled": true,
            "actions": ["notify", { "set_tweak": "highlight" }],
        });
        let rules =
            json!({ "type": "m.push_rules", "content": { "global": { "content": [rule] } } });
        chat.app
            .sync_response(json!({}), json!({ "account_data": { "global": [rules] } }))
            .await;

        chat.until_shown(&target, |shown| shown[0]["isHighlighted"] == true)
            .await;
        assert_eq!(highlighted(&chat, &target), ["a needle here"]);
    }
}

/// A state key given twice is none to anything that parses the event, so
/// the room's facts are not read anew for it.
#[test]
fn an_event_repeating_its_state_key_is_no_state() {
    use crate::timelines::{RoomChange, note_state_of};
    use meteor_sync::RoomBatch;
    use ruma::{api::client::sync::sync_events::v5, serde::Raw};
    use serde_json::value::RawValue;

    let noted = |event: &str| {
        let mut room = v5::response::Room::new();
        room.timeline
            .push(Raw::from_json(must(RawValue::from_string(
                event.to_owned(),
            ))));
        let batch = RoomBatch {
            room: Some(room),
            ..RoomBatch::default()
        };
        let mut change = RoomChange::default();
        note_state_of(&batch, &mut change);
        change.facts
    };
    assert!(noted(r#"{"type":"m.room.name","state_key":""}"#));
    assert!(!noted(r#"{"type":"m.room.message"}"#));
    assert!(!noted(
        r#"{"type":"m.room.name","state_key":"a","state_key":""}"#
    ));
}
