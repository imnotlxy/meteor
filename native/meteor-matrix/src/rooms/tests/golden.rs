//! Holds the two revisions the stored rows go by to what they stand for: a
//! fixed set of rooms is worked out and encoded, and compared with what was
//! written down under the revisions it was written down under. Whoever
//! changes what comes out has to bump the revision that tells stores of
//! earlier builds apart, and only then gets to write the new outcome down:
//!
//! ```sh
//! UPDATE_ROOM_ROWS_GOLDEN=1 cargo nextest run -p meteor-matrix rooms::tests::golden
//! ```

use super::{
    BOB, Fixture, ME, ROOM, TestResult, edit_by, encrypted, joined_room, member, reaction_by,
    state_event, text, text_by, update,
};
use crate::rooms::{ROW_REVISION, SUMMARY_REVISION};
use meteor_store::RoomRow;
use serde_json::{Value, json};
use std::{collections::BTreeSet, fmt::Write};

const GOLDEN: &str = include_str!("golden_rows.txt");
const GOLDEN_PATH: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/src/rooms/tests/golden_rows.txt"
);

const OLD: &str = "!old:localhost";
const NEW: &str = "!new:localhost";
const INVITE: &str = "!invite:localhost";
const SPACE: &str = "!space:localhost";
const SECRET: &str = "!secret:localhost";

async fn rooms_of_every_kind(fixture: &Fixture) -> TestResult {
    let mut talk = joined_room(vec![
        text("$a", "one"),
        text_by(ME, "$mine", "mine"),
        text("$b", "two"),
        edit_by(BOB, "$b-edit", "$b", "two, edited"),
        text("$c", "Me, look"),
        reaction_by(BOB, "$r", "$mine", "👍"),
    ]);
    talk["heroes"] = json!([{ "user_id": BOB, "name": "Bob" }]);
    fixture.sync_room(ROOM, talk).await?;
    fixture
        .room_data(
            ROOM,
            "m.tag",
            json!({ "tags": { "m.favourite": { "order": 0.5 }, "u.work": {} } }),
        )
        .await?;
    fixture
        .room_data(ROOM, "m.marked_unread", json!({ "unread": true }))
        .await?;
    fixture
        .global_data("m.direct", json!({ BOB: [ROOM] }))
        .await?;
    fixture
        .global_data("m.push_rules", super::rules_with_display_name())
        .await?;

    let mut old = joined_room(vec![text("$old", "last words")]);
    let state = old["required_state"].as_array_mut().ok_or("no state")?;
    let moved = json!({ "body": "moved", "replacement_room": NEW });
    state.push(state_event("m.room.tombstone", "", moved));
    state.push(state_event(
        "m.room.name",
        "",
        json!({ "name": "The old place" }),
    ));
    fixture.sync_room(OLD, old).await?;
    let mut new = joined_room(vec![text("$new", "first words")]);
    let state = new["required_state"].as_array_mut().ok_or("no state")?;
    let create = json!({ "room_version": "11", "predecessor": { "room_id": OLD } });
    state.push(state_event("m.room.create", "", create));
    fixture.sync_room(NEW, new).await?;
    fixture.receipt(NEW, "$new", json!({ "ts": 1 })).await?;

    let mut invited = member(ME, "invite", None);
    invited["origin_server_ts"] = json!(5);
    let invite = json!({
        "initial": true,
        "invite_state": [invited, member(BOB, "join", Some("Bob"))],
    });
    fixture.sync_room(INVITE, invite).await?;

    let mut space = joined_room(Vec::new());
    let state = space["required_state"].as_array_mut().ok_or("no state")?;
    state.push(state_event(
        "m.room.create",
        "",
        json!({ "type": "m.space" }),
    ));
    state.push(state_event(
        "m.room.canonical_alias",
        "",
        json!({ "alias": "#space:localhost" }),
    ));
    fixture.sync_room(SPACE, space).await?;

    let mut secret = joined_room(Vec::new());
    let state = secret["required_state"].as_array_mut().ok_or("no state")?;
    let megolm = json!({ "algorithm": "m.megolm.v1.aes-sha2" });
    state.push(state_event("m.room.encryption", "", megolm));
    fixture.sync_room(SECRET, secret).await?;
    fixture
        .sync_room(SECRET, update(vec![text("$s", "clear"), encrypted("$e")]))
        .await?;
    // The row that waited for its event to be decrypted goes out with the
    // next ones.
    fixture.model.publish_refreshed(BTreeSet::new()).await?;
    Ok(())
}

/// What a row holds that is worked out, rather than taken from a response.
fn worked_out_of(room: &RoomRow) -> Value {
    let preview = room.preview.as_deref().map(String::from_utf8_lossy);
    json!({
        "room": room.room_id,
        "name": room.name,
        "direct": room.is_direct,
        "space": room.is_space,
        "marked_unread": room.marked_unread,
        "successor": room.successor,
        "predecessor": room.predecessor,
        "notifications": room.notification_count,
        "highlights": room.highlight_count,
        "unread_messages": room.unread_messages,
        "read_up_to": room.read_up_to,
        "preview": preview,
        "preview_status": format!("{:?}", room.preview_status),
    })
}

struct Outcome {
    rows: String,
    summaries: String,
}

async fn outcome() -> Result<Outcome, Box<dyn std::error::Error>> {
    let fixture = Fixture::new("golden-rows").await?;
    rooms_of_every_kind(&fixture).await?;
    let (mut rows, mut summaries) = (String::new(), String::new());
    let mut stored = fixture.store.read(|tx| tx.rooms()).await?;
    stored.sort_by(|a, b| a.room_id.cmp(&b.room_id));
    for room in &stored {
        writeln!(rows, "{}", worked_out_of(room))?;
    }
    for row in fixture.model.snapshot().rows.iter() {
        writeln!(summaries, "{}", String::from_utf8_lossy(&row.encoded))?;
    }
    Ok(Outcome { rows, summaries })
}

fn written_down(outcome: &Outcome) -> String {
    format!(
        "row revision {ROW_REVISION}\nsummary revision {SUMMARY_REVISION}\n== rows\n{}== summaries\n{}",
        outcome.rows, outcome.summaries
    )
}

struct Golden<'a> {
    row_revision: u32,
    summary_revision: u32,
    rows: &'a str,
    summaries: &'a str,
}

fn golden() -> Option<Golden<'static>> {
    let (revisions, rest) = GOLDEN.split_once("== rows\n")?;
    let (rows, summaries) = rest.split_once("== summaries\n")?;
    let mut revisions = revisions.lines();
    let row_revision = revisions.next()?.strip_prefix("row revision ")?;
    let summary_revision = revisions.next()?.strip_prefix("summary revision ")?;
    Some(Golden {
        row_revision: row_revision.parse().ok()?,
        summary_revision: summary_revision.parse().ok()?,
        rows,
        summaries,
    })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_rows_are_worked_out_and_encoded_as_changes_only_with_their_revisions() -> TestResult {
    let outcome = outcome().await?;
    let golden = golden().ok_or("golden_rows.txt can't be read")?;
    let same_row_revision = golden.row_revision == ROW_REVISION;
    let same_summary_revision = golden.summary_revision == SUMMARY_REVISION;
    assert!(
        outcome.rows == golden.rows || !same_row_revision,
        "The same store is worked out as other rows than under ROW_REVISION {ROW_REVISION}, \
         which stores of earlier builds would never learn: bump ROW_REVISION in rooms/mod.rs, \
         then write the outcome down as the head of this file says.\n was: {} is: {}",
        golden.rows,
        outcome.rows
    );
    // Rows worked out again are encoded again, so a new row revision covers
    // their summaries too.
    assert!(
        outcome.summaries == golden.summaries || !same_summary_revision || !same_row_revision,
        "The same rows are encoded as other summaries than under SUMMARY_REVISION \
         {SUMMARY_REVISION}, which stores of earlier builds would never learn: bump \
         SUMMARY_REVISION in rooms/mod.rs, then write the outcome down as the head of this \
         file says.\n was: {} is: {}",
        golden.summaries,
        outcome.summaries
    );
    let written = written_down(&outcome);
    if written != GOLDEN && std::env::var_os("UPDATE_ROOM_ROWS_GOLDEN").is_some() {
        std::fs::write(GOLDEN_PATH, &written)?;
        return Ok(());
    }
    assert_eq!(
        written, GOLDEN,
        "golden_rows.txt is not what this build gives under its revisions: write the outcome \
         down as the head of this file says."
    );
    Ok(())
}

/// The outcome is the same on every run, or it could hold no build to it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_rooms_the_revisions_are_held_to_come_out_the_same_every_time() -> TestResult {
    let (first, second) = (outcome().await?, outcome().await?);
    assert_eq!(first.rows, second.rows);
    assert_eq!(first.summaries, second.summaries);
    Ok(())
}
