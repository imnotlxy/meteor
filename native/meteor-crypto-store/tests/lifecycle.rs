//! The fence and the store's connections coming and going.

use matrix_sdk_crypto::store::CryptoStore;
use meteor_crypto_store::{DATABASE_NAME, LOCK_KEY, OlmStore, StoreError};
use rusqlite::Connection;
use std::{error::Error, path::Path, sync::Arc};
use tempfile::tempdir;
use tokio::sync::Barrier;

type TestResult = Result<(), Box<dyn Error>>;

const KEY: &str = "probe";

async fn taken_by(store: &OlmStore, duration_ms: u32, holder: &str) -> Result<u64, StoreError> {
    let taken = store
        .try_take_leased_lock(duration_ms, LOCK_KEY, holder)
        .await?;
    let generation = taken.ok_or(StoreError::LeaseLost)?;
    store.fence().lease_taken(generation);
    Ok(generation)
}

fn lease_runs_out(dir: &Path) -> rusqlite::Result<()> {
    let connection = Connection::open(dir.join(DATABASE_NAME))?;
    connection.execute("UPDATE lease_locks SET expiration = 0", ())?;
    Ok(())
}

#[tokio::test]
async fn a_store_without_a_turn_claims_nothing() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;

    store.set_custom_value(KEY, vec![1]).await?;

    assert_eq!(store.get_custom_value(KEY).await?, Some(vec![1]));
    Ok(())
}

#[tokio::test]
async fn the_holder_of_the_lease_writes() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    taken_by(&store, 60_000, "main").await?;

    store.set_custom_value(KEY, vec![1]).await?;

    assert!(!store.fence().is_lost());
    assert_eq!(store.get_custom_value(KEY).await?, Some(vec![1]));
    Ok(())
}

#[tokio::test]
async fn a_write_after_another_process_took_over_saves_nothing() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    taken_by(&main, 60_000, "main").await?;
    lease_runs_out(dir.path())?;
    taken_by(&push, 60_000, "push").await?;

    let refused = main.set_custom_value(KEY, vec![1]).await;

    assert!(matches!(refused, Err(StoreError::LeaseLost)), "{refused:?}");
    assert!(main.fence().is_lost());
    assert_eq!(push.get_custom_value(KEY).await?, None);
    Ok(())
}

#[tokio::test]
async fn the_same_holder_under_a_later_generation_is_another_turn() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let other = OlmStore::open(dir.path(), "other").await?;
    taken_by(&main, 60_000, "main").await?;
    lease_runs_out(dir.path())?;
    taken_by(&other, 60_000, "other").await?;
    lease_runs_out(dir.path())?;
    let second_main = OlmStore::open(dir.path(), "main").await?;
    taken_by(&second_main, 60_000, "main").await?;

    let refused = main.set_custom_value(KEY, vec![1]).await;

    assert!(matches!(refused, Err(StoreError::LeaseLost)), "{refused:?}");
    Ok(())
}

#[tokio::test]
async fn a_lost_turn_stays_lost_until_a_new_one_begins() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    taken_by(&main, 60_000, "main").await?;
    main.fence().lease_refused();

    let refused = main.set_custom_value(KEY, vec![1]).await;
    assert!(matches!(refused, Err(StoreError::LeaseLost)), "{refused:?}");

    assert!(main.fence().begin_turn());
    main.set_custom_value(KEY, vec![2]).await?;
    assert_eq!(main.get_custom_value(KEY).await?, Some(vec![2]));
    Ok(())
}

#[tokio::test]
async fn a_transaction_that_changes_nothing_has_nothing_to_refuse() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    taken_by(&main, 60_000, "main").await?;
    main.fence().lease_refused();

    main.save_changes(Default::default()).await?;
    main.remove_custom_value("never-there").await?;

    Ok(())
}

fn lease_cannot_be_read(dir: &Path) -> rusqlite::Result<()> {
    let connection = Connection::open(dir.join(DATABASE_NAME))?;
    connection.execute_batch("ALTER TABLE lease_locks RENAME TO lease_locks_away")
}

fn lease_can_be_read_again(dir: &Path) -> rusqlite::Result<()> {
    let connection = Connection::open(dir.join(DATABASE_NAME))?;
    connection.execute_batch("ALTER TABLE lease_locks_away RENAME TO lease_locks")
}

fn sqlite_error_in_chain(error: &(dyn Error + 'static)) -> bool {
    let mut cause = Some(error);
    while let Some(error) = cause {
        if error.downcast_ref::<rusqlite::Error>().is_some() {
            return true;
        }
        cause = error.source();
    }
    false
}

#[tokio::test]
async fn a_lease_that_cannot_be_read_is_not_a_lost_one() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    taken_by(&store, 60_000, "main").await?;
    lease_cannot_be_read(dir.path())?;

    let refused = store.set_custom_value(KEY, vec![1]).await;

    let Err(error) = refused else {
        panic!("the write went through");
    };
    assert!(matches!(error, StoreError::LeaseUnverified(_)), "{error:?}");
    assert!(sqlite_error_in_chain(&error), "{error:?}");
    assert!(!store.fence().is_lost());
    assert!(store.fence().fault().is_some());
    assert_eq!(store.get_custom_value(KEY).await?, None);
    Ok(())
}

#[tokio::test]
async fn a_turn_stays_stopped_after_its_lease_could_not_be_read() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    taken_by(&store, 60_000, "main").await?;
    lease_cannot_be_read(dir.path())?;
    let _ = store.set_custom_value(KEY, vec![1]).await;
    lease_can_be_read_again(dir.path())?;

    let refused = store.set_custom_value(KEY, vec![2]).await;
    assert!(
        matches!(refused, Err(StoreError::LeaseUnverified(_))),
        "{refused:?}"
    );
    assert_eq!(store.get_custom_value(KEY).await?, None);

    assert!(
        store.fence().begin_turn(),
        "the machine is behind the store"
    );
    assert!(store.fence().fault().is_none());
    store.set_custom_value(KEY, vec![3]).await?;
    assert_eq!(store.get_custom_value(KEY).await?, Some(vec![3]));
    Ok(())
}

#[tokio::test]
async fn a_process_that_lost_its_turn_can_take_a_lease_again() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    taken_by(&main, 60_000, "main").await?;
    main.fence().lease_refused();

    let taken = main.try_take_leased_lock(60_000, LOCK_KEY, "main").await?;

    assert!(taken.is_some());
    Ok(())
}

#[tokio::test]
async fn a_closed_store_refuses_and_a_reopened_one_goes_on() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    store.set_custom_value(KEY, vec![1]).await?;

    store.close().await?;
    store.close().await?;

    let read = store.get_custom_value(KEY).await;
    assert!(matches!(read, Err(StoreError::Closed)), "{read:?}");
    let write = store.set_custom_value(KEY, vec![2]).await;
    assert!(matches!(write, Err(StoreError::Closed)), "{write:?}");

    store.reopen().await?;
    store.reopen().await?;
    assert_eq!(store.get_custom_value(KEY).await?, Some(vec![1]));
    store.set_custom_value(KEY, vec![2]).await?;
    assert_eq!(store.get_custom_value(KEY).await?, Some(vec![2]));
    Ok(())
}

#[tokio::test]
async fn closing_empties_the_log_while_another_process_is_on_the_file() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    let _other_process = OlmStore::open(dir.path(), "push").await?;
    store.set_custom_value(KEY, vec![1]).await?;

    store.close().await?;

    let log = dir.path().join(format!("{DATABASE_NAME}-wal"));
    assert_eq!(std::fs::metadata(log)?.len(), 0);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn stores_making_a_new_file_together_all_get_it() -> TestResult {
    let dir = tempdir()?;
    let barrier = Arc::new(Barrier::new(8));
    let openings: Vec<_> = (0..8)
        .map(|process| {
            let path = dir.path().to_owned();
            let barrier = barrier.clone();
            tokio::spawn(async move {
                barrier.wait().await;
                OlmStore::open(path, &format!("process-{process}")).await
            })
        })
        .collect();
    for opening in openings {
        opening.await??;
    }
    Ok(())
}

/// Each step of a migration looks at the version before it writes, which an
/// opening beside it must not turn into a failure to open. Only signing in
/// makes a file, so it is in its journal mode by the time a second process
/// comes along.
#[tokio::test(flavor = "multi_thread")]
async fn processes_opening_a_file_to_migrate_together_all_get_it() -> TestResult {
    let dir = tempdir()?;
    let file = Connection::open(dir.path().join(DATABASE_NAME))?;
    file.query_row("PRAGMA journal_mode = wal", (), |_| Ok(()))?;
    let barrier = Arc::new(Barrier::new(8));
    let openings: Vec<_> = (0..8)
        .map(|process| {
            let path = dir.path().to_owned();
            let barrier = barrier.clone();
            tokio::spawn(async move {
                barrier.wait().await;
                OlmStore::open(path, &format!("process-{process}")).await
            })
        })
        .collect();
    for opening in openings {
        opening.await??;
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn saves_at_the_same_time_all_arrive() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    let barrier = Arc::new(Barrier::new(16));
    let writers: Vec<_> = (0..16u8)
        .map(|value| {
            let store = store.clone();
            let barrier = barrier.clone();
            tokio::spawn(async move {
                barrier.wait().await;
                store
                    .set_custom_value(&format!("key-{value}"), vec![value])
                    .await
            })
        })
        .collect();
    for writer in writers {
        writer.await??;
    }
    for value in 0..16u8 {
        let stored = store.get_custom_value(&format!("key-{value}")).await?;
        assert_eq!(stored, Some(vec![value]));
    }
    Ok(())
}
