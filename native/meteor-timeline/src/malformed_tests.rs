//! Whatever a room's members send, the timeline neither panics nor loses the
//! events around it: CVE-2025-59047 took clients down with extreme power
//! levels, and CVE-2025-66622 with a custom join rule.

use crate::{
    event::read_event,
    project::{RoomMessagePermissions, search_result_to_chat_message},
    testing::{
        ALICE, BOB, DISCLOSED, MALLORY, ME, MODERATOR, Room, edit, event, item_id, message,
        poll_end, poll_start, power_levels_of, reaction, redaction, stored, text, user, vote,
    },
};
use meteor_rules::polls::may_end_poll;
use ruma::{events::AnySyncTimelineEvent, serde::Raw};
use serde_json::{Value, json};

const MAX_LEVEL: i64 = 9_007_199_254_740_991;
const MIN_LEVEL: i64 = -9_007_199_254_740_991;

/// Applies `hostile` around a plain message, in both positions, reads every
/// item, and expects the plain message to be untouched.
fn assert_survives(hostile: &[Value]) {
    let plain = text("$plain", ALICE, 1, "still here");
    for plain_first in [true, false] {
        let mut room = Room::new();
        if plain_first {
            room.apply(&plain);
        }
        for event in hostile {
            room.apply(event);
        }
        if !plain_first {
            room.apply(&plain);
        }
        room.rendered();
        assert_eq!(room.message("$plain").body, "still here");
    }
}

#[test]
fn extreme_power_levels_judge_like_any_other() {
    let levels = power_levels_of(json!({
        "ban": MAX_LEVEL,
        "kick": MIN_LEVEL,
        "redact": MAX_LEVEL,
        "users_default": MIN_LEVEL,
        "events_default": MIN_LEVEL,
        "state_default": MAX_LEVEL,
        "events": { "m.room.message": MAX_LEVEL },
        "users": { MODERATOR: MAX_LEVEL, MALLORY: MIN_LEVEL },
    }));
    assert!(may_end_poll(user(MODERATOR), user(ALICE), Some(&levels)));
    assert!(!may_end_poll(user(MALLORY), user(ALICE), Some(&levels)));

    let top = RoomMessagePermissions::from_power_levels(&levels, user(MODERATOR));
    assert!(top.can_redact_others);
    assert!(top.can_send_room_message);
    let bottom = RoomMessagePermissions::from_power_levels(&levels, user(MALLORY));
    assert!(!bottom.can_redact_others);
    assert!(!bottom.can_send_room_message);
    assert!(!bottom.can_pin);
}

#[test]
fn a_poll_ends_by_extreme_power_levels_without_harm() {
    let mut room = Room::new();
    room.power_levels = Some(power_levels_of(json!({
        "redact": MIN_LEVEL,
        "users_default": MIN_LEVEL,
        "events_default": MIN_LEVEL,
        "users": { MALLORY: MIN_LEVEL, MODERATOR: MAX_LEVEL },
    })));
    room.apply(&poll_start("$p", ALICE, 1, DISCLOSED, 1));
    room.apply(&poll_end("$end", MALLORY, 2, "$p"));
    assert!(
        room.message("$p")
            .content
            .poll()
            .is_some_and(|poll| poll.is_closed)
    );
}

#[test]
fn power_level_state_of_any_shape_is_only_an_event() {
    for content in [
        json!({ "users": { ME: MAX_LEVEL }, "users_default": MIN_LEVEL }),
        json!({ "users": { ME: "not a number" } }),
        json!({ "users": "nobody" }),
        json!({ "ban": 1e300 }),
        json!({ "events": [1, 2] }),
    ] {
        let mut state = event("m.room.power_levels", "$s", ALICE, 2, content);
        state["state_key"] = json!("");
        assert_survives(&[state]);
    }
}

#[test]
fn a_custom_join_rule_is_only_an_event() {
    for content in [
        json!({ "join_rule": "org.example.custom" }),
        json!({ "join_rule": "org.example.custom", "allow": [{ "type": "x" }] }),
        json!({ "join_rule": "restricted", "allow": "everyone" }),
        json!({ "join_rule": 7 }),
        json!({}),
    ] {
        let mut state = event("m.room.join_rules", "$s", ALICE, 2, content);
        state["state_key"] = json!("");
        assert_survives(std::slice::from_ref(&state));
        assert!(Room::with(&[state]).item(&item_id("$s")).is_none());
    }
}

#[test]
fn events_without_what_places_them_are_dropped() {
    for hostile in [
        json!(null),
        json!([]),
        json!("text"),
        json!({}),
        json!({ "type": "m.room.message" }),
        json!({ "event_id": 7, "sender": ALICE, "origin_server_ts": 1, "type": "m.room.message" }),
        json!({ "event_id": "nodollar", "sender": ALICE, "origin_server_ts": 1, "type": "x" }),
        json!({ "event_id": "$x", "sender": "alice", "origin_server_ts": 1, "type": "x" }),
        json!({ "event_id": "$x", "sender": ALICE, "origin_server_ts": -1, "type": "x" }),
        json!({ "event_id": "$x", "sender": ALICE, "origin_server_ts": u64::MAX, "type": "x" }),
        json!({ "event_id": "$x", "sender": ALICE, "origin_server_ts": 1.5, "type": "x" }),
        json!({ "event_id": "$x", "sender": ALICE, "origin_server_ts": 1, "type": 7 }),
    ] {
        let mut room = Room::new();
        assert!(room.apply_stored(stored(&hostile)).is_empty(), "{hostile}");
        assert!(room.rendered().is_empty());
    }
}

#[test]
fn messages_with_bad_fields_show_nothing_and_harm_nothing() {
    for content in [
        json!(null),
        json!("text"),
        json!([]),
        json!({}),
        json!({ "msgtype": 7, "body": "x" }),
        json!({ "msgtype": "m.text", "body": 7 }),
        json!({ "msgtype": "m.image", "body": "x" }),
        json!({ "msgtype": "m.image", "body": "x", "url": 7 }),
        json!({ "msgtype": "m.image", "body": "x", "url": "not mxc", "info": { "w": -1 } }),
        json!({ "msgtype": "m.audio", "body": "x", "url": "mxc://a/b",
                "org.matrix.msc1767.audio": { "duration": u64::MAX, "waveform": [-1, 1e9] } }),
        json!({ "msgtype": "m.video", "body": "x", "url": "mxc://a/b",
                "info": { "duration": u64::MAX, "size": u64::MAX, "h": u64::MAX } }),
        json!({ "msgtype": "m.text", "body": "x", "m.relates_to": 7 }),
        json!({ "msgtype": "m.text", "body": "x", "m.relates_to": { "rel_type": 7 } }),
        json!({ "msgtype": "m.text", "body": "x", "m.relates_to": { "m.in_reply_to": 7 } }),
        json!({ "msgtype": "m.text", "body": "x", "format": "org.matrix.custom.html",
                "formatted_body": "<<<div><span data-mx-spoiler=<table><script>" }),
        json!({ "msgtype": "org.example.custom", "body": "x", "format": 7, "formatted_body": 7 }),
    ] {
        assert_survives(&[message("$hostile", MALLORY, 2, content)]);
    }
}

#[test]
fn poll_events_of_any_shape_harm_nothing() {
    let poll = |content| event("org.matrix.msc3381.poll.start", "$p", MALLORY, 2, content);
    for content in [
        json!({}),
        json!({ "org.matrix.msc3381.poll.start": 7 }),
        json!({ "org.matrix.msc3381.poll.start": { "question": {}, "answers": [] } }),
        json!({
            "org.matrix.msc1767.text": "q",
            "org.matrix.msc3381.poll.start": {
                "question": { "org.matrix.msc1767.text": "q" },
                "max_selections": 9_007_199_254_740_991_u64,
                "answers": [
                    { "id": "a", "org.matrix.msc1767.text": "A" },
                    { "id": "a", "org.matrix.msc1767.text": "B" },
                ],
            },
        }),
    ] {
        assert_survives(&[
            poll(content),
            vote("$v", BOB, 3, "$p", &["a", "a", "unknown"]),
            event(
                "org.matrix.msc3381.poll.response",
                "$bad",
                BOB,
                4,
                json!({
                    "org.matrix.msc3381.poll.response": { "answers": 7 },
                    "m.relates_to": { "rel_type": "m.reference", "event_id": "$p" },
                }),
            ),
            poll_end("$end", MALLORY, 5, "$p"),
        ]);
    }
}

#[test]
fn relations_going_nowhere_or_in_circles_harm_nothing() {
    let mut relates_to_itself = edit("$self", MALLORY, 2, "$self", "x");
    relates_to_itself["unsigned"] = json!({ "transaction_id": "t" });
    assert_survives(&[
        relates_to_itself,
        edit("$a", MALLORY, 3, "$b", "x"),
        edit("$b", MALLORY, 4, "$a", "x"),
        reaction("$r1", MALLORY, 5, "$r2", "x"),
        reaction("$r2", MALLORY, 6, "$r1", "x"),
        reaction("$r3", MALLORY, 7, "$r3", "x"),
        redaction("$d1", MALLORY, 8, "$d2"),
        redaction("$d2", MALLORY, 9, "$d1"),
        redaction("$d3", MALLORY, 10, "$d3"),
        redaction("$nothing", MALLORY, 11, "$never"),
    ]);
}

#[test]
fn unsigned_of_any_shape_harms_nothing() {
    for unsigned in [
        json!(7),
        json!({ "redacted_because": 7 }),
        json!({ "redacted_because": { "sender": 7, "content": 7 } }),
        json!({ "transaction_id": 7 }),
        json!({ "m.relations": 7 }),
        json!({ "m.relations": { "m.replace": 7 } }),
        json!({ "m.relations": { "m.replace": { "event_id": "$x" } } }),
        json!({ "m.relations": { "m.replace": edit("$e", ALICE, 3, "$hostile", "x") } }),
        json!({ "redacted_because": { "unsigned": { "redacted_because": { "unsigned": {} } } } }),
    ] {
        let mut hostile = text("$hostile", MALLORY, 2, "x");
        hostile["unsigned"] = unsigned;
        assert_survives(&[hostile]);
    }
}

#[test]
fn a_bundle_inside_a_bundle_is_not_followed() {
    let mut inner = edit("$inner", ALICE, 3, "$m", "inner");
    inner["unsigned"] =
        json!({ "m.relations": { "m.replace": edit("$deep", ALICE, 4, "$m", "deep") } });
    let mut original = text("$m", ALICE, 1, "original");
    original["unsigned"] = json!({ "m.relations": { "m.replace": inner } });
    assert_eq!(Room::with(&[original]).message("$m").body, "inner");
}

#[test]
fn a_search_result_of_any_shape_is_no_result() {
    for content in [json!(7), json!({}), json!({ "msgtype": 7 })] {
        let event = message("$found", MALLORY, 2, content);
        let raw: Raw<AnySyncTimelineEvent> = stored(&event).raw;
        assert!(
            search_result_to_chat_message(&raw, "M".to_owned(), None, user(ME)).is_none(),
            "{event}"
        );
    }
}

#[test]
fn a_thread_summary_ruma_refuses_costs_the_root_nothing_but_the_summary() {
    let mut root = text("$root", ALICE, 1, "still here");
    root["unsigned"] = json!({
        "m.relations": {
            "m.thread": { "latest_event": { "content": {} }, "count": 2 },
        },
    });
    let mut room = Room::new();
    room.apply(&root);

    assert_eq!(room.message("$root").body, "still here");
}

#[test]
fn an_event_that_is_unreadable_itself_stays_so_without_its_summary() {
    let mut event = text("$bad", ALICE, 1, "x");
    event["content"]["msgtype"] = json!(5);
    event["unsigned"] = json!({ "m.relations": { "m.thread": { "count": 2 } } });
    assert!(read_event(&stored(&event).raw).is_err());
}
