//! The narrow ways of working a row out give what the whole way gives: each
//! test here takes two accounts through the same responses, one the narrow
//! way and one the whole way, and compares what the list shows of them.

use super::{
    BOB, Fixture, ME, ROOM, TestResult, encrypted, encrypted_relation, event, joined_room, me,
    member, redacted_copy, redaction, room_id, rules, state_event, text, text_by, update,
};
use crate::rooms::{
    AcceptedWrites, ApplyContext, RoomRules, UnreadState,
    account::AccountView,
    apply::power_of,
    apply_batch,
    event_log::{store_unplaced, stored_event, walk_newest_first, with_decrypted},
    room_summary, state,
};
use meteor_store::{MetaKey, Staleness, StoreError, StoredEvent, SyncConnection};
use ruma::{EventId, OwnedRoomId, serde::Raw};
use serde_json::{Map, Value, json};
use std::{collections::BTreeSet, ops::ControlFlow, sync::Arc};

const OTHER: &str = "!other:localhost";

fn message(body: &str) -> Value {
    json!({ "msgtype": "m.text", "body": body })
}

fn mention() -> Value {
    json!({ "msgtype": "m.text", "body": "hey", "m.mentions": { "user_ids": [ME] } })
}

fn encrypted_by(sender: &str, id: &str) -> Value {
    let mut event = encrypted(id);
    event["sender"] = json!(sender);
    event
}

/// What decrypting an event gave.
struct Clear {
    id: &'static str,
    event_type: &'static str,
    content: Value,
}

fn clear(id: &'static str, event_type: &'static str, content: Value) -> Clear {
    Clear {
        id,
        event_type,
        content,
    }
}

impl Clear {
    /// The stored event with this taken in, as the timeline has it: what the
    /// clear event relates to goes with it.
    fn taken_in(&self, event: &StoredEvent) -> Result<StoredEvent, serde_json::Error> {
        let decrypted = json!({
            "type": self.event_type,
            "content": self.content,
            "event_id": event.event_id,
            "sender": event.sender,
            "origin_server_ts": 1,
            "room_id": event.room_id,
        });
        let raw = Raw::new(&decrypted)?.cast_unchecked();
        Ok(with_decrypted(event, raw, Vec::new()))
    }
}

async fn stored(fixture: &Fixture, id: &str) -> Result<StoredEvent, Box<dyn std::error::Error>> {
    let event_id = EventId::parse(id)?;
    let event = fixture
        .store
        .read(move |tx| tx.event(&room_id(ROOM), &event_id))
        .await?;
    Ok(event.ok_or("the event is not stored")?)
}

/// Stores what decrypting gave and has the row take it in within the same
/// write, as the timeline does.
async fn decrypt_the_narrow_way(fixture: &Fixture, clear: &Clear) -> TestResult {
    let counted = stored(fixture, clear.id).await?;
    let decrypted = clear.taken_in(&counted)?;
    let rows = fixture.model.row_refresh();
    let touched = fixture
        .store
        .write_replayable(move |tx| {
            tx.put_event(&decrypted)?;
            rows.run_decrypted(tx, vec![counted])
        })
        .await?;
    fixture.model.publish_refreshed(touched).await?;
    Ok(())
}

/// Stores what decrypting gave and then works the whole row out, the way
/// every decryption went before a row could take one in by itself.
async fn decrypt_the_whole_way(fixture: &Fixture, clear: &Clear) -> TestResult {
    let decrypted = clear.taken_in(&stored(fixture, clear.id).await?)?;
    fixture
        .store
        .write_replayable(move |tx| tx.put_event(&decrypted))
        .await?;
    fixture
        .model
        .refresh(BTreeSet::from([room_id(ROOM)]))
        .await?;
    Ok(())
}

async fn shown(fixture: &Fixture) -> Result<(UnreadState, Value), Box<dyn std::error::Error>> {
    let state = fixture.model.unread_state(room_id(ROOM)).await?;
    Ok((state.ok_or("the room is not stored")?, fixture.row(ROOM)?))
}

/// Takes `timeline` and then `later` responses, decrypts `clears` one after
/// the other, and returns what the room shows before them and after each:
/// the same whichever way the row took them in.
async fn after_decrypting(
    name: &str,
    timeline: Vec<Value>,
    later: Vec<Value>,
    clears: Vec<Clear>,
) -> Result<Vec<(UnreadState, Value)>, Box<dyn std::error::Error>> {
    let narrow = Fixture::new(&format!("{name}-narrow")).await?;
    let whole = Fixture::new(&format!("{name}-whole")).await?;
    for fixture in [&narrow, &whole] {
        fixture.joined(ROOM, timeline.clone()).await?;
        for body in &later {
            fixture.sync(body.clone()).await?;
        }
    }
    let before = shown(&narrow).await?;
    assert_eq!(before, shown(&whole).await?, "{name}");
    let mut steps = vec![before];
    for clear in clears {
        decrypt_the_narrow_way(&narrow, &clear).await?;
        decrypt_the_whole_way(&whole, &clear).await?;
        let narrowly = shown(&narrow).await?;
        assert_eq!(narrowly, shown(&whole).await?, "{name}: {}", clear.id);
        steps.push(narrowly);
    }
    // A restart reads the rows the narrow way stored.
    let narrow = narrow.reopened().await?;
    assert_eq!(shown(&narrow).await?, shown(&whole).await?, "{name}");
    Ok(steps)
}

fn counts(shown: &(UnreadState, Value)) -> (u64, u64, u64) {
    let state = &shown.0;
    (
        state.notification_count,
        state.highlight_count,
        state.unread_messages,
    )
}

fn receipt_for(event_id: &str) -> Value {
    json!({ "extensions": { "receipts": { "rooms": { ROOM: {
        "type": "m.receipt",
        "content": { event_id: { "m.read": { ME: { "ts": 1 } } } },
    } } } } })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_decrypted_message_counts_as_a_recount_has_it() -> TestResult {
    let steps = after_decrypting(
        "decrypted-message",
        vec![text("$a", "one"), encrypted("$e"), text("$b", "two")],
        Vec::new(),
        vec![clear("$e", "m.room.message", message("hi"))],
    )
    .await?;
    assert_eq!(counts(&steps[1]), (3, 0, 3));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_decrypted_mention_highlights_as_a_recount_has_it() -> TestResult {
    let steps = after_decrypting(
        "decrypted-mention",
        vec![text("$a", "one"), encrypted("$e"), encrypted("$f")],
        Vec::new(),
        vec![
            clear("$f", "m.room.message", mention()),
            clear("$e", "m.room.message", mention()),
        ],
    )
    .await?;
    assert_eq!(counts(&steps[0]), (3, 0, 3));
    assert_eq!(counts(&steps[1]), (3, 1, 3));
    assert_eq!(counts(&steps[2]), (3, 2, 3));
    Ok(())
}

/// A reaction is no message, which only shows once it is decrypted when the
/// wire event does not say what it relates to.
#[tokio::test(crate = "crate::testing::scoped")]
async fn what_decrypts_to_no_message_stops_counting_as_one() -> TestResult {
    let reaction = json!({
        "m.relates_to": { "rel_type": "m.annotation", "event_id": "$a", "key": "+" },
    });
    let steps = after_decrypting(
        "decrypted-reaction",
        vec![
            text("$a", "one"),
            encrypted("$e"),
            encrypted_relation("$known", "m.annotation", "$a"),
        ],
        Vec::new(),
        vec![
            clear("$e", "m.reaction", reaction.clone()),
            clear("$known", "m.reaction", reaction),
        ],
    )
    .await?;
    assert_eq!(steps[0].0.unread_messages, 2);
    assert_eq!(steps[1].0.unread_messages, 1);
    assert_eq!(steps[2].0.unread_messages, 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_decrypts_into_a_thread_or_an_edit_counts_as_a_recount_has_it() -> TestResult {
    let reply = json!({
        "msgtype": "m.text",
        "body": "in the thread",
        "m.relates_to": { "rel_type": "m.thread", "event_id": "$a" },
    });
    let edit = json!({
        "msgtype": "m.text",
        "body": "* hey",
        "m.new_content": mention(),
        "m.mentions": { "user_ids": [ME] },
        "m.relates_to": { "rel_type": "m.replace", "event_id": "$a" },
    });
    let steps = after_decrypting(
        "decrypted-relations",
        vec![text("$a", "one"), encrypted("$reply"), encrypted("$edit")],
        Vec::new(),
        vec![
            clear("$reply", "m.room.message", reply),
            clear("$edit", "m.room.message", edit),
        ],
    )
    .await?;
    assert_eq!(steps[0].0.unread_messages, 3);
    assert_eq!(steps[1].0.unread_messages, 2);
    assert_eq!(steps[2].0.unread_messages, 1);
    Ok(())
}

/// The count ended at what the user sent, which is read from then on, so it
/// still ends there when the message turns out to be a reply in a thread.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_users_own_message_turning_out_a_thread_reply_counts_as_a_recount_has_it() -> TestResult
{
    let reply = json!({
        "msgtype": "m.text",
        "body": "in the thread",
        "m.relates_to": { "rel_type": "m.thread", "event_id": "$a" },
    });
    let steps = after_decrypting(
        "decrypted-own",
        vec![
            text("$a", "one"),
            text("$b", "two"),
            encrypted_by(ME, "$mine"),
            text("$c", "three"),
        ],
        Vec::new(),
        vec![clear("$mine", "m.room.message", reply)],
    )
    .await?;
    assert_eq!(steps[0].0.unread_messages, 1);
    assert_eq!(steps[1].0.unread_messages, 1);
    Ok(())
}

/// A reply of the user's in a thread says nothing of the main timeline, but
/// an edit of theirs there does: once the event turns out to be one, the
/// count ends at it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_users_own_reply_turning_out_an_edit_ends_the_count_there() -> TestResult {
    let mut mine = encrypted_relation("$mine", "m.thread", "$a");
    mine["sender"] = json!(ME);
    let edit = json!({
        "msgtype": "m.text",
        "body": "* one",
        "m.new_content": message("one"),
        "m.relates_to": { "rel_type": "m.replace", "event_id": "$sent" },
    });
    let steps = after_decrypting(
        "decrypted-own-edit",
        vec![
            text("$a", "one"),
            text("$b", "two"),
            mine,
            text("$c", "three"),
        ],
        Vec::new(),
        vec![clear("$mine", "m.room.message", edit)],
    )
    .await?;
    assert_eq!(steps[0].0.unread_messages, 3);
    assert_eq!(steps[1].0.unread_messages, 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_decrypted_behind_what_the_user_read_changes_no_count() -> TestResult {
    let steps = after_decrypting(
        "decrypted-read",
        vec![encrypted("$e"), text("$a", "one"), text("$b", "two")],
        vec![receipt_for("$a")],
        vec![clear("$e", "m.room.message", mention())],
    )
    .await?;
    assert_eq!(counts(&steps[0]), (1, 0, 1));
    assert_eq!(counts(&steps[1]), (1, 0, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_decrypted_beside_a_redaction_counts_as_a_recount_has_it() -> TestResult {
    let steps = after_decrypting(
        "decrypted-redaction",
        vec![
            text("$a", "one"),
            encrypted("$e"),
            text("$gone", "two"),
            redaction("$r", "$gone"),
            encrypted("$f"),
        ],
        Vec::new(),
        vec![
            clear("$e", "m.room.message", mention()),
            clear("$f", "m.room.message", message("last")),
        ],
    )
    .await?;
    assert_eq!(steps[0].0.highlight_count, 0);
    assert_eq!(steps[2].0.highlight_count, 1);
    Ok(())
}

/// What arrived before the user's own member event was known never notifies,
/// decrypted or not.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_from_before_the_users_member_was_known_stays_silent() -> TestResult {
    let narrow = Fixture::new("decrypted-silent-narrow").await?;
    let whole = Fixture::new("decrypted-silent-whole").await?;
    for fixture in [&narrow, &whole] {
        let mut room = joined_room(vec![encrypted("$early")]);
        room["required_state"] = json!([member(BOB, "join", Some("Bob"))]);
        fixture.sync_room(ROOM, room).await?;
        let known = json!({
            "required_state": [member(ME, "join", Some("Me"))],
            "timeline": [encrypted("$late")],
        });
        fixture.sync_room(ROOM, known).await?;
    }
    for id in ["$early", "$late"] {
        let clear = clear(id, "m.room.message", mention());
        decrypt_the_narrow_way(&narrow, &clear).await?;
        decrypt_the_whole_way(&whole, &clear).await?;
        assert_eq!(shown(&narrow).await?, shown(&whole).await?, "{id}");
    }
    assert_eq!(counts(&shown(&narrow).await?), (1, 1, 2));
    Ok(())
}

/// An echo waiting for its receipt settles in a recount, so the narrow way
/// takes one.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_decrypted_while_a_read_waits_for_its_receipt_counts_as_a_recount_has_it()
-> TestResult {
    let narrow = Fixture::new("decrypted-echo-narrow").await?;
    let whole = Fixture::new("decrypted-echo-whole").await?;
    let clear = clear("$e", "m.room.message", mention());
    for fixture in [&narrow, &whole] {
        fixture
            .joined(ROOM, vec![text("$a", "one"), encrypted("$e")])
            .await?;
        let read = EventId::parse("$a")?;
        fixture
            .model
            .mark_read_locally(&room_id(ROOM), read)
            .await?;
    }
    decrypt_the_narrow_way(&narrow, &clear).await?;
    decrypt_the_whole_way(&whole, &clear).await?;
    assert_eq!(shown(&narrow).await?, shown(&whole).await?);
    assert_eq!(counts(&shown(&narrow).await?), (1, 1, 1));
    Ok(())
}

fn many_rooms(rooms: usize, body: &str) -> Value {
    let mut entries = Map::new();
    for number in 0..rooms {
        let id = format!("$in{number}");
        entries.insert(
            format!("!room{number}:localhost"),
            joined_room(vec![text(&id, body)]),
        );
    }
    json!({ "rooms": entries })
}

fn every_row(fixture: &Fixture) -> Result<Vec<Value>, serde_json::Error> {
    let rows = fixture.model.snapshot().rows;
    rows.iter()
        .map(|row| serde_json::from_slice(&row.encoded))
        .collect()
}

async fn stale_rooms(fixture: &Fixture) -> Result<Vec<OwnedRoomId>, StoreError> {
    fixture
        .store
        .read(|tx| tx.stale_rooms(Staleness::Summary))
        .await
}

async fn all_rooms(fixture: &Fixture) -> Result<BTreeSet<OwnedRoomId>, StoreError> {
    let rooms = fixture.store.read(|tx| tx.rooms()).await?;
    Ok(rooms.into_iter().map(|room| room.room_id).collect())
}

fn rules_event() -> Value {
    json!({ "extensions": { "account_data": {
        "global": [{ "type": "m.push_rules", "content": super::rules_with_display_name() }],
    } } })
}

/// More rooms than one write works out, so the rows come in several.
const ROOMS_FOR_SEVERAL_WRITES: usize = 150;

#[tokio::test(crate = "crate::testing::scoped")]
async fn rows_worked_out_after_new_push_rules_are_what_one_write_gives() -> TestResult {
    let a_few_at_a_time = Fixture::new("rules-in-turns").await?;
    let at_once = Fixture::new("rules-at-once").await?;
    for fixture in [&a_few_at_a_time, &at_once] {
        fixture
            .sync(many_rooms(ROOMS_FOR_SEVERAL_WRITES, "Me, look"))
            .await?;
        assert_eq!(fixture.counts("!room7:localhost")?, (1, 0));
    }

    let outcome = a_few_at_a_time.sync(rules_event()).await?;
    assert!(outcome.rows_left_stale);
    assert_eq!(outcome.changed_rooms, all_rooms(&a_few_at_a_time).await?);

    at_once.sync(rules_event()).await?;
    at_once.model.refresh(all_rooms(&at_once).await?).await?;
    assert_eq!(every_row(&a_few_at_a_time)?, every_row(&at_once)?);
    for number in [0, 7, ROOMS_FOR_SEVERAL_WRITES - 1] {
        let room = format!("!room{number}:localhost");
        assert_eq!(a_few_at_a_time.counts(&room)?, (1, 1), "{room}");
    }
    assert_eq!(
        stale_rooms(&a_few_at_a_time).await?,
        Vec::<OwnedRoomId>::new()
    );
    Ok(())
}

/// The response and its `pos` are committed, and the process ends before the
/// rows it reached were worked out: they say so, and the next start does it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn rows_left_stale_by_a_response_are_worked_out_on_the_next_start() -> TestResult {
    let fixture = Fixture::new("rules-then-restart").await?;
    fixture
        .sync(many_rooms(ROOMS_FOR_SEVERAL_WRITES, "Me, look"))
        .await?;
    let batch = fixture.next_batch(rules_event())?;
    let pos = batch.pos.clone();
    let outcome = fixture
        .store
        .write_replayable(move |tx| {
            let rules = rules();
            let context = ApplyContext {
                user_id: &me(),
                rules: &rules,
                received_at: super::received_at(),
                pack_revisions: &Default::default(),
                accepted: &AcceptedWrites::default(),
            };
            let outcome = apply_batch(tx, &batch, &context)?;
            tx.set_sync_pos(SyncConnection::Rooms, &batch.pos)?;
            Ok(outcome)
        })
        .await?;
    assert!(outcome.rows_left_stale);
    assert_eq!(outcome.changed_rooms, BTreeSet::new());
    let stale = fixture
        .store
        .read(|tx| tx.stale_rooms(Staleness::Row))
        .await?;
    assert_eq!(stale.len(), ROOMS_FOR_SEVERAL_WRITES);
    assert_eq!(fixture.counts("!room7:localhost")?, (1, 0));

    let fixture = fixture.reopened().await?;

    let stored_pos = fixture
        .store
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await?;
    assert_eq!(stored_pos, Some(pos));
    assert_eq!(stale_rooms(&fixture).await?, Vec::<OwnedRoomId>::new());
    for number in [0, 7, ROOMS_FOR_SEVERAL_WRITES - 1] {
        let room = format!("!room{number}:localhost");
        assert_eq!(fixture.counts(&room)?, (1, 1), "{room}");
    }
    Ok(())
}

/// A row that is to be worked out again is worked out whole by whoever gets
/// to it first, however little that one came for.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_stale_row_is_worked_out_whole_by_a_narrow_refresh() -> TestResult {
    let fixture = Fixture::new("stale-then-narrow").await?;
    fixture.joined(ROOM, vec![text("$a", "Me, look")]).await?;
    let rules = json!({ "type": "m.push_rules", "content": super::rules_with_display_name() });
    let rules = Raw::new(&rules)?.cast_unchecked();
    fixture
        .store
        .write_replayable(move |tx| {
            tx.put_account_data(&ruma::events::GlobalAccountDataEventType::PushRules, &rules)?;
            tx.mark_rooms_stale(Staleness::Row)
        })
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));

    fixture
        .model
        .refresh_shown(BTreeSet::from([room_id(ROOM)]))
        .await?;

    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    assert_eq!(stale_rooms(&fixture).await?, Vec::<OwnedRoomId>::new());
    Ok(())
}

fn direct_event(content: Value) -> Value {
    json!({ "extensions": { "account_data": {
        "global": [{ "type": "m.direct", "content": content }],
    } } })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_of_direct_chats_reaches_the_rooms_it_names_as_working_all_out_does() -> TestResult
{
    let narrow = Fixture::new("direct-narrow").await?;
    let whole = Fixture::new("direct-whole").await?;
    let steps = [
        json!({ BOB: [ROOM] }),
        json!({ BOB: [ROOM, OTHER], "@carol:localhost": ["!room1:localhost"] }),
        json!({ BOB: [OTHER], "carol@example.org": ["!room1:localhost", OTHER] }),
        json!({}),
    ];
    for fixture in [&narrow, &whole] {
        fixture.sync(many_rooms(3, "one")).await?;
        fixture.joined(ROOM, vec![text("$a", "one")]).await?;
        fixture.joined(OTHER, vec![text("$b", "two")]).await?;
    }
    for (step, content) in steps.into_iter().enumerate() {
        let outcome = narrow.sync(direct_event(content.clone())).await?;
        assert!(!outcome.rows_left_stale);
        whole.sync(direct_event(content)).await?;
        whole.model.refresh(all_rooms(&whole).await?).await?;
        assert_eq!(every_row(&narrow)?, every_row(&whole)?, "step {step}");
    }
    assert_eq!(narrow.row(ROOM)?["isDirect"], json!(false));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_of_direct_chats_names_the_rooms_it_changed() -> TestResult {
    let fixture = Fixture::new("direct-named").await?;
    fixture.sync(many_rooms(3, "one")).await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    fixture.joined(OTHER, vec![text("$b", "two")]).await?;

    let first = fixture.sync(direct_event(json!({ BOB: [ROOM] }))).await?;
    assert_eq!(first.changed_rooms, BTreeSet::from([room_id(ROOM)]));
    assert_eq!(fixture.row(ROOM)?["isDirect"], json!(true));

    let moved = fixture.sync(direct_event(json!({ BOB: [OTHER] }))).await?;
    assert_eq!(
        moved.changed_rooms,
        BTreeSet::from([room_id(ROOM), room_id(OTHER)])
    );
    assert_eq!(fixture.row(ROOM)?["isDirect"], json!(false));
    assert_eq!(fixture.row(OTHER)?["isDirect"], json!(true));
    Ok(())
}

/// Servers write the rules back in their own words after a change made here.
#[tokio::test(crate = "crate::testing::scoped")]
async fn push_rules_that_say_the_same_in_other_words_leave_the_rows_alone() -> TestResult {
    let fixture = Fixture::new("rules-reworded").await?;
    fixture.joined(ROOM, vec![text("$a", "Me, look")]).await?;
    fixture.sync(rules_event()).await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 1));

    let mut reworded = super::rules_with_display_name();
    reworded["device"] = json!({});
    let outcome = fixture
        .sync(json!({ "extensions": { "account_data": {
            "global": [{ "type": "m.push_rules", "content": reworded }],
        } } }))
        .await?;

    assert!(!outcome.rows_left_stale);
    assert_eq!(outcome.changed_rooms, BTreeSet::new());
    assert_eq!(
        outcome.changed_account_data,
        [ruma::events::GlobalAccountDataEventType::PushRules]
    );
    assert_eq!(fixture.counts(ROOM)?, (1, 1));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_restart_hands_out_the_rows_as_they_were() -> TestResult {
    let fixture = Fixture::new("stored-rows").await?;
    fixture.sync(many_rooms(5, "one")).await?;
    fixture
        .joined(ROOM, vec![text("$a", "one"), encrypted("$e")])
        .await?;
    fixture.sync(direct_event(json!({ BOB: [ROOM] }))).await?;
    let before = every_row(&fixture)?;
    assert_eq!(before.len(), 6);
    assert_eq!(stale_rooms(&fixture).await?, Vec::<OwnedRoomId>::new());

    let fixture = fixture.reopened().await?;

    assert_eq!(every_row(&fixture)?, before);
    Ok(())
}

/// Rows a store holds from before rows were stored, or from another build:
/// none is handed out as it is.
#[tokio::test(crate = "crate::testing::scoped")]
async fn rows_another_build_stored_are_encoded_anew_on_start() -> TestResult {
    let fixture = Fixture::new("rows-of-another-build").await?;
    fixture
        .sync(many_rooms(ROOMS_FOR_SEVERAL_WRITES, "one"))
        .await?;
    let before = every_row(&fixture)?;
    let room = room_id("!room7:localhost");
    let outdated = room.clone();
    fixture
        .store
        .write_replayable(move |tx| {
            tx.set_meta(MetaKey::ListedRowsStamp, b"another build")?;
            let row = meteor_store::ListedSummary {
                summary: Some(br#"{"id":"what another build made of it"}"#),
                unread: 9,
                mentions: 9,
                stale: Staleness::Fresh,
            };
            tx.set_listed_row(&outdated, &row)
        })
        .await?;

    let fixture = fixture.reopened().await?;

    assert_eq!(every_row(&fixture)?, before);
    assert_eq!(stale_rooms(&fixture).await?, Vec::<OwnedRoomId>::new());
    let stored = fixture.store.read(move |tx| tx.listed_row(&room)).await?;
    let stored = stored.and_then(|row| row.summary).ok_or("no stored row")?;
    let stored: Value = serde_json::from_slice(&stored)?;
    assert_eq!(stored["id"], json!("!room7:localhost"));
    assert!(before.contains(&stored));
    Ok(())
}

/// The setting decides how a row words its message, so rows stored under the
/// other setting are not this one's: the row is what reading the room under
/// this setting gives.
#[tokio::test(crate = "crate::testing::scoped")]
async fn rows_stored_under_another_setting_are_encoded_anew_on_start() -> TestResult {
    let fixture = Fixture::new("rows-of-another-setting").await?;
    fixture.model.set_hide_unknown_msgtypes(false).await?;
    let unknown = event(
        BOB,
        "$odd",
        "m.room.message",
        json!({ "msgtype": "org.example.odd", "body": "odd" }),
    );
    fixture
        .joined(ROOM, vec![text("$a", "one"), unknown])
        .await?;
    let before = fixture.row(ROOM)?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$odd"));

    let fixture = fixture.reopened().await?;

    let read = fixture
        .store
        .read(|tx| {
            let account = AccountView::read(tx, &me())?;
            let room = tx.room(&room_id(ROOM))?.ok_or(StoreError::Closed)?;
            room_summary(tx, &room, &rules(), &account)
        })
        .await?;
    let read = serde_json::to_value(read.ok_or("the room has no row")?)?;
    assert_eq!(fixture.row(ROOM)?, read);
    assert_ne!(read, before);
    assert_eq!(stale_rooms(&fixture).await?, Vec::<OwnedRoomId>::new());
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));

    let showing = Arc::new(RoomRules::new(false, |draft| {
        String::from_utf8(draft.to_vec()).ok()
    }));
    let fixture = fixture.reopened_with(showing).await?;

    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$odd"));
    assert_eq!(fixture.row(ROOM)?, before);
    assert_eq!(stale_rooms(&fixture).await?, Vec::<OwnedRoomId>::new());
    Ok(())
}

/// A redaction that reaches the store outside of sync, as with a page of
/// history, takes the words out of the stored row in the same write.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_takes_the_words_out_of_the_stored_row() -> TestResult {
    let fixture = Fixture::new("stored-row-redacted").await?;
    fixture
        .joined(ROOM, vec![text("$secret", "the secret")])
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("the secret"));
    let copy = redacted_copy(BOB, "$secret", "m.room.message");
    let copy = stored_event(&room_id(ROOM), &Raw::new(&copy)?.cast_unchecked())
        .ok_or("the copy is no event")?;

    let redacted = fixture
        .store
        .write_replayable(move |tx| store_unplaced(tx, &copy, &me()))
        .await?;

    assert!(redacted);
    let stored = fixture
        .store
        .read(|tx| tx.listed_row(&room_id(ROOM)))
        .await?
        .ok_or("the room is not stored")?;
    assert_eq!(stored.summary, None);
    assert_eq!(stored.stale, Staleness::Row);
    fixture
        .model
        .publish_refreshed(BTreeSet::from([room_id(ROOM)]))
        .await?;
    assert!(!fixture.row(ROOM)?.to_string().contains("the secret"));
    let fixture = fixture.reopened().await?;
    assert!(!fixture.row(ROOM)?.to_string().contains("the secret"));
    Ok(())
}

/// Everyone's power is set in one statement, to what setting each member's
/// by itself gave.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_of_power_levels_gives_every_member_the_power_the_levels_give() -> TestResult {
    for (name, version) in [("powers-v11", "11"), ("powers-v12", "12")] {
        let fixture = Fixture::new(name).await?;
        let mut room = joined_room(vec![text("$a", "one")]);
        let state = room["required_state"].as_array_mut().ok_or("no state")?;
        let mut create = state_event("m.room.create", "", json!({ "room_version": version }));
        create["sender"] = json!("@creator:localhost");
        state.push(create);
        for user in ["@creator:localhost", "@carol:localhost", "@dave:localhost"] {
            state.push(member(user, "join", None));
        }
        fixture.sync_room(ROOM, room).await?;

        let levels = json!({
            "users": { BOB: 50, "@carol:localhost": -3, "@gone:localhost": 100 },
            "users_default": 7,
        });
        let levels = state_event("m.room.power_levels", "", levels);
        fixture
            .sync_room(ROOM, json!({ "required_state": [levels] }))
            .await?;

        let powers = fixture
            .store
            .read(|tx| {
                let room = room_id(ROOM);
                let levels = state::power_levels(tx, &room)?;
                let members = tx.members(&room)?.into_iter();
                Ok(members
                    .map(|member| {
                        let given = power_of(&levels, &member.user_id);
                        (member.user_id.to_string(), member.power, given)
                    })
                    .collect::<Vec<_>>())
            })
            .await?;
        assert_eq!(powers.len(), 5, "{name}");
        for (user, stored, given) in &powers {
            assert_eq!(stored, given, "{name}: {user}");
        }
        let power = |user: &str| {
            let found = powers.iter().find(|(member, ..)| member == user);
            found.map(|(_, stored, _)| *stored)
        };
        assert_eq!(power(BOB), Some(50), "{name}");
        assert_eq!(power("@carol:localhost"), Some(-3), "{name}");
        assert_eq!(power("@dave:localhost"), Some(7), "{name}");
        let creators_power = if version == "12" { i64::MAX } else { 7 };
        assert_eq!(power("@creator:localhost"), Some(creators_power), "{name}");
    }
    Ok(())
}

/// The end of the timeline is read once per batch, and the batch still fills
/// chunks to their size and goes on in the next.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_long_batch_fills_chunk_after_chunk_in_order() -> TestResult {
    let fixture = Fixture::new("long-batch").await?;
    fixture.sync_room(ROOM, joined_room(Vec::new())).await?;
    let ids = |range: std::ops::Range<usize>| -> Vec<String> {
        range.map(|number| format!("$m{number}")).collect()
    };
    let batch = |ids: &[String]| update(ids.iter().map(|id| text_by(BOB, id, "x")).collect());
    fixture.sync_room(ROOM, batch(&ids(0..300))).await?;
    fixture.sync_room(ROOM, batch(&ids(300..305))).await?;

    let (newest_first, fills) = fixture
        .store
        .read(|tx| {
            let room = room_id(ROOM);
            let mut newest_first = Vec::new();
            walk_newest_first(tx, &room, |event| {
                newest_first.push(event.event_id.to_string());
                Ok(ControlFlow::<()>::Continue(()))
            })?;
            let mut fills = Vec::new();
            for chunk in tx.chunks(&room)? {
                fills.push(tx.chunk_fill(&room, chunk.chunk_id)?.0);
            }
            fills.sort_unstable();
            Ok((newest_first, fills))
        })
        .await?;
    let mut expected = ids(0..305);
    expected.reverse();
    assert_eq!(newest_first, expected);
    assert_eq!(fills, [49, 128, 128]);
    Ok(())
}

fn ignoring(user: &str) -> Value {
    json!({ "type": "m.ignored_user_list", "content": { "ignored_users": { user: {} } } })
}

/// The old room is reached twice by one response: the list of ignored users
/// has every row worked out again, and the room that replaced it changing
/// hands has the old room's row read anew. The second is no substitute for
/// the first.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_row_read_anew_for_a_linked_room_is_still_worked_out_for_new_rules() -> TestResult {
    let narrow = Fixture::new("linked-and-rules-narrow").await?;
    let whole = Fixture::new("linked-and-rules-whole").await?;
    let mut old = joined_room(vec![text("$a", "from Bob")]);
    let tombstone = json!({ "body": "moved", "replacement_room": OTHER });
    let state = old["required_state"].as_array_mut().ok_or("no state")?;
    state.push(state_event("m.room.tombstone", "", tombstone));
    let both = json!({
        "rooms": { OTHER: joined_room(Vec::new()) },
        "extensions": { "account_data": { "global": [ignoring(BOB)] } },
    });
    for fixture in [&narrow, &whole] {
        fixture.sync_room(ROOM, old.clone()).await?;
        assert_eq!(fixture.counts(ROOM)?, (1, 0));
        assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
        fixture.sync(both.clone()).await?;
    }
    whole.model.refresh(all_rooms(&whole).await?).await?;

    assert_eq!(narrow.counts(ROOM)?, (0, 0));
    assert_eq!(narrow.preview_event(ROOM)?, None);
    assert_eq!(every_row(&narrow)?, every_row(&whole)?);
    assert_eq!(stale_rooms(&narrow).await?, Vec::<OwnedRoomId>::new());
    let narrow = narrow.reopened().await?;
    assert_eq!(every_row(&narrow)?, every_row(&whole)?);
    Ok(())
}

/// Another device changed `m.direct` and sync has yet to bring that, when a
/// change made here takes in the server's whole copy: every room it says
/// something else of shows it, not only the one the change was about.
#[tokio::test(crate = "crate::testing::scoped")]
async fn direct_chats_taken_in_outside_of_sync_reach_every_room_they_changed() -> TestResult {
    let fixture = Fixture::new("direct-outside-sync").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    fixture.joined(OTHER, vec![text("$b", "two")]).await?;
    fixture.sync(direct_event(json!({ BOB: [OTHER] }))).await?;
    assert_eq!(fixture.row(OTHER)?["isDirect"], json!(true));

    let content = serde_json::from_value(json!({ BOB: [ROOM] }))?;
    fixture
        .model
        .store_direct_chats(&room_id(ROOM), &content)
        .await?;

    assert_eq!(fixture.row(ROOM)?["isDirect"], json!(true));
    assert_eq!(fixture.row(OTHER)?["isDirect"], json!(false));
    fixture.sync(direct_event(json!({ BOB: [ROOM] }))).await?;
    assert_eq!(fixture.row(OTHER)?["isDirect"], json!(false));
    let fixture = fixture.reopened().await?;
    assert_eq!(fixture.row(ROOM)?["isDirect"], json!(true));
    assert_eq!(fixture.row(OTHER)?["isDirect"], json!(false));
    Ok(())
}

/// The response and its `pos` are committed by the time its rows are worked
/// out, a few per write. A write of those failing takes nothing back: the
/// outcome reaches whoever acts on it, the rows not reached still say so,
/// and the next response takes them up.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_response_stays_committed_when_working_out_its_rows_fails() -> TestResult {
    let fixture = Fixture::new("rules-then-failure").await?;
    fixture
        .sync(many_rooms(ROOMS_FOR_SEVERAL_WRITES, "Me, look"))
        .await?;
    *fixture
        .model
        .settling_fails_after
        .lock()
        .map_err(|_| "poisoned")? = Some(1);

    let outcome = fixture.sync(rules_event()).await?;

    assert!(outcome.rows_left_stale);
    assert_eq!(
        outcome.changed_account_data,
        [ruma::events::GlobalAccountDataEventType::PushRules]
    );
    assert_eq!(outcome.changed_rooms, all_rooms(&fixture).await?);
    let pos = fixture
        .store
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await?;
    assert_eq!(pos.as_deref(), Some("2"));
    let waiting = fixture
        .store
        .read(|tx| tx.stale_rooms(Staleness::Row))
        .await?;
    assert_eq!(waiting.len(), ROOMS_FOR_SEVERAL_WRITES - 64);
    // Worked out or still waiting, every row goes out as the new rules have it.
    for number in 0..ROOMS_FOR_SEVERAL_WRITES {
        let room = format!("!room{number}:localhost");
        assert_eq!(fixture.counts(&room)?, (1, 1), "{room}");
    }

    fixture.sync_room(ROOM, joined_room(Vec::new())).await?;

    assert_eq!(stale_rooms(&fixture).await?, Vec::<OwnedRoomId>::new());
    for number in [0, 7, ROOMS_FOR_SEVERAL_WRITES - 1] {
        let room = format!("!room{number}:localhost");
        assert_eq!(fixture.counts(&room)?, (1, 1), "{room}");
    }
    Ok(())
}

/// While the rows wait for their turn after a change that reaches them all,
/// anyone may hand one out: it goes out as the change has it, not as what
/// the store still holds of it under the new rules.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_row_that_waits_to_be_worked_out_goes_out_worked_out() -> TestResult {
    let fixture = Fixture::new("waiting-row-published").await?;
    fixture
        .joined(
            ROOM,
            vec![text("$a", "one"), text_by("@carol:localhost", "$b", "two")],
        )
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (2, 0));
    let ignored = Raw::new(&ignoring("@carol:localhost"))?.cast_unchecked();
    fixture
        .store
        .write_replayable(move |tx| {
            let event_type = ruma::events::GlobalAccountDataEventType::IgnoredUserList;
            tx.put_account_data(&event_type, &ignored)?;
            tx.mark_rooms_stale(Staleness::Row)
        })
        .await?;

    fixture
        .model
        .publish_refreshed(BTreeSet::from([room_id(ROOM)]))
        .await?;

    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$a"));
    let waiting = fixture
        .store
        .read(|tx| tx.stale_rooms(Staleness::Row))
        .await?;
    assert_eq!(waiting, [room_id(ROOM)]);
    Ok(())
}

/// What an account's rules, ignored users and direct chats parse to is kept
/// for as long as the account is open, and not a moment longer.
#[tokio::test(crate = "crate::testing::scoped")]
async fn what_the_rules_parse_to_goes_with_the_account() -> TestResult {
    let user = ruma::owned_user_id!("@kept:localhost");
    let fixture = Fixture::for_user("rules-kept", user.clone()).await?;
    fixture.sync(direct_event(json!({ BOB: [ROOM] }))).await?;
    assert!(crate::rooms::account::rules_are_kept_for(&user));

    drop(fixture);

    assert!(!crate::rooms::account::rules_are_kept_for(&user));
    let read = Fixture::new("rules-not-kept").await?;
    let parsed = read
        .store
        .read(move |tx| {
            AccountView::read(tx, &user)?;
            Ok(crate::rooms::account::rules_are_kept_for(&user))
        })
        .await?;
    assert!(!parsed);
    Ok(())
}

/// A stored row and its summary as some earlier build left them: the row
/// under a name that build worked out, the summary in that build's words.
async fn left_by_an_earlier_build(
    name: &str,
    stamp: String,
) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    assert_eq!(fixture.row(ROOM)?["name"], json!("Bob"));
    fixture
        .store
        .write_replayable(move |tx| {
            let mut room = tx.room(&room_id(ROOM))?.ok_or(StoreError::Closed)?;
            room.name = Some("As it was named then".to_owned());
            tx.put_room(&room)?;
            tx.row_follows_writes(&room.room_id);
            let row = meteor_store::ListedSummary {
                summary: Some(br#"{"id":"in the words of then"}"#),
                unread: 9,
                mentions: 9,
                stale: Staleness::Fresh,
            };
            tx.set_listed_row(&room.room_id, &row)?;
            tx.set_meta(MetaKey::ListedRowsStamp, stamp.as_bytes())
        })
        .await?;
    Ok(fixture)
}

/// The two revisions tell what a build has to redo of rows another stored:
/// a new summary revision has the rows encoded anew as they stand, a new row
/// revision has them worked out again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn each_revision_has_the_next_start_redo_what_it_stands_for() -> TestResult {
    // The rows here are not what this build works out, which is the point.
    crate::rooms::row::checks::turn_off();
    let (row, summary) = (crate::rooms::ROW_REVISION, crate::rooms::SUMMARY_REVISION);
    let same = left_by_an_earlier_build("rows-same-revisions", format!("rows {row} {summary} 1"));
    let same = same.await?.reopened().await?;
    assert_eq!(same.row(ROOM)?, json!({ "id": "in the words of then" }));

    let encoded = format!("rows {row} {} 1", summary + 1);
    let encoded = left_by_an_earlier_build("rows-summary-revision", encoded).await?;
    let encoded = encoded.reopened().await?;
    assert_eq!(encoded.row(ROOM)?["id"], json!(ROOM));
    assert_eq!(encoded.row(ROOM)?["name"], json!("As it was named then"));
    assert_eq!(stale_rooms(&encoded).await?, Vec::<OwnedRoomId>::new());

    let worked_out = format!("rows {} {summary} 1", row + 1);
    let worked_out = left_by_an_earlier_build("rows-row-revision", worked_out).await?;
    let worked_out = worked_out.reopened().await?;
    assert_eq!(worked_out.row(ROOM)?["name"], json!("Bob"));
    assert_eq!(stale_rooms(&worked_out).await?, Vec::<OwnedRoomId>::new());
    Ok(())
}

/// The user is back in a room whose server leaves their own member event
/// out, so what arrives from then on never notifies, and neither does what
/// lies before it: the message that had notified is silent once the next one
/// moves the mark past it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn what_notified_turns_silent_behind_a_message_that_came_with_the_own_member_unknown()
-> TestResult {
    let narrow = Fixture::new("silent-behind-narrow").await?;
    let whole = Fixture::new("silent-behind-whole").await?;
    let mut back = joined_room(Vec::new());
    back["required_state"] = json!([member(BOB, "join", Some("Bob"))]);
    for fixture in [&narrow, &whole] {
        fixture.joined(ROOM, vec![text("$a", "one")]).await?;
        let gone = json!({ "required_state": [member(ME, "leave", None)] });
        fixture.sync_room(ROOM, gone).await?;
        fixture.sync_room(ROOM, back.clone()).await?;
        assert_eq!(counts(&shown(fixture).await?), (1, 0, 1));
        fixture
            .sync_room(ROOM, update(vec![text("$b", "two")]))
            .await?;
    }
    whole.model.refresh(BTreeSet::from([room_id(ROOM)])).await?;

    assert_eq!(shown(&narrow).await?, shown(&whole).await?);
    assert_eq!(counts(&shown(&narrow).await?), (0, 0, 2));
    Ok(())
}
