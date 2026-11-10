//! The fence and the store's connections coming and going.

use matrix_sdk_crypto::store::{CryptoStore, types::Changes};
use meteor_crypto_store::{Clock, DATABASE_NAME, LOCK_KEY, LeaseHold, OlmStore, StoreError};
use rusqlite::Connection;
use std::{
    error::Error,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tempfile::tempdir;
use tokio::sync::Barrier;

type TestResult = Result<(), Box<dyn Error>>;

const KEY: &str = "probe";

/// Clocks a test moves, for the stores of all its processes.
#[derive(Debug)]
struct MovedClock {
    wall: AtomicU64,
    uptime: AtomicU64,
}

impl MovedClock {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            wall: AtomicU64::new(1_700_000_000_000),
            uptime: AtomicU64::new(86_400_000),
        })
    }

    fn day_goes_on_by(&self, time: Duration) {
        self.wall.fetch_add(millis(time), Ordering::Relaxed);
    }

    fn device_runs_for(&self, time: Duration) {
        self.uptime.fetch_add(millis(time), Ordering::Relaxed);
    }

    fn device_restarts(&self) {
        self.uptime.store(0, Ordering::Relaxed);
    }
}

impl Clock for MovedClock {
    fn wall(&self) -> u64 {
        self.wall.load(Ordering::Relaxed)
    }

    fn uptime(&self) -> u64 {
        self.uptime.load(Ordering::Relaxed)
    }
}

fn millis(time: Duration) -> u64 {
    u64::try_from(time.as_millis()).unwrap_or(u64::MAX)
}

/// The stores of the app and of a notification process on one file and one
/// device, with a lease of the app's that ran out under its hold.
async fn held_by_main(
    dir: &Path,
    clock: &Arc<MovedClock>,
) -> Result<(OlmStore, OlmStore), StoreError> {
    let main = OlmStore::open_with_clock(dir, "main", clock.clone()).await?;
    let push = OlmStore::open_with_clock(dir, "push", clock.clone()).await?;
    taken_by(&main, 500, "main").await?;
    main.lease_hold().keep().await?;
    clock.day_goes_on_by(Duration::from_secs(1));
    Ok((main, push))
}

async fn is_refused(push: &OlmStore) -> Result<bool, StoreError> {
    let taken = push.try_take_leased_lock(500, LOCK_KEY, "push").await?;
    Ok(taken.is_none())
}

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
    connection.execute(
        "UPDATE lease_locks SET expiration = 0 WHERE key = ?1",
        [LOCK_KEY],
    )?;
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
async fn giving_up_a_lease_takes_none_that_is_free() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    let generation = taken_by(&main, 60_000, "main").await?;
    lease_runs_out(dir.path())?;

    push.lease_hold().give_up_lease(LOCK_KEY).await?;

    assert_eq!(taken_by(&main, 60_000, "main").await?, generation);
    Ok(())
}

#[tokio::test]
async fn a_lease_given_up_is_free_for_the_next() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    let generation = taken_by(&main, 60_000, "main").await?;

    main.lease_hold().give_up_lease(LOCK_KEY).await?;

    assert_eq!(taken_by(&push, 60_000, "push").await?, generation + 1);
    Ok(())
}

#[tokio::test]
async fn a_lease_or_a_hold_of_another_holder_shows_until_it_ends() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    assert!(!push.lease_hold().lease_is_with_another().await?);

    taken_by(&main, 60_000, "main").await?;
    assert!(push.lease_hold().lease_is_with_another().await?);
    assert!(!main.lease_hold().lease_is_with_another().await?);

    main.lease_hold().keep().await?;
    lease_runs_out(dir.path())?;
    assert!(push.lease_hold().lease_is_with_another().await?);

    main.lease_hold().end().await?;
    assert!(!push.lease_hold().lease_is_with_another().await?);
    Ok(())
}

#[tokio::test]
async fn a_held_lease_stays_with_its_holder_after_it_ran_out() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    let generation = taken_by(&main, 60_000, "main").await?;
    main.lease_hold().keep().await?;
    lease_runs_out(dir.path())?;

    let refused = push.try_take_leased_lock(60_000, LOCK_KEY, "push").await?;

    assert_eq!(refused, None);
    assert_eq!(taken_by(&main, 60_000, "main").await?, generation);
    main.set_custom_value(KEY, vec![1]).await?;
    assert!(!main.fence().is_lost());
    Ok(())
}

#[tokio::test]
async fn a_hold_keeps_nobody_from_other_leases() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    taken_by(&main, 60_000, "main").await?;
    main.lease_hold().keep().await?;

    let taken = push.try_take_leased_lock(60_000, "another", "push").await?;

    assert!(taken.is_some());
    Ok(())
}

#[tokio::test]
async fn the_lease_is_free_again_once_its_hold_ended() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    taken_by(&main, 60_000, "main").await?;
    main.lease_hold().keep().await?;
    lease_runs_out(dir.path())?;

    main.lease_hold().end().await?;

    assert!(taken_by(&push, 60_000, "push").await.is_ok());
    Ok(())
}

#[tokio::test]
async fn a_hold_lasts_for_its_lifetime_past_the_last_time_it_was_written() -> TestResult {
    let dir = tempdir()?;
    let clock = MovedClock::new();
    let (_main, push) = held_by_main(dir.path(), &clock).await?;

    clock.device_runs_for(LeaseHold::LIFETIME);
    assert!(is_refused(&push).await?);

    clock.device_runs_for(Duration::from_millis(1));
    assert!(!is_refused(&push).await?);
    Ok(())
}

#[tokio::test]
async fn a_hold_written_again_lasts_from_then() -> TestResult {
    let dir = tempdir()?;
    let clock = MovedClock::new();
    let (main, push) = held_by_main(dir.path(), &clock).await?;
    clock.device_runs_for(LeaseHold::LIFETIME - Duration::from_secs(1));

    main.lease_hold().keep().await?;

    clock.device_runs_for(LeaseHold::LIFETIME);
    assert!(is_refused(&push).await?);
    assert!(push.lease_hold().lease_is_with_another().await?);
    Ok(())
}

#[tokio::test]
async fn a_hold_stays_whatever_the_time_of_day_is_set_to() -> TestResult {
    let dir = tempdir()?;
    let clock = MovedClock::new();
    let (_main, push) = held_by_main(dir.path(), &clock).await?;

    clock.day_goes_on_by(Duration::from_secs(86_400));

    assert!(is_refused(&push).await?);
    assert!(push.lease_hold().lease_is_with_another().await?);
    Ok(())
}

#[tokio::test]
async fn a_hold_from_before_the_device_restarted_counts_no_more() -> TestResult {
    let dir = tempdir()?;
    let clock = MovedClock::new();
    let (_main, push) = held_by_main(dir.path(), &clock).await?;

    clock.device_restarts();

    assert!(!push.lease_hold().lease_is_with_another().await?);
    assert!(!is_refused(&push).await?);
    Ok(())
}

#[tokio::test]
async fn a_hold_counts_again_for_a_device_that_ran_as_long_as_the_one_before() -> TestResult {
    let dir = tempdir()?;
    let clock = MovedClock::new();
    let (_main, push) = held_by_main(dir.path(), &clock).await?;
    let written_at = clock.uptime();

    clock.device_restarts();
    clock.device_runs_for(Duration::from_millis(written_at));
    assert!(is_refused(&push).await?);

    clock.device_runs_for(LeaseHold::LIFETIME + Duration::from_millis(1));
    assert!(!is_refused(&push).await?);
    Ok(())
}

#[tokio::test]
async fn a_lease_that_went_to_another_process_is_not_held() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    taken_by(&main, 60_000, "main").await?;
    lease_runs_out(dir.path())?;
    taken_by(&push, 60_000, "push").await?;

    let kept = main.lease_hold().keep().await;

    assert!(matches!(kept, Err(StoreError::LeaseLost)), "{kept:?}");
    assert!(taken_by(&push, 60_000, "push").await.is_ok());
    Ok(())
}

#[tokio::test]
async fn a_lease_that_came_back_after_another_process_had_it_is_not_held() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    taken_by(&main, 60_000, "main").await?;
    lease_runs_out(dir.path())?;
    taken_by(&push, 60_000, "push").await?;
    lease_runs_out(dir.path())?;
    main.try_take_leased_lock(60_000, LOCK_KEY, "main").await?;

    let kept = main.lease_hold().keep().await;

    assert!(matches!(kept, Err(StoreError::LeaseLost)), "{kept:?}");
    lease_runs_out(dir.path())?;
    assert!(taken_by(&push, 60_000, "push").await.is_ok());
    Ok(())
}

#[tokio::test]
async fn a_store_that_took_no_lease_holds_none() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;

    let kept = main.lease_hold().keep().await;

    assert!(matches!(kept, Err(StoreError::LeaseLost)), "{kept:?}");
    Ok(())
}

#[tokio::test]
async fn ending_a_hold_leaves_that_of_another_holder() -> TestResult {
    let dir = tempdir()?;
    let main = OlmStore::open(dir.path(), "main").await?;
    let push = OlmStore::open(dir.path(), "push").await?;
    taken_by(&main, 60_000, "main").await?;
    main.lease_hold().keep().await?;
    lease_runs_out(dir.path())?;

    push.lease_hold().end().await?;

    let refused = push.try_take_leased_lock(60_000, LOCK_KEY, "push").await?;
    assert_eq!(refused, None);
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

const HANDED_ON: &str = "handed-on";

fn sync_save(token: &str) -> Changes {
    Changes {
        next_batch_token: Some(token.to_owned()),
        ..Changes::default()
    }
}

fn appended(value: u8) -> impl FnOnce(Option<Vec<u8>>) -> Result<Option<Vec<u8>>, StoreError> {
    move |stored| {
        let mut stored = stored.unwrap_or_default();
        stored.push(value);
        Ok(Some(stored))
    }
}

#[tokio::test]
async fn a_held_save_reaches_the_file_with_what_is_committed_along() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "push").await?;
    taken_by(&store, 500, "push").await?;
    store.set_custom_value(HANDED_ON, vec![1]).await?;

    let held = store.hold_token_save().await;
    store.save_changes(sync_save("t1")).await?;
    assert_eq!(store.next_batch_token().await?, None);

    held.commit_with(HANDED_ON, appended(2)).await?;

    assert_eq!(store.next_batch_token().await?.as_deref(), Some("t1"));
    assert_eq!(store.get_custom_value(HANDED_ON).await?, Some(vec![1, 2]));
    assert!(!store.fence().is_lost());
    Ok(())
}

#[tokio::test]
async fn a_save_ahead_of_the_token_is_not_held() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "push").await?;

    let held = store.hold_token_save().await;
    store.set_custom_value(KEY, vec![1]).await?;
    let ahead = Changes {
        backup_version: Some("1".to_owned()),
        ..Changes::default()
    };
    store.save_changes(ahead).await?;

    let backup = store.load_backup_keys().await?;
    assert_eq!(backup.backup_version.as_deref(), Some("1"));
    drop(held);
    assert!(!store.fence().is_lost());
    Ok(())
}

#[tokio::test]
async fn saves_that_follow_a_held_one_wait_with_it() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "push").await?;

    let held = store.hold_token_save().await;
    store.save_changes(sync_save("t1")).await?;
    let after = Changes {
        backup_version: Some("1".to_owned()),
        ..Changes::default()
    };
    store.save_changes(after).await?;
    assert_eq!(store.load_backup_keys().await?.backup_version, None);

    held.commit_with(HANDED_ON, Ok).await?;

    let backup = store.load_backup_keys().await?;
    assert_eq!(backup.backup_version.as_deref(), Some("1"));
    assert_eq!(store.get_custom_value(HANDED_ON).await?, None);
    Ok(())
}

#[tokio::test]
async fn a_held_save_that_is_dropped_saves_nothing_and_loses_the_turn() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "push").await?;
    taken_by(&store, 500, "push").await?;

    let held = store.hold_token_save().await;
    store.save_changes(sync_save("t1")).await?;
    drop(held);

    assert_eq!(store.next_batch_token().await?, None);
    assert!(store.fence().is_lost());

    assert!(store.save_changes(sync_save("t2")).await.is_err());
    store.fence().begin_turn();
    store.save_changes(sync_save("t2")).await?;
    assert_eq!(store.next_batch_token().await?.as_deref(), Some("t2"));
    Ok(())
}

#[tokio::test]
async fn a_commit_the_lease_refuses_saves_neither_the_token_nor_what_goes_along() -> TestResult {
    let dir = tempdir()?;
    let push = OlmStore::open(dir.path(), "push").await?;
    let main = OlmStore::open(dir.path(), "main").await?;
    taken_by(&push, 500, "push").await?;

    let held = push.hold_token_save().await;
    push.save_changes(sync_save("t1")).await?;
    lease_runs_out(dir.path())?;
    taken_by(&main, 500, "main").await?;
    let refused = held.commit_with(HANDED_ON, appended(1)).await;

    assert!(matches!(refused, Err(StoreError::LeaseLost)));
    assert_eq!(main.next_batch_token().await?, None);
    assert_eq!(main.get_custom_value(HANDED_ON).await?, None);
    assert!(push.fence().is_lost());
    Ok(())
}

#[tokio::test]
async fn a_commit_that_held_nothing_still_saves_what_goes_along() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "push").await?;

    let held = store.hold_token_save().await;
    held.commit_with(HANDED_ON, appended(1)).await?;

    assert_eq!(store.get_custom_value(HANDED_ON).await?, Some(vec![1]));

    store.save_changes(sync_save("t1")).await?;
    assert_eq!(store.next_batch_token().await?.as_deref(), Some("t1"));
    Ok(())
}
