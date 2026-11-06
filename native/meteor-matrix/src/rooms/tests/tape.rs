//! The room list off a recording of a real server.

use super::{Fixture, ROOM, TestResult, joined_room, received_at, room_id, text, update};
use crate::rooms::{AcceptedWrites, ApplyContext, apply_batch};
use meteor_store::SyncConnection;
use meteor_sync::tape::{ReplayStep, Tape};
use ruma::{event_id, owned_user_id};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc};

const CONTINUWUITY: &str =
    include_str!("../../../../meteor-sync/tests/tapes/continuwuity-rooms.jsonl");

const MEDIA_ROOM: &str = "!LX3jBBHZTPGnCTfhpn0N-cBq2LLG6yqftwHpxw6HE_I";
const TEMPLATE_TWO: &str = "!O6XeK90qE9S8d1yVpHZ4s6KItGZExghqnB7jzLsG1gM";
const ENCRYPTED_CHAT: &str = "!eIvMU9j8oTRwDwbsSUgtrxNpPQbgbEJDnxlQgGgVeFk";
const SPACE: &str = "!1O-z6Zp2Da9STzZLEZFeq1PPdjYKRNiVm6TguAdjZf0";

async fn replayed() -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::for_user("continuwuity-tape", owned_user_id!("@tpl1:localhost")).await?;
    for step in Tape::parse(CONTINUWUITY)?.replay()? {
        if let ReplayStep::Batch(batch) = step {
            fixture.model.apply(Arc::new(*batch), received_at()).await?;
        }
    }
    Ok(fixture)
}

fn server_notification_counts() -> Result<BTreeMap<String, u64>, Box<dyn std::error::Error>> {
    let mut counts = BTreeMap::new();
    for line in CONTINUWUITY.lines() {
        let entry: Value = serde_json::from_str(line)?;
        let rooms = entry.pointer("/body/rooms").and_then(Value::as_object);
        for (room, fields) in rooms.into_iter().flatten() {
            let count = fields["notification_count"].as_u64().ok_or("no count")?;
            counts.insert(room.clone(), count);
        }
    }
    Ok(counts)
}

#[tokio::test]
async fn the_recorded_rooms_all_get_a_row_with_their_names() -> TestResult {
    let fixture = replayed().await?;
    let names: Vec<String> = fixture
        .model
        .snapshot()
        .rows
        .iter()
        .map(|row| {
            let summary: Value = serde_json::from_slice(&row.encoded)?;
            Ok(summary["name"].as_str().unwrap_or_default().to_owned())
        })
        .collect::<Result<_, serde_json::Error>>()?;
    let mut sorted = names.clone();
    sorted.sort();
    assert_eq!(
        sorted,
        [
            "Big history",
            "Encrypted chat",
            "Media room",
            "Small chat",
            "Template Two",
            "Template space",
            "localhost Admin Room",
        ]
    );
    Ok(())
}

#[tokio::test]
async fn the_recorded_rooms_keep_their_kind() -> TestResult {
    let fixture = replayed().await?;
    assert_eq!(fixture.row(ENCRYPTED_CHAT)?["isEncrypted"], json!(true));
    assert_eq!(fixture.row(MEDIA_ROOM)?["isEncrypted"], json!(false));
    assert_eq!(fixture.row(SPACE)?["isSpace"], json!(true));
    assert_eq!(fixture.row(MEDIA_ROOM)?["isSpace"], json!(false));
    assert_eq!(fixture.row(MEDIA_ROOM)?["joinedMembersCount"], json!(2));
    Ok(())
}

/// The first response carries no receipt of the user, so the rooms start with
/// nothing unread, whatever the server counts: it goes by history a client
/// has only part of.
#[tokio::test]
async fn a_first_sync_without_receipts_starts_every_room_at_nothing_unread() -> TestResult {
    let fixture = replayed().await?;
    let counts = server_notification_counts()?;
    assert_eq!(counts.len(), 7);
    assert_eq!(counts.values().sum::<u64>(), 1);
    for room in counts.keys() {
        assert_eq!(fixture.counts(room)?, (0, 0), "in {room}");
    }
    Ok(())
}

#[tokio::test]
async fn the_recorded_previews_are_the_last_messages() -> TestResult {
    let fixture = replayed().await?;
    assert_eq!(
        fixture.preview_body(TEMPLATE_TWO)?.as_deref(),
        Some("Hi from Template Two")
    );
    let media = fixture.row(MEDIA_ROOM)?;
    assert_eq!(media["lastMessage"]["preview"]["type"], json!("video"));
    assert_eq!(media["lastMessage"]["isOwnMessage"], json!(true));
    Ok(())
}

#[tokio::test]
async fn a_replay_leaves_the_position_of_the_tape_behind() -> TestResult {
    let fixture = replayed().await?;
    let pos = fixture
        .store
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await?;
    assert_eq!(pos.as_deref(), Some("16148"));
    Ok(())
}

/// A crash between the commit and telling the server replays the response.
#[tokio::test]
async fn replaying_the_same_tape_twice_changes_nothing() -> TestResult {
    let fixture = replayed().await?;
    let before = everything_shown_and_stored(&fixture).await?;
    let steps = Tape::parse(CONTINUWUITY)?.replay()?;
    for step in steps {
        if let ReplayStep::Batch(batch) = step {
            fixture.model.apply(Arc::new(*batch), received_at()).await?;
        }
    }
    assert_eq!(everything_shown_and_stored(&fixture).await?, before);
    Ok(())
}

/// All the rows, and the store's account of each room. Only the count of
/// answers a room got may go up on a replay: that's what it is for.
async fn everything_shown_and_stored(
    fixture: &Fixture,
) -> Result<Value, Box<dyn std::error::Error>> {
    let shown: Vec<Value> = fixture
        .model
        .snapshot()
        .rows
        .iter()
        .map(|row| serde_json::from_slice(&row.encoded))
        .collect::<Result<_, _>>()?;
    let stored = fixture
        .store
        .read(|tx| {
            let mut stored = Vec::new();
            for mut room in tx.rooms()? {
                room.sync_generation = 0;
                let room_id = room.room_id.clone();
                let mut timeline = Vec::new();
                for chunk in tx.chunks(&room_id)? {
                    let events = tx.chunk_events(&room_id, chunk.chunk_id)?;
                    timeline.push(format!("{chunk:?} {events:?}"));
                }
                let state: Vec<String> = tx
                    .room_state(&room_id)?
                    .into_iter()
                    .map(|row| format!("{} {} {}", row.event_type, row.state_key, row.event_id))
                    .collect();
                let members = format!("{:?}", tx.members(&room_id)?);
                let receipts = format!("{:?}", tx.room_receipts(&room_id)?);
                let heroes = format!("{:?}", tx.room_heroes(&room_id)?);
                stored.push((
                    format!("{room:?}"),
                    timeline,
                    state,
                    members,
                    receipts,
                    heroes,
                ));
            }
            Ok(stored)
        })
        .await?;
    Ok(json!({ "shown": shown, "stored": stored }))
}

/// Continuwuity ignores `$ME`, so the own member event only came because the
/// request names the user.
#[tokio::test]
async fn the_own_member_event_of_the_explicit_selector_gives_the_own_name() -> TestResult {
    let fixture = replayed().await?;
    let brief = &fixture.row(MEDIA_ROOM)?["lastMessage"];
    assert_eq!(brief["isOwnMessage"], json!(true));
    assert_eq!(brief["senderName"], json!("Template One"));
    Ok(())
}

/// What the same server answers to a `$ME` selector: everything but the own
/// member event. Nothing may read that as the user having left, and mentions
/// have the user's ID to go by.
#[tokio::test]
async fn without_the_own_member_event_a_room_stays_joined_and_counts_mentions() -> TestResult {
    let fixture = Fixture::for_user("no-own-member", owned_user_id!("@tpl1:localhost")).await?;
    for step in Tape::parse(&strip_own_member()?)?.replay()? {
        if let ReplayStep::Batch(batch) = step {
            fixture.model.apply(Arc::new(*batch), received_at()).await?;
        }
    }
    assert_eq!(fixture.model.snapshot().rows.len(), 7);
    assert_eq!(fixture.counts(TEMPLATE_TWO)?, (0, 0));
    assert_eq!(
        fixture.model.membership(room_id(TEMPLATE_TWO)).await?,
        Some(ruma::events::room::member::MembershipState::Join)
    );
    let mut mention = super::text_by("@tpl2:localhost", "$mention", "are you there?");
    mention["content"]["m.mentions"] = json!({ "user_ids": ["@tpl1:localhost"] });
    fixture
        .sync_room(TEMPLATE_TWO, super::update(vec![mention]))
        .await?;
    assert_eq!(fixture.counts(TEMPLATE_TWO)?, (1, 1));
    Ok(())
}

/// A display name rule on a server that does keep it has no name to go by
/// without the member event, so the localpart stands in.
#[tokio::test]
async fn without_the_own_member_event_the_localpart_stands_in_for_the_display_name() -> TestResult {
    let fixture = Fixture::new("localpart").await?;
    fixture
        .global_data("m.push_rules", super::rules_with_display_name())
        .await?;
    let entry = json!({
        "initial": true,
        "required_state": [super::member(super::BOB, "join", Some("Bob"))],
        "timeline": [],
    });
    fixture.sync_room(super::ROOM, entry).await?;
    let mention = super::update(vec![super::text("$a", "is me around?")]);
    fixture.sync_room(super::ROOM, mention).await?;
    assert_eq!(fixture.counts(super::ROOM)?, (1, 1));
    Ok(())
}

fn strip_own_member() -> Result<String, Box<dyn std::error::Error>> {
    let mut lines = Vec::new();
    for line in CONTINUWUITY.lines() {
        let mut entry: Value = serde_json::from_str(line)?;
        if let Some(rooms) = entry
            .pointer_mut("/body/rooms")
            .and_then(Value::as_object_mut)
        {
            for room in rooms.values_mut() {
                if let Some(state) = room["required_state"].as_array_mut() {
                    state.retain(|event| event["state_key"] != json!("@tpl1:localhost"));
                }
            }
        }
        lines.push(serde_json::to_string(&entry)?);
    }
    Ok(lines.join("\n"))
}

/// `apply_batch` has to fit in the transaction of whoever brings the `pos`:
/// a transaction that fails after both leaves neither, also on disk.
#[tokio::test]
async fn a_failed_transaction_takes_the_rooms_back_with_the_position() -> TestResult {
    const OTHER: &str = "!other:localhost";
    let fixture = Fixture::new("rollback").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let pos_before = fixture
        .store
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await?;
    let before = fixture.row(ROOM)?;

    let batch = fixture.next_batch(json!({ "rooms": {
        ROOM: update(vec![text("$b", "two")]),
        OTHER: joined_room(vec![text("$c", "three")]),
    } }))?;
    let written = fixture
        .store
        .write_replayable(move |tx| {
            let rules = super::rules();
            let context = ApplyContext {
                user_id: &super::me(),
                rules: &rules,
                received_at: received_at(),
                pack_revisions: &Default::default(),
                accepted: &AcceptedWrites::default(),
            };
            apply_batch(tx, &batch, &context)?;
            tx.set_sync_pos(SyncConnection::Rooms, &batch.pos)?;
            let applied = tx.sync_pos(SyncConnection::Rooms)?.as_deref()
                == Some(batch.pos.as_str())
                && tx.room(&room_id(OTHER))?.is_some();
            if !applied {
                return Ok(());
            }
            Err::<(), _>(meteor_store::StoreError::Closed)
        })
        .await;
    assert!(matches!(written, Err(meteor_store::StoreError::Closed)));

    let fixture = fixture.reopened().await?;
    let pos_after = fixture
        .store
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await?;
    assert_eq!(pos_after, pos_before);
    assert_eq!(fixture.row(ROOM)?, before);
    assert_eq!(fixture.try_row(OTHER)?, None);
    let event_kept = fixture
        .store
        .read(|tx| tx.event(&room_id(ROOM), event_id!("$b")))
        .await?;
    assert!(event_kept.is_none());
    Ok(())
}
