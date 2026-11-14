//! What a sync costs, counted in statements and rows, which unlike times say
//! the same on every machine. Each test compares the same step under little
//! and under a lot of data: what doesn't grow doesn't depend on it.

use super::{BOB, Fixture, ME, ROOM, TestResult, joined_room, me, member, room_id, text, update};
use crate::rooms::event_log::place_history_page;
use meteor_store::{ReceiptRow, query_stats};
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

async fn with_rooms(name: &str, rooms: usize) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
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
    let fixture = Fixture::new(name).await?;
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
    let fixture = Fixture::new(name).await?;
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
