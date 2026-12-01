//! What a sync costs, counted in statements and rows, which unlike times say
//! the same on every machine. Each test compares the same step under little
//! and under a lot of data: what doesn't grow doesn't depend on it.

use super::{
    BOB, Fixture, ME, ROOM, TestResult, encrypted, joined_room, me, member, room_id, state_event,
    text, update,
};
use crate::rooms::event_log::place_history_page;
use crate::rooms::{AcceptedWrites, ApplyContext, apply_batch};
use meteor_store::{DraftKind, DraftRow, ReceiptRow, Staleness, query_stats};
use ruma::serde::Raw;
use ruma::{
    UserId,
    events::receipt::{ReceiptThread, ReceiptType},
    owned_event_id,
};
use serde_json::{Map, json};
use std::collections::BTreeSet;

const MANY_ROOMS: usize = 1_000;
const LONG_UNREAD: usize = 2_000;
const MANY_RECEIPTS: usize = 3_000;
/// More than a walk reads in one go, so that a short stretch is no cheaper
/// for running out of events.
const SHORT_UNREAD: usize = 20;

fn other_room(number: usize) -> String {
    format!("!room{number}:localhost")
}

/// A fixture that works as outside of tests, where no row is checked
/// against what working it out the long way gives.
async fn counted(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    crate::rooms::row::checks::turn_off();
    Fixture::new(name).await
}

async fn with_rooms(name: &str, rooms: usize) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = counted(name).await?;
    let mut entries = Map::new();
    entries.insert(ROOM.to_owned(), joined_room(vec![text("$a", "one")]));
    for number in 0..rooms {
        let id = format!("$in{number}");
        entries.insert(other_room(number), joined_room(vec![text(&id, "one")]));
    }
    fixture.sync(json!({ "rooms": entries })).await?;
    Ok(fixture)
}

async fn with_unread(name: &str, messages: usize) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = counted(name).await?;
    let timeline = (0..messages)
        .map(|number| text(&format!("$m{number}"), "unread"))
        .collect();
    fixture.joined(ROOM, timeline).await?;
    assert_eq!(fixture.counts(ROOM)?.0, messages as u64);
    Ok(fixture)
}

/// How many statements and rows `step` took.
macro_rules! cost_of {
    ($step:expr) => {{
        query_stats::take();
        $step;
        query_stats::take()
    }};
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_costs_the_same_among_many_rooms() -> TestResult {
    let few = with_rooms("few-rooms", 3).await?;
    let many = with_rooms("many-rooms", MANY_ROOMS).await?;
    let message = || update(vec![text("$new", "two")]);
    let in_few = cost_of!(few.sync_room(ROOM, message()).await?);
    let in_many = cost_of!(many.sync_room(ROOM, message()).await?);
    assert_eq!(in_few, in_many);
    assert_eq!(many.counts(ROOM)?.0, 2);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_membership_change_looks_up_the_rooms_it_reaches_by_their_links() -> TestResult {
    let few = with_rooms("few-moves", 3).await?;
    let many = with_rooms("many-moves", MANY_ROOMS).await?;
    let leaving = || json!({ "required_state": [member(ME, "leave", None)] });
    let in_few = cost_of!(few.sync_room(ROOM, leaving()).await?);
    let in_many = cost_of!(many.sync_room(ROOM, leaving()).await?);
    assert_eq!(in_few, in_many);
    Ok(())
}

/// Servers send account data again on reconnecting.
#[tokio::test(crate = "crate::testing::scoped")]
async fn account_data_coming_again_costs_no_recount_of_every_room() -> TestResult {
    let few = with_rooms("few-repeats", 3).await?;
    let many = with_rooms("many-repeats", MANY_ROOMS).await?;
    let rules = super::rules_with_display_name();
    few.global_data("m.push_rules", rules.clone()).await?;
    many.global_data("m.push_rules", rules.clone()).await?;
    let in_few = cost_of!(few.global_data("m.push_rules", rules.clone()).await?);
    let in_many = cost_of!(many.global_data("m.push_rules", rules.clone()).await?);
    assert_eq!(in_few, in_many);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_costs_the_same_behind_a_long_unread_stretch() -> TestResult {
    let short = with_unread("short-unread", SHORT_UNREAD).await?;
    let long = with_unread("long-unread", LONG_UNREAD).await?;
    let message = || update(vec![text("$new", "more")]);
    let behind_short = cost_of!(short.sync_room(ROOM, message()).await?);
    let behind_long = cost_of!(long.sync_room(ROOM, message()).await?);
    assert_eq!(behind_short, behind_long);
    assert_eq!(long.counts(ROOM)?.0, LONG_UNREAD as u64 + 1);
    Ok(())
}

/// A recount takes every unread event, but in pages: asking for them one by
/// one would take a statement each.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_recount_reads_events_in_pages() -> TestResult {
    let fixture = with_unread("recount-pages", LONG_UNREAD).await?;
    let rooms = BTreeSet::from([room_id(ROOM)]);
    let cost = cost_of!(fixture.model.refresh(rooms).await?);
    assert_eq!(fixture.counts(ROOM)?.0, LONG_UNREAD as u64);
    assert!(
        cost.statements < LONG_UNREAD as u64 / 10,
        "{} statements",
        cost.statements
    );
    Ok(())
}

async fn add_thread_receipts(fixture: &Fixture, count: usize) -> TestResult {
    let room = room_id(ROOM);
    let event_id = owned_event_id!("$a");
    let own_user = UserId::parse(ME)?;
    let others = UserId::parse(BOB)?;
    fixture
        .store
        .write_replayable(move |tx| {
            for number in 0..count {
                for user_id in [&own_user, &others] {
                    tx.put_receipt(&ReceiptRow {
                        room_id: room.clone(),
                        thread: ReceiptThread::Thread(
                            format!("$thread{number}")
                                .try_into()
                                .map_err(|_| meteor_store::StoreError::Closed)?,
                        ),
                        receipt_type: ReceiptType::Read,
                        user_id: user_id.clone(),
                        event_id: event_id.clone(),
                        ts: None,
                    })?;
                }
            }
            Ok(())
        })
        .await?;
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn thread_receipts_cost_a_recount_nothing() -> TestResult {
    let without = with_rooms("no-receipts", 0).await?;
    let with = with_rooms("many-receipts", 0).await?;
    add_thread_receipts(&with, MANY_RECEIPTS).await?;
    let rooms = BTreeSet::from([room_id(ROOM)]);
    let cost_without = cost_of!(without.model.refresh(rooms.clone()).await?);
    let cost_with = cost_of!(with.model.refresh(rooms.clone()).await?);
    assert_eq!(cost_without, cost_with);
    Ok(())
}

/// The user's place in a thread says nothing of the main timeline.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_thread_receipt_of_the_user_takes_no_recount() -> TestResult {
    let short = with_unread("thread-short", SHORT_UNREAD).await?;
    let long = with_unread("thread-long", LONG_UNREAD).await?;
    let receipt = json!({ "ts": 1, "thread_id": "$root" });
    let on_short = cost_of!(short.receipt(ROOM, "$m0", receipt.clone()).await?);
    let on_long = cost_of!(long.receipt(ROOM, "$m0", receipt.clone()).await?);
    assert_eq!(on_short, on_long);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_cost_of_a_recount_ends_at_the_read_marker() -> TestResult {
    let short = with_unread("read-short", SHORT_UNREAD).await?;
    let long = with_unread("read-long", LONG_UNREAD).await?;
    let last = |count: usize| format!("$m{}", count - 1);
    let receipt = json!({ "ts": 1 });
    short
        .receipt(ROOM, &last(SHORT_UNREAD), receipt.clone())
        .await?;
    long.receipt(ROOM, &last(LONG_UNREAD), receipt.clone())
        .await?;
    assert_eq!(long.counts(ROOM)?.0, 0);
    let rooms = BTreeSet::from([room_id(ROOM)]);
    let cost_short = cost_of!(short.model.refresh(rooms.clone()).await?);
    let cost_long = cost_of!(long.model.refresh(rooms.clone()).await?);
    assert_eq!(cost_short, cost_long);
    Ok(())
}

/// A room whose history before `$latest` the search index has fetched page
/// by page, `pages` of them, each placed behind the last.
async fn with_history_pages(
    name: &str,
    pages: usize,
) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = counted(name).await?;
    let mut joined = joined_room(vec![text("$latest", "latest")]);
    joined["limited"] = json!(true);
    joined["prev_batch"] = json!("t0");
    fixture.sync(json!({ "rooms": { ROOM: joined } })).await?;
    for page in 0..pages {
        place_page(&fixture, page).await?;
    }
    Ok(fixture)
}

async fn place_page(fixture: &Fixture, page: usize) -> Result<(), Box<dyn std::error::Error>> {
    let events = vec![Raw::from_json(serde_json::value::to_raw_value(&text(
        &format!("$history{page}"),
        "old",
    ))?)];
    let placed = fixture
        .store
        .write_replayable(move |tx| {
            place_history_page(
                tx,
                &room_id(ROOM),
                Some(&format!("t{page}")),
                &events,
                Some(&format!("t{}", page + 1)),
                &me(),
            )
        })
        .await?;
    assert_eq!(placed.len(), 1);
    Ok(())
}

/// The backfill of a long history goes on from its oldest gap, which it
/// finds by token, without reading the chunks it placed before.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_of_history_costs_the_same_however_much_came_before() -> TestResult {
    let few = with_history_pages("few-history-pages", 2).await?;
    let many = with_history_pages("many-history-pages", 300).await?;
    let after_few = cost_of!(place_page(&few, 2).await?);
    let after_many = cost_of!(place_page(&many, 300).await?);
    assert_ne!(
        after_few.statements, 0,
        "the writer's statements are counted"
    );
    assert_eq!(after_few, after_many);
    Ok(())
}

/// The row takes what decrypting gave in by judging that event again, not
/// every unread one.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_decrypted_event_costs_the_same_behind_a_long_unread_stretch() -> TestResult {
    let short = with_unread("decrypt-short", SHORT_UNREAD).await?;
    let long = with_unread("decrypt-long", LONG_UNREAD).await?;
    for fixture in [&short, &long] {
        fixture
            .sync_room(ROOM, update(vec![encrypted("$new")]))
            .await?;
    }
    let mention =
        || json!({ "msgtype": "m.text", "body": "hey", "m.mentions": { "user_ids": [ME] } });
    let behind_short = cost_of!(
        short
            .decrypt(ROOM, "$new", "m.room.message", mention())
            .await?
    );
    let behind_long = cost_of!(
        long.decrypt(ROOM, "$new", "m.room.message", mention())
            .await?
    );
    assert_eq!(behind_short, behind_long);
    assert_eq!(long.counts(ROOM)?, (LONG_UNREAD as u64 + 1, 1));
    Ok(())
}

/// What the send queue and drafts change shows next to what the row holds,
/// so nothing is counted for it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_draft_or_a_queued_message_costs_the_same_behind_a_long_unread_stretch() -> TestResult {
    let short = with_unread("shown-short", SHORT_UNREAD).await?;
    let long = with_unread("shown-long", LONG_UNREAD).await?;
    for fixture in [&short, &long] {
        fixture
            .store
            .write_durable(|tx| {
                tx.put_draft(&DraftRow {
                    room_id: room_id(ROOM),
                    thread: None,
                    kind: DraftKind::Message,
                    body: b"a draft".to_vec(),
                })
            })
            .await?;
    }
    let rooms = BTreeSet::from([room_id(ROOM)]);
    let behind_short = cost_of!(short.model.refresh_shown(rooms.clone()).await?);
    let behind_long = cost_of!(long.model.refresh_shown(rooms.clone()).await?);
    assert_eq!(behind_short, behind_long);
    assert_eq!(long.row(ROOM)?["draftPreview"], json!("a draft"));
    assert_eq!(long.counts(ROOM)?.0, LONG_UNREAD as u64);
    Ok(())
}

/// `m.direct` changes with every direct chat made.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_direct_chat_made_costs_the_same_among_many_rooms() -> TestResult {
    let few = with_rooms("few-direct", 3).await?;
    let many = with_rooms("many-direct", MANY_ROOMS).await?;
    let direct = json!({ BOB: [ROOM] });
    let in_few = cost_of!(few.global_data("m.direct", direct.clone()).await?);
    let in_many = cost_of!(many.global_data("m.direct", direct.clone()).await?);
    assert_eq!(in_few, in_many);
    assert_eq!(many.row(ROOM)?["isDirect"], json!(true));
    Ok(())
}

/// Servers write the rules back in their own words after a change made here.
#[tokio::test(crate = "crate::testing::scoped")]
async fn push_rules_in_other_words_cost_no_recount_of_every_room() -> TestResult {
    let few = with_rooms("few-reworded", 3).await?;
    let many = with_rooms("many-reworded", MANY_ROOMS).await?;
    let rules = super::rules_with_display_name();
    few.global_data("m.push_rules", rules.clone()).await?;
    many.global_data("m.push_rules", rules.clone()).await?;
    let mut reworded = rules;
    reworded["device"] = json!({});
    let in_few = cost_of!(few.global_data("m.push_rules", reworded.clone()).await?);
    let in_many = cost_of!(many.global_data("m.push_rules", reworded.clone()).await?);
    assert_eq!(in_few, in_many);
    Ok(())
}

/// The write that takes new push rules in holds every other write up, so it
/// leaves the rows to the writes after it and costs the same however many
/// rooms there are.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_write_that_takes_new_push_rules_costs_the_same_among_many_rooms() -> TestResult {
    let few = with_rooms("few-new-rules", 3).await?;
    let many = with_rooms("many-new-rules", MANY_ROOMS).await?;
    let mut costs = Vec::new();
    for fixture in [&few, &many] {
        let batch = fixture.next_batch(json!({ "extensions": { "account_data": {
            "global": [{ "type": "m.push_rules", "content": super::rules_with_display_name() }],
        } } }))?;
        costs.push(cost_of!({
            let outcome = fixture
                .store
                .write_replayable(move |tx| {
                    let rules = super::rules();
                    let context = ApplyContext {
                        user_id: &me(),
                        rules: &rules,
                        received_at: super::received_at(),
                        pack_revisions: &Default::default(),
                        accepted: &AcceptedWrites::default(),
                    };
                    apply_batch(tx, &batch, &context)
                })
                .await?;
            assert!(outcome.rows_left_stale);
        }));
    }
    assert_eq!(costs[0], costs[1]);
    let stale = many.store.read(|tx| tx.stale_rooms(Staleness::Row)).await?;
    assert_eq!(stale.len(), MANY_ROOMS + 1);
    Ok(())
}

async fn with_members(name: &str, members: usize) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = counted(name).await?;
    let mut room = joined_room(vec![text("$a", "one")]);
    let state = room["required_state"].as_array_mut().ok_or("no state")?;
    for number in 0..members {
        state.push(member(&format!("@user{number}:localhost"), "join", None));
    }
    fixture.sync_room(ROOM, room).await?;
    Ok(fixture)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_of_power_levels_costs_the_same_however_many_members() -> TestResult {
    let few = with_members("few-members", 3).await?;
    let many = with_members("many-members", 500).await?;
    let levels = || {
        let levels = state_event("m.room.power_levels", "", json!({ "users": { BOB: 50 } }));
        json!({ "required_state": [levels] })
    };
    let among_few = cost_of!(few.sync_room(ROOM, levels()).await?);
    let among_many = cost_of!(many.sync_room(ROOM, levels()).await?);
    assert_eq!(among_few.statements, among_many.statements);
    Ok(())
}

/// The end of the timeline is read once per batch, so each further event
/// takes what it takes to store it and nothing for finding its place.
#[tokio::test(crate = "crate::testing::scoped")]
async fn each_event_of_a_batch_costs_the_same() -> TestResult {
    let fixture = with_rooms("batch-events", 0).await?;
    let mut number = 0;
    let mut batch = |events: usize| {
        let timeline = (0..events).map(|_| {
            number += 1;
            text(&format!("$batch{number}"), "more")
        });
        update(timeline.collect())
    };
    let of_one = cost_of!(fixture.sync_room(ROOM, batch(1)).await?).statements;
    let of_two = cost_of!(fixture.sync_room(ROOM, batch(2)).await?).statements;
    let of_fifty = cost_of!(fixture.sync_room(ROOM, batch(50)).await?).statements;
    let per_event = of_two - of_one;
    assert_eq!(of_fifty - of_one, 49 * per_event);
    assert!(per_event <= 4, "{per_event} statements for an event");
    Ok(())
}

/// The rows are stored as the list shows them, so starting up reads them in
/// one pass.
#[tokio::test(crate = "crate::testing::scoped")]
async fn starting_up_costs_the_same_however_many_rooms() -> TestResult {
    let few = with_rooms("few-reopened", 3).await?;
    let many = with_rooms("many-reopened", MANY_ROOMS).await?;
    query_stats::take();
    let few = few.reopened().await?;
    let with_few = query_stats::take();
    let many = many.reopened().await?;
    let with_many = query_stats::take();
    assert_eq!(with_few.statements, with_many.statements);
    assert_eq!(few.model.snapshot().rows.len(), 4);
    assert_eq!(many.model.snapshot().rows.len(), MANY_ROOMS + 1);
    Ok(())
}

/// The stored events of [`with_unread`], as a response that brought them all
/// names them to whoever tells of its events.
fn unread_ids(messages: usize) -> Vec<ruma::OwnedEventId> {
    let ids = (0..messages).map(|number| format!("$m{number}"));
    ids.filter_map(|id| ruma::OwnedEventId::try_from(id).ok())
        .collect()
}

/// Telling of what a response brought looks at its newest events only: at
/// the newest alone where that one notifies.
#[tokio::test(crate = "crate::testing::scoped")]
async fn telling_of_a_response_costs_the_same_however_much_it_brought() -> TestResult {
    let short = with_unread("short-told", SHORT_UNREAD).await?;
    let long = with_unread("long-told", LONG_UNREAD).await?;
    let room = room_id(ROOM);
    let told = |fixture: &Fixture, messages| {
        let (model, room) = (fixture.model.clone(), room.clone());
        async move { crate::notify::told_of(&model, &room, unread_ids(messages)).await }
    };
    query_stats::take();
    let of_short = told(&short, SHORT_UNREAD).await?;
    let with_short = query_stats::take();
    let of_long = told(&long, LONG_UNREAD).await?;
    let with_long = query_stats::take();
    assert_eq!(with_short, with_long);
    assert_eq!(of_short, unread_ids(SHORT_UNREAD).pop());
    assert_eq!(of_long, unread_ids(LONG_UNREAD).pop());
    Ok(())
}

/// Nothing notifies in a muted room, so every event asked about is looked
/// at: as many as are asked about at a time, whatever came.
#[tokio::test(crate = "crate::testing::scoped")]
async fn telling_of_a_response_to_a_muted_room_costs_no_more_for_a_longer_one() -> TestResult {
    const SOME: usize = 100;
    let muted = |room: &str| {
        let rule = json!({
            "rule_id": room, "default": false, "enabled": true, "actions": [],
            "conditions": [{ "kind": "event_match", "key": "room_id", "pattern": room }],
        });
        let mut ruleset =
            serde_json::to_value(ruma::push::Ruleset::server_default(&me())).unwrap_or_default();
        if let Some(rules) = ruleset["override"].as_array_mut() {
            rules.insert(0, rule);
        }
        json!({ "global": ruleset })
    };
    let some = with_unread("some-muted", SOME).await?;
    let many = with_unread("many-muted", LONG_UNREAD).await?;
    some.global_data("m.push_rules", muted(ROOM)).await?;
    many.global_data("m.push_rules", muted(ROOM)).await?;
    let room = room_id(ROOM);
    query_stats::take();
    let of_some = crate::notify::told_of(&some.model, &room, unread_ids(SOME)).await?;
    let with_some = query_stats::take();
    let of_many = crate::notify::told_of(&many.model, &room, unread_ids(LONG_UNREAD)).await?;
    let with_many = query_stats::take();
    // The rows read differ by where the pages of the walk happen to end.
    assert_eq!(with_some.statements, with_many.statements);
    assert_eq!((of_some, of_many), (None, None));
    Ok(())
}
