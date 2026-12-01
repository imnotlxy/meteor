//! The index of the room keys that are yet to be backed up, which is this
//! crate's own and so no step of opening a store: who makes it, what a store
//! without it does, and how it comes back.

use crate::{
    DATABASE_NAME, LOCK_KEY, OlmStore, StoreError,
    store::{ROOM_KEYS_TO_BACK_UP, ROOM_KEYS_TO_BACK_UP_INDEX},
};
use matrix_sdk_crypto::{Account, olm::InboundGroupSession, store::CryptoStore};
use meteor_net::testing::scratch_dir;
use ruma::{device_id, room_id, user_id};
use rusqlite::{Connection, StatementStatus};
use std::{error::Error, path::Path};

type TestResult = Result<(), Box<dyn Error>>;

/// Longer than any of these tests runs.
const LEASE_MS: u32 = 600_000;
const BACKUP: &str = "1";

async fn room_keys(count: usize) -> Vec<InboundGroupSession> {
    let account = Account::with_device_id(user_id!("@alice:example.org"), device_id!("DEVICE"));
    let mut room_keys = Vec::new();
    for _ in 0..count {
        let (_, room_key) = account
            .create_group_session_pair_with_defaults(room_id!("!room:example.org"))
            .await;
        room_keys.push(room_key);
    }
    room_keys
}

/// Takes the lease on the store as `holder`, which has to get it.
async fn leased(store: &OlmStore, holder: &str) -> TestResult {
    let generation = store
        .try_take_leased_lock(LEASE_MS, LOCK_KEY, holder)
        .await?
        .ok_or("the lease is with another holder")?;
    store.fence().lease_taken(generation);
    Ok(())
}

fn is_indexed(dir: &Path) -> rusqlite::Result<bool> {
    Connection::open(dir.join(DATABASE_NAME))?.query_row(
        "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?1)",
        [ROOM_KEYS_TO_BACK_UP_INDEX],
        |row| row.get(0),
    )
}

/// How the store's own statement went about finding the room keys to back
/// up: the rows it read without an index to go by, and SQLite's plan for it.
///
/// The plan is asked after the statement ran. SQLite plans with the tables
/// and indexes a connection last saw, and only looks for news of them when a
/// statement runs, which is also when one that was prepared before is
/// planned anew.
async fn search_of(store: &OlmStore) -> Result<(i32, Vec<String>), StoreError> {
    store
        .read(|connection| {
            let mut statement = connection.prepare_cached(ROOM_KEYS_TO_BACK_UP)?;
            statement.reset_status(StatementStatus::FullscanStep);
            let mut rows = statement.query(())?;
            while rows.next()?.is_some() {}
            drop(rows);
            let read_unindexed = statement.get_status(StatementStatus::FullscanStep);
            let mut plan =
                connection.prepare(&format!("EXPLAIN QUERY PLAN {ROOM_KEYS_TO_BACK_UP}"))?;
            let steps = plan.query_map((), |row| row.get::<_, String>(3))?;
            Ok((read_unindexed, steps.collect::<rusqlite::Result<Vec<_>>>()?))
        })
        .await
}

async fn to_back_up(store: &OlmStore) -> Result<usize, Box<dyn Error>> {
    let room_keys = store.inbound_group_sessions_for_backup(BACKUP, usize::MAX);
    Ok(room_keys.await?.len())
}

/// Without the index this reads every room key the store has, each time
/// the backup looks for something to upload. A statement prepared before
/// there was an index goes by it as well from then on.
#[tokio::test]
async fn room_keys_to_back_up_are_found_by_their_index() -> TestResult {
    let dir = scratch_dir("room-keys-to-back-up");
    let store = OlmStore::open_alone(&dir).await?;
    let room_keys = room_keys(5).await;
    room_keys[..3]
        .iter()
        .for_each(|key| key.mark_as_backed_up());
    store
        .save_inbound_group_sessions(room_keys, Some(BACKUP))
        .await?;
    let (read_unindexed, plan) = search_of(&store).await?;
    assert!(read_unindexed >= 4, "{read_unindexed}");
    assert_eq!(plan, ["SCAN inbound_group_session"]);
    assert_eq!(to_back_up(&store).await?, 2);

    store.index_room_keys_to_back_up().await?;

    let (read_unindexed, plan) = search_of(&store).await?;
    assert_eq!(read_unindexed, 0);
    assert_eq!(
        plan,
        ["SEARCH inbound_group_session USING INDEX \
          inbound_group_session_not_backed_up_idx (backed_up=?)"]
    );
    assert_eq!(to_back_up(&store).await?, 2);
    store.close().await?;
    Ok(())
}

/// Opening is what a process without the lease does as well, one that shows
/// a notification among them, and making the index takes as long as reading
/// every room key does.
#[tokio::test]
async fn opening_a_store_makes_no_index_and_its_room_keys_are_found_without() -> TestResult {
    let dir = scratch_dir("room-keys-not-indexed");
    let main = OlmStore::open(&dir, "main").await?;
    leased(&main, "main").await?;
    main.save_inbound_group_sessions(room_keys(2).await, None)
        .await?;
    main.close().await?;

    let push = OlmStore::open(&dir, "push").await?;
    let main = OlmStore::open(&dir, "main").await?;

    assert!(!is_indexed(&dir)?);
    assert_eq!(to_back_up(&push).await?, 2);
    assert_eq!(to_back_up(&main).await?, 2);
    Ok(())
}

#[tokio::test]
async fn only_the_holder_of_the_lease_makes_the_index() -> TestResult {
    let dir = scratch_dir("room-keys-indexed-under-lease");
    let main = OlmStore::open(&dir, "main").await?;
    let push = OlmStore::open(&dir, "push").await?;

    let without_a_lease = push.index_room_keys_to_back_up().await;
    assert!(
        matches!(without_a_lease, Err(StoreError::LeaseNotTaken)),
        "{without_a_lease:?}"
    );
    leased(&main, "main").await?;
    main.lease_hold().give_up_lease(LOCK_KEY).await?;
    leased(&push, "push").await?;
    let after_its_turn = main.index_room_keys_to_back_up().await;
    assert!(
        matches!(after_its_turn, Err(StoreError::LeaseLost)),
        "{after_its_turn:?}"
    );
    assert!(!is_indexed(&dir)?);

    push.index_room_keys_to_back_up().await?;
    assert!(is_indexed(&dir)?);
    Ok(())
}

/// Every wake of the backup asks for the index, so one that is there has to
/// cost nothing: no transaction, and no asking for the lease either.
#[tokio::test]
async fn an_index_that_is_there_takes_no_write_and_no_lease() -> TestResult {
    let dir = scratch_dir("room-keys-indexed-already");
    let main = OlmStore::open(&dir, "main").await?;
    let push = OlmStore::open(&dir, "push").await?;
    leased(&main, "main").await?;
    main.index_room_keys_to_back_up().await?;
    let (main_before, push_before) = (main.write_cost(), push.write_cost());

    main.index_room_keys_to_back_up().await?;
    push.index_room_keys_to_back_up().await?;

    assert_eq!((main.write_cost() - main_before).transactions, 0);
    assert_eq!((push.write_cost() - push_before).transactions, 0);
    Ok(())
}

/// A step of the SDK that changes a table's columns makes the table anew,
/// and what this crate added to the old one goes with it.
#[tokio::test]
async fn the_index_comes_back_after_the_table_was_made_anew() -> TestResult {
    let dir = scratch_dir("room-keys-table-anew");
    let store = OlmStore::open_alone(&dir).await?;
    let room_keys = room_keys(4).await;
    room_keys[0].mark_as_backed_up();
    store
        .save_inbound_group_sessions(room_keys, Some(BACKUP))
        .await?;
    store.index_room_keys_to_back_up().await?;
    store.close().await?;
    Connection::open(dir.join(DATABASE_NAME))?.execute_batch(
        "BEGIN;
         CREATE TABLE anew AS SELECT * FROM inbound_group_session;
         DROP TABLE inbound_group_session;
         ALTER TABLE anew RENAME TO inbound_group_session;
         COMMIT;",
    )?;
    assert!(!is_indexed(&dir)?);

    let store = OlmStore::open_alone(&dir).await?;
    assert_eq!(to_back_up(&store).await?, 3);
    store.index_room_keys_to_back_up().await?;

    assert!(is_indexed(&dir)?);
    assert_eq!(to_back_up(&store).await?, 3);
    store.close().await?;
    let integrity: String = Connection::open(dir.join(DATABASE_NAME))?.query_row(
        "PRAGMA integrity_check",
        (),
        |row| row.get(0),
    )?;
    assert_eq!(integrity, "ok");
    Ok(())
}
