//! Kills a child process at every crash point the store passes, and checks
//! after each kill that the database reopens consistent and the work resumes.
//!
//! What to kill is enumerated from a dry run, so a new crash point is covered
//! the moment the workload reaches it, and one it doesn't reach fails the test.

#![cfg(unix)]

use meteor_faults::POINTS;
use meteor_store::{
    ChunkEventPosition, ChunkRow, DurableTx, MemberRow, PreviewStatus, ReadStore, ReadTx,
    ReplayableTx, RoomRow, SendKind, Staleness, StateRow, Store, StoreError, StoredEvent,
    SyncConnection,
};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UInt,
    events::{StateEventType, TimelineEventType, room::member::MembershipState},
    owned_user_id,
    serde::Raw,
};
use rusqlite::Connection;
use std::{
    collections::BTreeMap,
    env, fs,
    os::unix::process::ExitStatusExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const WORKLOAD_DATABASE: &str = "METEOR_STORE_CRASH_WORKLOAD";
const BATCHES: u32 = 5;
const SIGKILL: i32 = 9;

fn room_id(batch: u32) -> Result<OwnedRoomId, StoreError> {
    RoomId::parse(format!("!room{batch}:server")).map_err(decode)
}

fn event_id(batch: u32) -> Result<OwnedEventId, StoreError> {
    EventId::parse(format!("$event{batch}")).map_err(decode)
}

fn decode(error: ruma::IdParseError) -> StoreError {
    StoreError::Decode(rusqlite::Error::ToSqlConversionFailure(Box::new(error)))
}

fn empty_json<T>() -> Result<Raw<T>, StoreError> {
    Raw::from_json_string("{}".to_owned()).map_err(|error| {
        StoreError::Decode(rusqlite::Error::ToSqlConversionFailure(Box::new(error)))
    })
}

fn sender() -> OwnedUserId {
    owned_user_id!("@alice:server")
}

/// Stands in for one sync response: rows in many tables and the `pos` that
/// says they were applied, which have to commit as one.
fn apply_batch(tx: &mut ReplayableTx<'_>, batch: u32) -> Result<(), StoreError> {
    let room = room_id(batch)?;
    let event = event_id(batch)?;
    tx.put_room(&RoomRow {
        room_id: room.clone(),
        membership: MembershipState::Join,
        name: None,
        avatar: None,
        encryption: meteor_store::RoomEncryption::NotEncrypted,
        is_direct: false,
        is_space: false,
        bump_stamp: None,
        members_complete: false,
        joined_count: 0,
        invited_count: 0,
        notification_count: 0,
        highlight_count: 0,
        unread_messages: 0,
        marked_unread: false,
        read_up_to: None,
        local_read_echo: None,
        unread_floor: None,
        notifies_after: None,
        own_member_known: false,
        invite_seen_at: None,
        sync_generation: 0,
        successor: None,
        predecessor: None,
        preview: None,
        preview_status: PreviewStatus::Unset,
        stale: Staleness::Summary,
    })?;
    tx.put_member(&MemberRow {
        room_id: room.clone(),
        user_id: sender(),
        membership: MembershipState::Join,
        display_name: None,
        avatar: None,
        power: 0,
    })?;
    tx.put_state_event(&StateRow {
        room_id: room.clone(),
        event_type: StateEventType::RoomName,
        state_key: String::new(),
        event_id: event.clone(),
        raw: empty_json()?,
    })?;
    tx.put_event(&StoredEvent {
        room_id: room.clone(),
        event_id: event.clone(),
        sender: sender(),
        ts: MilliSecondsSinceUnixEpoch(UInt::from(batch)),
        event_type: TimelineEventType::RoomMessage,
        raw: empty_json()?,
        decrypted: None,
        utd_session_id: None,
        encryption_info: None,
        relates_to: None,
        rel_type: None,
        thread_root: None,
        push_actions: None,
        redacted: false,
    })?;
    tx.put_chunk(&ChunkRow {
        room_id: room.clone(),
        chunk_id: 1,
        prev: None,
        next: None,
        gap_token: None,
    })?;
    let at = ChunkEventPosition {
        chunk_id: 1,
        position: 0,
    };
    tx.put_chunk_event(&room, at, &event)?;
    tx.set_sync_pos(SyncConnection::Rooms, &batch.to_string())
}

/// A batch that also holds what can't be fetched again, as a message queued
/// while a response is applied.
fn apply_durable_batch(tx: &mut DurableTx<'_>, batch: u32) -> Result<(), StoreError> {
    apply_batch(tx, batch)?;
    tx.enqueue_send(
        batch.to_string().as_str().into(),
        &room_id(batch)?,
        SendKind::Message,
        b"",
        MilliSecondsSinceUnixEpoch(UInt::from(batch)),
    )?;
    Ok(())
}

fn is_durable(batch: u32) -> bool {
    batch.is_multiple_of(2)
}

fn applied_batches(tx: &ReadTx<'_>) -> Result<u32, StoreError> {
    let pos = tx.sync_pos(SyncConnection::Rooms)?;
    Ok(pos.map_or(0, |pos| pos.parse().unwrap_or(u32::MAX)))
}

/// The state after `applied` batches and no other, in every table touched.
fn assert_exactly(tx: &ReadTx<'_>, applied: u32, context: &str) -> Result<(), StoreError> {
    assert_eq!(applied_batches(tx)?, applied, "{context}");
    assert_eq!(tx.rooms()?.len() as u32, applied, "{context}");
    let sends = (1..=applied).filter(|batch| is_durable(*batch)).count();
    assert_eq!(tx.all_sends()?.len(), sends, "{context}");
    for batch in 1..=BATCHES {
        let room = room_id(batch)?;
        let event = event_id(batch)?;
        let expected = batch <= applied;
        assert_eq!(tx.event(&room, &event)?.is_some(), expected, "{context}");
        assert_eq!(
            tx.member(&room, &sender())?.is_some(),
            expected,
            "{context}"
        );
        let name = tx.state_event(&room, &StateEventType::RoomName, "")?;
        assert_eq!(name.is_some(), expected, "{context}");
        assert_eq!(tx.chunk(&room, 1)?.is_some(), expected, "{context}");
        assert_eq!(
            tx.event_position(&room, &event)?.is_some(),
            expected,
            "{context}"
        );
    }
    Ok(())
}

async fn run_workload(database: &Path) -> Result<(), StoreError> {
    let store = Store::open(database).await?;
    let applied = store.read(applied_batches).await?;
    for batch in applied + 1..=BATCHES {
        if is_durable(batch) {
            store
                .write_durable(move |tx| apply_durable_batch(tx, batch))
                .await?;
        } else {
            store
                .write_replayable(move |tx| apply_batch(tx, batch))
                .await?;
        }
    }
    store.close().await
}

/// What the child process runs. It isn't a test of its own, hence ignored and
/// doing nothing outside of a child.
#[tokio::test]
#[ignore = "the workload of the crash tests, run by them in a child process"]
async fn crash_workload() -> TestResult {
    if let Some(database) = env::var_os(WORKLOAD_DATABASE) {
        run_workload(Path::new(&database)).await?;
    }
    Ok(())
}

fn workload_child(database: &Path) -> Result<Command, std::io::Error> {
    let mut child = Command::new(env::current_exe()?);
    child
        .args(["--exact", "crash_workload", "--ignored", "--nocapture"])
        .env(WORKLOAD_DATABASE, database)
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    Ok(child)
}

/// Every point a clean run passes, and how many times.
fn dry_run(directory: &Path) -> Result<BTreeMap<String, u32>, Box<dyn std::error::Error>> {
    let trace = directory.join("trace");
    let status = workload_child(&directory.join("dry-run.sqlite3"))?
        .env("METEOR_CRASH_TRACE", &trace)
        .status()?;
    assert!(status.success(), "the dry run failed: {status}");
    let mut passings = BTreeMap::new();
    for point in fs::read_to_string(trace)?.lines() {
        *passings.entry(point.to_owned()).or_insert(0) += 1;
    }
    Ok(passings)
}

fn batches_applied_when_killed_at(point: &str, passing: u32) -> u32 {
    match point {
        "store.commit.before" => passing - 1,
        "store.commit.after" => passing,
        "store.migrate.commit.before" | "store.migrate.commit.after" => 0,
        other => panic!("say what surviving {other} leaves behind"),
    }
}

fn integrity(database: &Path) -> Result<String, rusqlite::Error> {
    Connection::open(database)?.query_row("PRAGMA integrity_check", [], |row| row.get(0))
}

/// How many migrations had committed, `None` for all of them.
fn migrations_done_when_killed_at(point: &str, passing: u32) -> Option<u32> {
    match point {
        "store.migrate.commit.before" => Some(passing - 1),
        "store.migrate.commit.after" => Some(passing),
        _ => None,
    }
}

async fn check_after_kill(
    database: PathBuf,
    point: &str,
    passing: u32,
    migrations: u32,
) -> TestResult {
    let context = format!("killed at {point}:{passing}");
    let applied = batches_applied_when_killed_at(point, passing);
    let migrated =
        migrations_done_when_killed_at(point, passing).is_none_or(|done| done == migrations);

    // First the way a notification process would meet the crashed database:
    // read-only, with the WAL the dead writer left and no writer to recover it.
    match ReadStore::open(&database).await {
        Ok(reader) if migrated => {
            let label = context.clone();
            reader
                .read(move |tx| assert_exactly(tx, applied, &label))
                .await?;
        }
        // Only the app migrates, so a reader waits for it to.
        Err(StoreError::OlderSchema { .. }) if !migrated => {}
        other => panic!("{context}: {:?}", other.err()),
    }

    let store = Store::open(&database).await?;
    let label = context.clone();
    store
        .read(move |tx| assert_exactly(tx, applied, &label))
        .await?;
    store.close().await?;
    assert_eq!(integrity(&database)?, "ok", "{context}");

    run_workload(&database).await?;

    let store = Store::open(&database).await?;
    let label = format!("resumed after {context}");
    store
        .read(move |tx| assert_exactly(tx, BATCHES, &label))
        .await?;
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn every_crash_point_of_the_store_leaves_a_consistent_database() -> TestResult {
    let directory = tempfile::tempdir()?;
    let passings = dry_run(directory.path())?;

    let reached: Vec<&str> = passings.keys().map(String::as_str).collect();
    let mut declared: Vec<&str> = POINTS
        .iter()
        .copied()
        .filter(|point| point.starts_with("store."))
        .collect();
    declared.sort_unstable();
    assert_eq!(
        reached, declared,
        "the workload must reach every store point"
    );
    assert_eq!(passings["store.commit.after"], BATCHES);

    for (point, count) in &passings {
        for passing in 1..=*count {
            let database = directory.path().join(format!("{point}-{passing}.sqlite3"));
            let status = workload_child(&database)?
                .env("METEOR_CRASH_AT", format!("{point}:{passing}"))
                .status()?;
            assert_eq!(
                status.signal(),
                Some(SIGKILL),
                "{point}:{passing}: {status}"
            );
            let migrations = passings["store.migrate.commit.after"];
            check_after_kill(database, point, passing, migrations).await?;
        }
    }
    Ok(())
}
