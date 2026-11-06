//! Opening, transactions, closing and damage: what the store promises around
//! the queries.

use meteor_store::{ReadStore, Store, StoreError, SyncConnection, remove_database};
use rusqlite::Connection;
use std::{fs, path::Path, sync::mpsc};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const DATABASE: &str = "meteor.sqlite3";

async fn set_pos(store: &Store, pos: &'static str) -> Result<(), StoreError> {
    store
        .write_replayable(move |tx| tx.set_sync_pos(SyncConnection::Rooms, pos))
        .await
}

async fn pos(store: &Store) -> Result<Option<String>, StoreError> {
    store.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await
}

fn side_file(path: &Path, suffix: &str) -> std::path::PathBuf {
    let mut file = path.as_os_str().to_owned();
    file.push(suffix);
    file.into()
}

#[tokio::test]
async fn opening_creates_the_directory_and_a_reopen_finds_the_data() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join("native").join(DATABASE);

    let store = Store::open(&path).await?;
    set_pos(&store, "kept").await?;
    store.close().await?;

    let store = Store::open(&path).await?;
    assert_eq!(pos(&store).await?.as_deref(), Some("kept"));
    Ok(())
}

#[tokio::test]
async fn a_failed_transaction_leaves_nothing_behind() -> TestResult {
    let directory = tempfile::tempdir()?;
    let store = Store::open(directory.path().join(DATABASE)).await?;
    set_pos(&store, "before").await?;

    let failed = store
        .write_replayable(|tx| {
            tx.set_sync_pos(SyncConnection::Rooms, "during")?;
            Err::<(), _>(StoreError::Closed)
        })
        .await;

    assert!(matches!(failed, Err(StoreError::Closed)), "{failed:?}");
    assert_eq!(pos(&store).await?.as_deref(), Some("before"));
    Ok(())
}

#[tokio::test]
async fn a_panic_in_a_write_rolls_back_and_the_writer_goes_on() -> TestResult {
    let directory = tempfile::tempdir()?;
    let store = Store::open(directory.path().join(DATABASE)).await?;

    let panicked = store
        .write_replayable(|tx| {
            tx.set_sync_pos(SyncConnection::Rooms, "during")?;
            panic!("a bug in the caller");
            #[allow(unreachable_code)]
            Ok(())
        })
        .await;

    assert!(
        matches!(panicked, Err(StoreError::Panicked)),
        "{panicked:?}"
    );
    assert_eq!(pos(&store).await?, None);
    set_pos(&store, "after").await?;
    assert_eq!(pos(&store).await?.as_deref(), Some("after"));
    Ok(())
}

#[tokio::test]
async fn a_panic_in_a_read_leaves_the_pool_working() -> TestResult {
    let directory = tempfile::tempdir()?;
    let store = Store::open(directory.path().join(DATABASE)).await?;

    let panicked = store
        .read(|_| {
            panic!("a bug in the caller");
            #[allow(unreachable_code)]
            Ok(())
        })
        .await;

    assert!(
        matches!(panicked, Err(StoreError::Panicked)),
        "{panicked:?}"
    );
    assert_eq!(pos(&store).await?, None);
    Ok(())
}

#[tokio::test]
async fn a_write_sees_its_own_changes_before_they_commit() -> TestResult {
    let directory = tempfile::tempdir()?;
    let store = Store::open(directory.path().join(DATABASE)).await?;

    let seen = store
        .write_replayable(|tx| {
            tx.set_sync_pos(SyncConnection::Rooms, "mine")?;
            tx.sync_pos(SyncConnection::Rooms)
        })
        .await?;

    assert_eq!(seen.as_deref(), Some("mine"));
    Ok(())
}

#[tokio::test]
async fn finalizing_folds_everything_into_the_main_file_so_it_can_move() -> TestResult {
    let directory = tempfile::tempdir()?;
    let temporary = directory.path().join("meteor.sqlite3.tmp");
    let path = directory.path().join(DATABASE);
    let store = Store::open(&temporary).await?;
    set_pos(&store, "moved").await?;
    assert_eq!(pos(&store).await?.as_deref(), Some("moved"));

    store.finalize().await?;

    assert!(!side_file(&temporary, "-wal").exists());
    assert!(!side_file(&temporary, "-shm").exists());
    fs::rename(&temporary, &path)?;
    let store = Store::open(&path).await?;
    assert_eq!(pos(&store).await?.as_deref(), Some("moved"));
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn a_read_in_another_connection_keeps_the_database_from_being_declared_movable() -> TestResult
{
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    let store = Store::open(&path).await?;
    set_pos(&store, "kept").await?;
    let other_process = ReadStore::open(&path).await?;
    let (reading, read_started) = mpsc::channel();
    let (finalized, finalize_done) = mpsc::channel::<()>();
    let read = tokio::spawn(async move {
        other_process
            .read(move |tx| {
                let pos = tx.sync_pos(SyncConnection::Rooms)?;
                let _ = reading.send(());
                let _ = finalize_done.recv();
                Ok(pos)
            })
            .await
    });
    tokio::task::spawn_blocking(move || read_started.recv()).await??;

    let refused = store.finalize().await;

    assert!(matches!(refused, Err(StoreError::InUse)), "{refused:?}");
    finalized.send(())?;
    assert_eq!(read.await??.as_deref(), Some("kept"));
    let store = Store::open(&path).await?;
    assert_eq!(pos(&store).await?.as_deref(), Some("kept"));
    Ok(())
}

#[tokio::test]
async fn an_idle_connection_elsewhere_keeps_the_database_from_being_declared_movable() -> TestResult
{
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    let store = Store::open(&path).await?;
    set_pos(&store, "kept").await?;
    let other_process = ReadStore::open(&path).await?;
    other_process
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await?;

    let refused = store.finalize().await;

    assert!(matches!(refused, Err(StoreError::InUse)), "{refused:?}");
    assert_eq!(fs::metadata(side_file(&path, "-wal"))?.len(), 0);
    let still_reads = other_process
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await?;
    assert_eq!(still_reads.as_deref(), Some("kept"));
    Ok(())
}

#[tokio::test]
async fn a_plain_close_lets_other_connections_go_on() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    let store = Store::open(&path).await?;
    set_pos(&store, "kept").await?;
    let other_process = ReadStore::open(&path).await?;
    other_process
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await?;

    store.close().await?;

    let read = other_process
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await?;
    assert_eq!(read.as_deref(), Some("kept"));
    Ok(())
}

#[tokio::test]
async fn writes_queued_before_a_close_still_land() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    let store = Store::open(&path).await?;

    let (written, closed) = tokio::join!(set_pos(&store, "queued"), store.close());
    written?;
    closed?;

    let store = Store::open(&path).await?;
    assert_eq!(pos(&store).await?.as_deref(), Some("queued"));
    Ok(())
}

#[tokio::test]
async fn a_closed_store_refuses_further_work_through_every_clone() -> TestResult {
    let directory = tempfile::tempdir()?;
    let store = Store::open(directory.path().join(DATABASE)).await?;
    let clone = store.clone();
    let reader = store.reader();

    store.close().await?;

    assert!(matches!(
        set_pos(&clone, "x").await,
        Err(StoreError::Closed)
    ));
    assert!(matches!(pos(&clone).await, Err(StoreError::Closed)));
    let read = reader.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await;
    assert!(matches!(read, Err(StoreError::Closed)), "{read:?}");
    assert!(matches!(store.close().await, Err(StoreError::Closed)));
    Ok(())
}

#[tokio::test]
async fn dropping_every_handle_finishes_the_queue_and_releases_the_file() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    let store = Store::open(&path).await?;
    set_pos(&store, "kept").await?;
    drop(store);

    let store = Store::open(&path).await?;
    assert_eq!(pos(&store).await?.as_deref(), Some("kept"));
    Ok(())
}

#[tokio::test]
async fn a_read_only_open_sees_what_the_app_wrote() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    let store = Store::open(&path).await?;
    set_pos(&store, "from the app").await?;

    let reader = ReadStore::open(&path).await?;

    let read = reader.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await?;
    assert_eq!(read.as_deref(), Some("from the app"));
    Ok(())
}

#[tokio::test]
async fn a_read_only_open_creates_nothing_when_there_is_no_database() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);

    let opened = ReadStore::open(&path).await;

    assert!(matches!(opened, Err(StoreError::Missing)));
    assert!(!path.exists());
    Ok(())
}

#[tokio::test]
async fn a_read_only_open_leaves_an_unmigrated_database_to_the_app() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    Connection::open(&path)?.execute_batch("CREATE TABLE old(id INTEGER);")?;

    let opened = ReadStore::open(&path).await;

    assert!(
        matches!(opened, Err(StoreError::OlderSchema { found: 0, .. })),
        "{:?}",
        opened.err()
    );
    Ok(())
}

#[tokio::test]
async fn a_database_from_a_newer_build_is_refused_by_both_kinds_of_open() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    Store::open(&path).await?.close().await?;
    Connection::open(&path)?.pragma_update(None, "user_version", 99)?;

    let written = Store::open(&path).await;
    let read = ReadStore::open(&path).await;

    assert!(
        matches!(written, Err(StoreError::NewerSchema { found: 99, .. })),
        "{:?}",
        written.err()
    );
    assert!(
        matches!(read, Err(StoreError::NewerSchema { found: 99, .. })),
        "{:?}",
        read.err()
    );
    Ok(())
}

#[tokio::test]
async fn garbage_in_place_of_the_database_reads_as_corrupt_and_can_be_rebuilt() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    let crypto = directory.path().join("matrix-sdk-crypto.sqlite3");
    fs::write(&path, [0x5a_u8; 4096])?;
    fs::write(side_file(&path, "-wal"), b"stale")?;
    fs::write(&crypto, b"keys")?;

    let opened = Store::open(&path).await;

    match opened {
        Err(error) => assert!(error.is_corrupt(), "{error:?}"),
        Ok(_) => panic!("garbage opened as a database"),
    }

    remove_database(&path)?;

    assert!(!side_file(&path, "-wal").exists());
    assert_eq!(fs::read(&crypto)?, b"keys");
    let store = Store::open(&path).await?;
    assert_eq!(pos(&store).await?, None);
    Ok(())
}

#[tokio::test]
async fn damage_below_the_header_surfaces_as_corrupt_when_read() -> TestResult {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join(DATABASE);
    let store = Store::open(&path).await?;
    set_pos(&store, "soon lost").await?;
    store.close().await?;

    let mut bytes = fs::read(&path)?;
    let page_size = usize::from(u16::from_be_bytes([bytes[16], bytes[17]]));
    bytes[page_size..].fill(0x5a);
    fs::write(&path, bytes)?;

    let store = Store::open(&path).await;
    let error = match store {
        Ok(store) => pos(&store).await.err(),
        Err(error) => Some(error),
    };

    assert!(
        error.as_ref().is_some_and(StoreError::is_corrupt),
        "{error:?}"
    );
    Ok(())
}

#[tokio::test]
async fn removing_a_database_that_is_not_there_is_fine() -> TestResult {
    let directory = tempfile::tempdir()?;
    remove_database(&directory.path().join(DATABASE))?;
    Ok(())
}
