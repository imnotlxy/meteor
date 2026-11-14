//! Unread counts, recounted from the events.

use super::{
    BOB, Fixture, ME, ROOM, TestResult, edit_by, encrypted, encrypted_relation, event, in_thread,
    joined_room, member, redacted_copy, redaction, room_id, rules_with_display_name, text, text_by,
    update,
};
use crate::rooms::tests::state_event;
use meteor_dto::RoomNotificationModeData;
use ruma::{event_id, owned_event_id};
use serde_json::{Value, json};
use std::collections::BTreeSet;

const IGNORED: &str = "@ignored:localhost";

async fn with_three_messages(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture
        .joined(
            ROOM,
            vec![text("$a", "one"), text("$b", "two"), text("$c", "three")],
        )
        .await?;
    Ok(fixture)
}

async fn with_a_first_history(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture
        .global_data("m.push_rules", rules_with_display_name())
        .await?;
    let history = vec![
        text("$a", "one"),
        text("$b", "hello Me"),
        text("$c", "three"),
    ];
    fixture.sync_room(ROOM, joined_room(history)).await?;
    Ok(fixture)
}

fn read_receipt_of(event_id: &str) -> Value {
    json!({ "receipts": { "rooms": { ROOM: {
        "type": "m.receipt",
        "content": { event_id: { "m.read": { ME: { "ts": 1 } } } },
    } } } })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_first_history_with_no_receipt_counts_what_the_server_sent() -> TestResult {
    let fixture = with_a_first_history("first-history").await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 1));
    let state = fixture.model.unread_state(room_id(ROOM)).await?;
    assert_eq!(state.map(|state| state.unread_messages), Some(3));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn account_data_coming_along_counts_a_first_history_all_the_same() -> TestResult {
    let fixture = Fixture::new("first-response").await?;
    let history = vec![text("$a", "one"), text("$b", "two")];
    fixture
        .sync(json!({
            "rooms": { ROOM: joined_room(history) },
            "extensions": { "account_data": { "global": [{
                "type": "m.push_rules",
                "content": rules_with_display_name(),
            }] } },
        }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (2, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_comes_after_a_first_history_counts() -> TestResult {
    let fixture = with_a_first_history("after-first-history").await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![text("$d", "four"), text("$e", "hello Me")]),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (5, 2));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_first_history_with_its_receipt_counts_what_came_after_that() -> TestResult {
    let fixture = Fixture::new("first-history-receipt").await?;
    let history = vec![text("$a", "one"), text("$b", "two"), text("$c", "three")];
    fixture
        .sync(json!({
            "rooms": { ROOM: joined_room(history) },
            "extensions": read_receipt_of("$a"),
        }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (2, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_receipt_outside_of_a_first_history_starts_it_the_same() -> TestResult {
    let fixture = Fixture::new("first-history-old-receipt").await?;
    let history = vec![text("$a", "one"), text("$b", "two")];
    fixture
        .sync(json!({
            "rooms": { ROOM: joined_room(history) },
            "extensions": read_receipt_of("$long-gone"),
        }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (2, 0));

    fixture
        .sync_room(ROOM, update(vec![text("$c", "three")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_of_the_user_in_a_first_history_reads_what_came_before() -> TestResult {
    let fixture = Fixture::new("first-history-own").await?;
    let history = vec![
        text("$a", "one"),
        text_by(ME, "$b", "mine"),
        text("$c", "three"),
    ];
    fixture.sync_room(ROOM, joined_room(history)).await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn more_of_a_first_history_coming_later_changes_nothing() -> TestResult {
    let fixture = with_a_first_history("wider-window").await?;
    fixture
        .sync_room(
            ROOM,
            json!({ "initial": true, "timeline": [
                text("$older", "older"),
                text("$a", "one"),
                text("$b", "hello Me"),
                text("$c", "three"),
            ] }),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_start_of_the_count_survives_a_restart() -> TestResult {
    let fixture = with_a_first_history("first-history-restart").await?;
    fixture
        .sync_room(ROOM, update(vec![text("$d", "four")]))
        .await?;
    let fixture = fixture.reopened().await?;
    assert_eq!(fixture.counts(ROOM)?, (4, 1));

    fixture
        .global_data("m.ignored_user_list", json!({ "ignored_users": {} }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (4, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_joined_from_an_invite_starts_its_history_the_same() -> TestResult {
    let fixture = Fixture::new("first-history-invite").await?;
    let invite = json!({ "initial": true, "invite_state": [{
        "type": "m.room.member",
        "state_key": ME,
        "sender": BOB,
        "content": { "membership": "invite" },
    }] });
    fixture.sync_room(ROOM, invite).await?;
    fixture
        .sync_room(ROOM, joined_room(vec![text("$a", "from before")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn with_no_history_at_first_all_that_comes_is_unread() -> TestResult {
    let fixture = with_three_messages("no-receipt").await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_what_comes_after_the_receipt_is_unread() -> TestResult {
    let fixture = with_three_messages("after-receipt").await?;
    fixture.receipt(ROOM, "$b", json!({ "ts": 1 })).await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    let state = fixture.model.unread_state(room_id(ROOM)).await?;
    assert_eq!(
        state.and_then(|state| state.read_up_to),
        Some(owned_event_id!("$b"))
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_receipt_for_an_older_event_takes_nothing_back() -> TestResult {
    let fixture = with_three_messages("older-receipt").await?;
    fixture.receipt(ROOM, "$c", json!({ "ts": 1 })).await?;
    fixture.receipt(ROOM, "$a", json!({ "ts": 2 })).await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_receipt_for_an_event_yet_to_arrive_counts_when_it_does() -> TestResult {
    let fixture = with_three_messages("receipt-first").await?;
    fixture.receipt(ROOM, "$later", json!({ "ts": 1 })).await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    fixture
        .sync_room(ROOM, update(vec![text("$later", "four")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_private_receipt_reads_as_well() -> TestResult {
    let fixture = with_three_messages("private-receipt").await?;
    fixture
        .sync(json!({ "extensions": { "receipts": { "rooms": { ROOM: {
            "type": "m.receipt",
            "content": { "$c": { "m.read.private": { ME: { "ts": 1 } } } },
        } } } } }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_receipts_of_others_read_nothing() -> TestResult {
    let fixture = with_three_messages("others-receipt").await?;
    fixture
        .sync(json!({ "extensions": { "receipts": { "rooms": { ROOM: {
            "type": "m.receipt",
            "content": { "$c": { "m.read": { BOB: { "ts": 1 } } } },
        } } } } }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_receipt_inside_a_thread_leaves_the_room_unread() -> TestResult {
    let fixture = with_three_messages("thread-receipt").await?;
    fixture
        .receipt(ROOM, "$c", json!({ "ts": 1, "thread_id": "$a" }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_receipt_for_the_main_timeline_reads_it() -> TestResult {
    let fixture = with_three_messages("main-receipt").await?;
    fixture
        .receipt(ROOM, "$c", json!({ "ts": 1, "thread_id": "main" }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_own_message_reads_what_came_before() -> TestResult {
    let fixture = with_three_messages("own-message").await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![text_by(ME, "$mine", "hi"), text("$d", "four")]),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn messages_in_threads_do_not_count() -> TestResult {
    let fixture = Fixture::new("threads").await?;
    fixture
        .joined(
            ROOM,
            vec![text("$root", "root"), in_thread("$reply", "$root", "reply")],
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn edits_and_reactions_leave_no_unread_message() -> TestResult {
    let fixture = Fixture::new("edits").await?;
    fixture
        .joined(
            ROOM,
            vec![
                text("$a", "one"),
                edit_by(BOB, "$edit", "$a", "uno"),
                event(
                    BOB,
                    "$reaction",
                    "m.reaction",
                    json!({ "m.relates_to": {
                        "rel_type": "m.annotation", "event_id": "$a", "key": "x",
                    } }),
                ),
            ],
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    let state = fixture.model.unread_state(room_id(ROOM)).await?;
    assert_eq!(state.map(|state| state.unread_messages), Some(1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_taken_back_stays_notified_of_until_read() -> TestResult {
    let fixture = with_three_messages("redacted").await?;
    fixture
        .sync_room(ROOM, update(vec![redaction("$r", "$b")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    let state = fixture.model.unread_state(room_id(ROOM)).await?;
    assert_eq!(state.map(|state| state.unread_messages), Some(2));

    fixture
        .sync(json!({ "extensions": read_receipt_of("$c") }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thread_reply_taken_back_stays_out_of_the_room_counts() -> TestResult {
    let fixture = with_three_messages("redacted-reply").await?;
    fixture
        .sync_room(ROOM, update(vec![in_thread("$reply", "$a", "aside")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));

    fixture
        .sync_room(ROOM, update(vec![redaction("$r", "$reply")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn events_repeated_after_a_reconnect_count_once() -> TestResult {
    let fixture = with_three_messages("repeated").await?;
    fixture
        .sync_room(ROOM, update(vec![text("$b", "two"), text("$c", "three")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_counts_survive_a_restart() -> TestResult {
    let fixture = with_three_messages("restart").await?;
    fixture.receipt(ROOM, "$a", json!({ "ts": 1 })).await?;
    let fixture = fixture.reopened().await?;
    assert_eq!(fixture.counts(ROOM)?, (2, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn someone_ignored_counts_for_nothing_until_no_longer_ignored() -> TestResult {
    let fixture = with_three_messages("ignored").await?;
    fixture
        .global_data(
            "m.ignored_user_list",
            json!({ "ignored_users": { BOB: {} } }),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    fixture
        .global_data("m.ignored_user_list", json!({ "ignored_users": {} }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_of_the_user_reaches_messages_stored_earlier() -> TestResult {
    let fixture = Fixture::new("member-renamed").await?;
    fixture
        .global_data("m.push_rules", rules_with_display_name())
        .await?;
    fixture
        .joined(ROOM, vec![text("$a", "is Zebra around?")])
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    fixture
        .sync_room(
            ROOM,
            json!({ "required_state": [member(ME, "join", Some("Zebra"))] }),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    Ok(())
}

fn rules_only_notifying_one_to_one_rooms() -> Value {
    let mut ruleset = serde_json::to_value(ruma::push::Ruleset::server_default(ruma::user_id!(
        "@me:localhost"
    )))
    .unwrap_or_default();
    if let Some(rules) = ruleset["underride"].as_array_mut() {
        for rule in rules {
            if rule["rule_id"] == json!(".m.rule.message") {
                rule["enabled"] = json!(false);
            }
        }
    }
    json!({ "global": ruleset })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_in_the_member_count_reaches_messages_stored_earlier() -> TestResult {
    let fixture = with_three_messages("member-count").await?;
    fixture
        .global_data("m.push_rules", rules_only_notifying_one_to_one_rooms())
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    fixture
        .sync_room(ROOM, json!({ "joined_count": 3 }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

fn rules_muting(room: &str) -> Value {
    let mut ruleset = serde_json::to_value(ruma::push::Ruleset::server_default(ruma::user_id!(
        "@me:localhost"
    )))
    .unwrap_or_default();
    if let Some(rules) = ruleset["override"].as_array_mut() {
        rules.insert(
            0,
            json!({
                "rule_id": room,
                "default": false,
                "enabled": true,
                "conditions": [{ "kind": "event_match", "key": "room_id", "pattern": room }],
                "actions": [],
            }),
        );
    }
    json!({ "global": ruleset })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn new_push_rules_reach_messages_stored_earlier() -> TestResult {
    let fixture = with_three_messages("push-rules").await?;
    assert_eq!(
        fixture.row(ROOM)?["notificationMode"],
        serde_json::to_value(RoomNotificationModeData::AllMessages)?
    );
    fixture
        .global_data("m.push_rules", rules_muting(ROOM))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    assert_eq!(
        fixture.row(ROOM)?["notificationMode"],
        serde_json::to_value(RoomNotificationModeData::Mute)?
    );
    fixture
        .global_data(
            "m.push_rules",
            json!({ "global": ruma::push::Ruleset::server_default(ruma::user_id!("@me:localhost")) }),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_mention_counts_as_one_only_from_whoever_may_notify_the_room() -> TestResult {
    let fixture = Fixture::new("room-mention").await?;
    let mut room = joined_room(Vec::new());
    if let Some(state) = room["required_state"].as_array_mut() {
        state.push(state_event(
            "m.room.power_levels",
            "",
            json!({ "users": { BOB: 50 }, "notifications": { "room": 50 } }),
        ));
    }
    fixture.sync_room(ROOM, room).await?;
    let room_mention = |sender: &str, id: &str| {
        event(
            sender,
            id,
            "m.room.message",
            json!({ "msgtype": "m.text", "body": "@room lunch", "m.mentions": { "room": true } }),
        )
    };
    fixture
        .sync_room(
            ROOM,
            update(vec![
                room_mention(BOB, "$bob"),
                room_mention("@member:localhost", "$other"),
            ]),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (2, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_late_decryption_counts_the_mention_it_reveals() -> TestResult {
    let fixture = Fixture::new("late-mention").await?;
    fixture
        .sync_room(ROOM, joined_room(vec![encrypted("$secret")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    assert_eq!(
        fixture.row(ROOM)?["lastMessage"]["preview"]["type"],
        json!("unableToDecrypt")
    );
    fixture
        .decrypt(
            ROOM,
            "$secret",
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "hey",
                "m.mentions": { "user_ids": [ME] },
            }),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("hey"));
    assert_eq!(fixture.row(ROOM)?["lastMessage"]["isMention"], json!(true));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_late_decryption_drops_what_turns_out_not_to_notify() -> TestResult {
    let fixture = Fixture::new("late-no-notify").await?;
    fixture.joined(ROOM, vec![encrypted("$secret")]).await?;
    fixture
        .decrypt(
            ROOM,
            "$secret",
            "m.call.invite",
            json!({ "call_id": "1", "version": 1 }),
        )
        .await?;
    let state = fixture.model.unread_state(room_id(ROOM)).await?;
    assert_eq!(state.map(|state| state.unread_messages), Some(0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_undecrypted_reaction_is_not_unread() -> TestResult {
    let fixture = Fixture::new("undecrypted-reaction").await?;
    fixture
        .joined(ROOM, vec![text("$a", "one"), text_by(ME, "$b", "two")])
        .await?;
    let holds = fixture
        .sync_room_held(
            ROOM,
            update(vec![encrypted_relation("$r", "m.annotation", "$a")]),
        )
        .await?;
    drop(holds);
    fixture.model.refresh(BTreeSet::new()).await?;
    let unread_messages = async || {
        let state = fixture.model.unread_state(room_id(ROOM)).await?;
        Ok::<_, Box<dyn std::error::Error>>(state.map(|state| state.unread_messages))
    };
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    assert_eq!(unread_messages().await?, Some(0));
    fixture
        .decrypt(
            ROOM,
            "$r",
            "m.reaction",
            json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": "$a", "key": "x" } }),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    assert_eq!(unread_messages().await?, Some(0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn reading_locally_counts_at_once() -> TestResult {
    let fixture = with_three_messages("local-read").await?;
    fixture
        .model
        .mark_read_locally(&room_id(ROOM), owned_event_id!("$c"))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    fixture
        .sync_room(ROOM, update(vec![text("$d", "four")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_echo_of_the_receipt_ends_the_local_read() -> TestResult {
    let fixture = with_three_messages("echo").await?;
    let room = room_id(ROOM);
    fixture
        .model
        .mark_read_locally(&room, owned_event_id!("$c"))
        .await?;
    fixture.receipt(ROOM, "$c", json!({ "ts": 1 })).await?;
    let state = fixture.model.unread_state(room).await?.ok_or("no room")?;
    assert_eq!(state.local_read_echo, None);
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_newer_receipt_passes_the_local_read() -> TestResult {
    let fixture = with_three_messages("passed-echo").await?;
    let room = room_id(ROOM);
    fixture
        .model
        .mark_read_locally(&room, owned_event_id!("$a"))
        .await?;
    fixture.receipt(ROOM, "$c", json!({ "ts": 1 })).await?;
    let state = fixture.model.unread_state(room).await?.ok_or("no room")?;
    assert_eq!(state.local_read_echo, None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_receipt_that_never_went_out_gives_the_counts_back() -> TestResult {
    let fixture = with_three_messages("failed-receipt").await?;
    let room = room_id(ROOM);
    fixture
        .model
        .mark_read_locally(&room, owned_event_id!("$c"))
        .await?;
    fixture.model.restore_local_read(&room, None).await?;
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_newer_read_replaces_what_waits_and_knows_the_echo_before_both() -> TestResult {
    let fixture = with_three_messages("newer-read").await?;
    let room = room_id(ROOM);
    let read = fixture.model.begin_read(&room, "m.read".to_owned()).await?;
    assert_eq!(
        read.and_then(|read| read.event_id),
        Some(owned_event_id!("$c"))
    );
    assert_eq!(fixture.counts(ROOM)?, (0, 0));

    fixture
        .sync_room(ROOM, update(vec![text("$d", "four")]))
        .await?;
    let read = fixture.model.begin_read(&room, "m.read".to_owned()).await?;

    let read = read.ok_or("nothing to tell")?;
    assert_eq!(read.event_id, Some(owned_event_id!("$d")));
    assert_eq!(read.echo_before, None);
    assert_eq!(fixture.model.pending_read(&room).await?, Some(read));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_with_nothing_unread_leaves_nothing_to_tell() -> TestResult {
    let fixture = with_three_messages("nothing-to-tell").await?;
    let room = room_id(ROOM);
    fixture.receipt(ROOM, "$c", json!({ "ts": 1 })).await?;

    let read = fixture.model.begin_read(&room, "m.read".to_owned()).await?;

    assert_eq!(read, None);
    assert_eq!(fixture.model.pending_read(&room).await?, None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_by_the_stored_receipt_stays_read_after_a_restart() -> TestResult {
    let fixture = with_three_messages("stale-count").await?;
    fixture.receipt(ROOM, "$c", json!({ "ts": 1 })).await?;
    let fixture = fixture.reopened().await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mark_is_kept_apart_from_the_counts() -> TestResult {
    let fixture = with_three_messages("mark").await?;
    fixture
        .room_data(ROOM, "m.marked_unread", json!({ "unread": true }))
        .await?;
    assert_eq!(fixture.row(ROOM)?["isMarkedUnread"], json!(true));
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unstable_mark_counts_until_a_stable_flag_settles_it() -> TestResult {
    let fixture = with_three_messages("unstable-mark").await?;
    fixture
        .room_data(ROOM, "com.famedly.marked_unread", json!({ "unread": true }))
        .await?;
    assert_eq!(fixture.row(ROOM)?["isMarkedUnread"], json!(true));
    fixture
        .room_data(ROOM, "m.marked_unread", json!({ "unread": false }))
        .await?;
    assert_eq!(fixture.row(ROOM)?["isMarkedUnread"], json!(false));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unstable_mark_next_to_a_stable_flag_is_found() -> TestResult {
    let fixture = with_three_messages("unstable-found").await?;
    fixture
        .room_data(ROOM, "m.marked_unread", json!({ "unread": false }))
        .await?;
    fixture
        .room_data(ROOM, "com.famedly.marked_unread", json!({ "unread": true }))
        .await?;
    assert!(
        fixture
            .model
            .stored_mark(room_id(ROOM))
            .await?
            .unstable_marked
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cleared_unstable_mark_is_not_cleared_again() -> TestResult {
    let fixture = with_three_messages("unstable-clear").await?;
    fixture
        .room_data(
            ROOM,
            "com.famedly.marked_unread",
            json!({ "unread": false }),
        )
        .await?;
    assert!(
        !fixture
            .model
            .stored_mark(room_id(ROOM))
            .await?
            .unstable_marked
    );
    Ok(())
}

fn mention(id: &str) -> Value {
    event(
        BOB,
        id,
        "m.room.message",
        json!({
            "msgtype": "m.text",
            "body": "hey",
            "m.mentions": { "user_ids": [ME] },
        }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn unread_mentions_list_the_counted_messages_oldest_first() -> TestResult {
    let fixture = Fixture::new("mentions").await?;
    fixture
        .joined(
            ROOM,
            vec![
                mention("$read"),
                text("$plain", "hi"),
                mention("$a"),
                mention("$b"),
            ],
        )
        .await?;
    fixture.receipt(ROOM, "$read", json!({ "ts": 1 })).await?;
    let mentions = fixture.model.unread_mentions(room_id(ROOM)).await?;
    assert_eq!(mentions, [event_id!("$a"), event_id!("$b")]);
    assert_eq!(fixture.counts(ROOM)?.1, 2);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_adding_a_mention_lists_the_message_it_changed() -> TestResult {
    let fixture = Fixture::new("mention-edit").await?;
    let mut edit = edit_by(BOB, "$edit", "$a", "hey");
    edit["content"]["m.mentions"] = json!({ "user_ids": [ME] });
    let mut second_edit = edit_by(BOB, "$edit2", "$a", "hey you");
    second_edit["content"]["m.mentions"] = json!({ "user_ids": [ME] });
    fixture
        .joined(ROOM, vec![text("$a", "plain"), edit, second_edit])
        .await?;
    let mentions = fixture.model.unread_mentions(room_id(ROOM)).await?;
    assert_eq!(mentions, [event_id!("$a")]);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_foreign_edit_lists_no_mention() -> TestResult {
    let fixture = Fixture::new("mention-foreign").await?;
    let mut edit = edit_by("@mallory:localhost", "$edit", "$a", "hey");
    edit["content"]["m.mentions"] = json!({ "user_ids": [ME] });
    fixture
        .joined(ROOM, vec![text("$a", "plain"), edit])
        .await?;
    let mentions = fixture.model.unread_mentions(room_id(ROOM)).await?;
    assert!(mentions.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn mentions_in_threads_and_taken_back_are_not_listed() -> TestResult {
    let fixture = Fixture::new("mention-hidden").await?;
    let mut threaded = in_thread("$reply", "$root", "hey");
    threaded["content"]["m.mentions"] = json!({ "user_ids": [ME] });
    fixture
        .joined(
            ROOM,
            vec![
                text("$root", "root"),
                threaded,
                mention("$gone"),
                redaction("$r", "$gone"),
            ],
        )
        .await?;
    let mentions = fixture.model.unread_mentions(room_id(ROOM)).await?;
    assert!(mentions.is_empty());
    Ok(())
}

async fn with_a_mention_taken_back(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture
        .joined(ROOM, vec![text("$a", "one"), mention("$gone")])
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (2, 1));
    fixture
        .sync_room(ROOM, update(vec![redaction("$r", "$gone")]))
        .await?;
    Ok(fixture)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mention_taken_back_stays_counted_until_read() -> TestResult {
    let fixture = with_a_mention_taken_back("mention-gone").await?;
    assert_eq!(fixture.counts(ROOM)?, (2, 1));
    let mentions = fixture.model.unread_mentions(room_id(ROOM)).await?;
    assert!(mentions.is_empty());

    fixture
        .sync(json!({ "extensions": read_receipt_of("$r") }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mention_taken_back_survives_a_recount_after_a_restart() -> TestResult {
    let fixture = with_a_mention_taken_back("mention-gone-restart")
        .await?
        .reopened()
        .await?;
    fixture
        .global_data("m.push_rules", rules_with_display_name())
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (2, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mention_taken_back_in_the_batch_it_came_in_counts() -> TestResult {
    let fixture = Fixture::new("mention-gone-at-once").await?;
    fixture
        .joined(ROOM, vec![mention("$gone"), redaction("$r", "$gone")])
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mention_reaching_the_store_after_its_redaction_counts() -> TestResult {
    let fixture = Fixture::new("mention-after-redaction").await?;
    fixture
        .joined(ROOM, vec![redaction("$r", "$gone"), mention("$gone")])
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mention_a_redacted_copy_replaces_stays_counted() -> TestResult {
    let fixture = Fixture::new("mention-copy").await?;
    fixture.joined(ROOM, vec![mention("$gone")]).await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![redacted_copy(BOB, "$gone", "m.room.message")]),
        )
        .await?;
    fixture
        .global_data("m.push_rules", rules_with_display_name())
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_decrypted_mention_taken_back_stays_counted() -> TestResult {
    let fixture = Fixture::new("mention-decrypted-gone").await?;
    fixture.joined(ROOM, vec![encrypted("$secret")]).await?;
    fixture
        .decrypt(
            ROOM,
            "$secret",
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "hey",
                "m.mentions": { "user_ids": [ME] },
            }),
        )
        .await?;
    fixture
        .sync_room(ROOM, update(vec![redaction("$r", "$secret")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_mention_read_before_it_was_taken_back_stays_read() -> TestResult {
    let fixture = Fixture::new("mention-read-gone").await?;
    fixture
        .joined(ROOM, vec![mention("$gone"), text("$b", "two")])
        .await?;
    fixture
        .sync(json!({ "extensions": read_receipt_of("$b") }))
        .await?;
    fixture
        .sync_room(ROOM, update(vec![redaction("$r", "$gone")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn refreshing_a_room_that_is_settled_changes_nothing() -> TestResult {
    let fixture = with_three_messages("idempotent").await?;
    let before = fixture.model.snapshot().revision;
    fixture
        .model
        .refresh(BTreeSet::from([room_id(ROOM)]))
        .await?;
    assert_eq!(fixture.model.snapshot().revision, before);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn power_levels_decide_who_can_notify_the_room() -> TestResult {
    let fixture = Fixture::new("room-mention").await?;
    let mut entry = joined_room(Vec::new());
    entry["required_state"]
        .as_array_mut()
        .ok_or("no state")?
        .push(state_event(
            "m.room.power_levels",
            "",
            json!({ "users": { BOB: 0 }, "notifications": { "room": 50 } }),
        ));
    fixture.sync_room(ROOM, entry).await?;
    let mention = event(
        BOB,
        "$all",
        "m.room.message",
        json!({
            "msgtype": "m.text",
            "body": "@room hello",
            "m.mentions": { "room": true },
        }),
    );
    fixture.sync_room(ROOM, update(vec![mention])).await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    fixture
        .sync_room(
            ROOM,
            json!({ "required_state": [state_event(
                "m.room.power_levels",
                "",
                json!({ "users": { BOB: 50 }, "notifications": { "room": 50 } }),
            )] }),
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    Ok(())
}

/// Adding to the counts is only a shortcut: with everything that can come in
/// behind what is counted, it has to end where counting from nothing ends.
#[tokio::test(crate = "crate::testing::scoped")]
async fn adding_to_the_counts_ends_where_a_recount_does() -> TestResult {
    let fixture = Fixture::new("incremental").await?;
    fixture
        .global_data(
            "m.ignored_user_list",
            json!({ "ignored_users": { IGNORED: {} } }),
        )
        .await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let mut mention = text("$mention", "you there?");
    mention["content"]["m.mentions"] = json!({ "user_ids": [ME] });
    let steps = vec![
        vec![text("$b", "two")],
        vec![mention],
        vec![edit_by(BOB, "$edit", "$b", "dos")],
        vec![in_thread("$reply", "$a", "aside")],
        vec![text_by(IGNORED, "$ignored", "noise")],
        vec![state_event("m.room.topic", "", json!({ "topic": "t" }))],
        vec![encrypted("$sealed")],
        vec![text("$c", "three"), text("$d", "four")],
        vec![text_by(ME, "$own", "me"), text("$e", "after me")],
        vec![text("$f", "more"), redaction("$r", "$e")],
    ];
    for timeline in steps {
        fixture.sync_room(ROOM, update(timeline)).await?;
        let added = fixture.model.unread_state(room_id(ROOM)).await?;
        fixture
            .model
            .refresh(BTreeSet::from([room_id(ROOM)]))
            .await?;
        assert_eq!(fixture.model.unread_state(room_id(ROOM)).await?, added);
    }
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_echo_settles_when_a_message_comes_in() -> TestResult {
    let fixture = with_three_messages("echo-then-message").await?;
    fixture
        .model
        .mark_read_locally(&room_id(ROOM), owned_event_id!("$c"))
        .await?;
    assert_eq!(fixture.counts(ROOM)?.0, 0);
    fixture
        .sync_room(ROOM, update(vec![text("$d", "four")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?.0, 1);
    fixture
        .model
        .refresh(BTreeSet::from([room_id(ROOM)]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?.0, 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_read_marker_stays_with_a_message_of_the_user_coming_in() -> TestResult {
    let fixture = with_three_messages("own-message-marker").await?;
    fixture
        .sync_room(ROOM, update(vec![text_by(ME, "$own", "me")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?.0, 0);
    let state = fixture.model.unread_state(room_id(ROOM)).await?;
    assert_eq!(
        state.and_then(|state| state.read_up_to),
        Some(owned_event_id!("$own"))
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_of_the_power_levels_reaches_messages_stored_earlier() -> TestResult {
    let fixture = Fixture::new("power-recount").await?;
    let mut room_mention = text("$a", "@room look");
    room_mention["content"]["m.mentions"] = json!({ "room": true });
    fixture.joined(ROOM, vec![room_mention]).await?;
    assert_eq!(fixture.counts(ROOM)?.1, 0);
    let levels = state_event(
        "m.room.power_levels",
        "",
        json!({ "users": { BOB: 100 }, "users_default": 0 }),
    );
    fixture
        .sync_room(ROOM, json!({ "required_state": [levels] }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?.1, 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_of_the_member_count_reaches_messages_stored_earlier() -> TestResult {
    let fixture = Fixture::new("count-recount").await?;
    fixture
        .global_data(
            "m.push_rules",
            json!({ "global": { "underride": [{
                "rule_id": "pairs",
                "default": false,
                "enabled": true,
                "conditions": [{ "kind": "room_member_count", "is": "3" }],
                "actions": ["notify"],
            }] } }),
        )
        .await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    assert_eq!(fixture.counts(ROOM)?.0, 0);
    fixture
        .sync_room(ROOM, json!({ "joined_count": 3 }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?.0, 1);
    Ok(())
}

/// The answer of a server that leaves the user out of the required state.
fn without_own_member(timeline: Vec<Value>) -> Value {
    json!({
        "initial": true,
        "required_state": [member(BOB, "join", Some("Bob"))],
        "timeline": timeline,
        "joined_count": 2,
        "invited_count": 0,
    })
}

async fn with_own_member_unknown(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture
        .global_data("m.push_rules", rules_with_display_name())
        .await?;
    let history = vec![text("$a", "one"), text("$b", "hello Me")];
    fixture.sync_room(ROOM, without_own_member(history)).await?;
    Ok(fixture)
}

async fn members_answer(fixture: &Fixture) -> TestResult {
    let asked = fixture.model.members_asked(&room_id(ROOM)).await?;
    let chunk = vec![serde_json::from_value(member(ME, "join", Some("Me")))?];
    fixture
        .model
        .store_all_members(&room_id(ROOM), asked.into(), chunk.into())
        .await?;
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_notifies_with_the_own_member_unknown() -> TestResult {
    let fixture = with_own_member_unknown("own-unknown").await?;
    fixture
        .sync_room(ROOM, update(vec![text("$c", "hello Me")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    let state = fixture.model.unread_state(room_id(ROOM)).await?;
    assert_eq!(state.map(|state| state.unread_messages), Some(3));
    assert!(
        fixture
            .model
            .unread_mentions(room_id(ROOM))
            .await?
            .is_empty()
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_own_member_in_the_timeline_tells_the_rules_nothing() -> TestResult {
    let fixture = with_own_member_unknown("own-in-timeline").await?;
    let join = member(ME, "join", Some("Me"));
    fixture
        .sync_room(ROOM, update(vec![join, text("$c", "three")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn members_loaded_start_the_count_from_there() -> TestResult {
    let fixture = with_own_member_unknown("own-from-members").await?;
    members_answer(&fixture).await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));

    fixture
        .sync_room(ROOM, update(vec![text("$c", "hello Me")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_own_member_in_the_required_state_counts_what_comes_with_it() -> TestResult {
    let fixture = with_own_member_unknown("own-from-state").await?;
    let answer = json!({
        "required_state": [member(ME, "join", Some("Me"))],
        "timeline": [text("$c", "three")],
    });
    fixture.sync_room(ROOM, answer).await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_recount_leaves_what_arrived_unjudged_silent() -> TestResult {
    let fixture = with_own_member_unknown("own-unknown-recount").await?;
    members_answer(&fixture).await?;
    fixture
        .sync_room(ROOM, update(vec![text("$c", "three")]))
        .await?;
    let fixture = fixture.reopened().await?;
    fixture
        .global_data("m.ignored_user_list", json!({ "ignored_users": {} }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_receipt_does_not_make_what_arrived_unjudged_notify() -> TestResult {
    let fixture = with_own_member_unknown("own-unknown-receipt").await?;
    fixture
        .sync_room(ROOM, update(vec![text("$c", "three")]))
        .await?;
    fixture
        .sync(json!({ "extensions": read_receipt_of("$a") }))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    let state = fixture.model.unread_state(room_id(ROOM)).await?;
    assert_eq!(state.map(|state| state.unread_messages), Some(2));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn joining_again_needs_the_own_member_again() -> TestResult {
    let fixture = with_own_member_unknown("own-rejoin").await?;
    members_answer(&fixture).await?;
    let left = json!({ "required_state": [member(ME, "leave", None)], "timeline": [] });
    fixture.sync_room(ROOM, left).await?;
    fixture
        .sync_room(ROOM, without_own_member(vec![text("$c", "three")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}
