//! Reads and writes don't hold each other up. Every test here hangs, and is
//! killed by the test runner, if one side waits for the other, so no test
//! needs a clock.

use meteor_store::{Store, StoreError, SyncConnection};
use std::sync::{Arc, Barrier, mpsc};
use tempfile::TempDir;
use tokio::task::JoinSet;

type TestResult = Result<(), Box<dyn std::error::Error>>;

const POOL_SIZE: usize = 4;

async fn store() -> Result<(Store, TempDir), Box<dyn std::error::Error>> {
    let directory = tempfile::tempdir()?;
    let store = Store::open(directory.path().join("meteor.sqlite3")).await?;
    Ok((store, directory))
}

async fn set_pos(store: &Store, pos: &'static str) -> Result<(), StoreError> {
    store
        .write_replayable(move |tx| tx.set_sync_pos(SyncConnection::Rooms, pos))
        .await
}

async fn pos(store: &Store) -> Result<Option<String>, StoreError> {
    store.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await
}

#[tokio::test(flavor = "multi_thread")]
async fn a_read_in_progress_does_not_hold_up_a_commit_and_keeps_its_snapshot() -> TestResult {
    let (store, _directory) = store().await?;
    set_pos(&store, "old").await?;
    let (reading, read_started) = mpsc::channel();
    let (committed, commit_done) = mpsc::channel::<()>();

    let reader = store.clone();
    let read = tokio::spawn(async move {
        reader
            .read(move |tx| {
                let first = tx.sync_pos(SyncConnection::Rooms)?;
                let _ = reading.send(());
                let _ = commit_done.recv();
                Ok((first, tx.sync_pos(SyncConnection::Rooms)?))
            })
            .await
    });
    tokio::task::spawn_blocking(move || read_started.recv()).await??;

    set_pos(&store, "new").await?;

    assert_eq!(pos(&store).await?.as_deref(), Some("new"));
    committed.send(())?;
    let (first, second) = read.await??;
    assert_eq!(first.as_deref(), Some("old"));
    assert_eq!(second.as_deref(), Some("old"));
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn a_write_in_progress_does_not_hold_up_reads_nor_show_in_them() -> TestResult {
    let (store, _directory) = store().await?;
    set_pos(&store, "old").await?;
    let (writing, write_started) = mpsc::channel();
    let (read_finished, read_done) = mpsc::channel::<()>();

    let writer = store.clone();
    let write = tokio::spawn(async move {
        writer
            .write_replayable(move |tx| {
                tx.set_sync_pos(SyncConnection::Rooms, "new")?;
                let _ = writing.send(());
                let _ = read_done.recv();
                Ok(())
            })
            .await
    });
    tokio::task::spawn_blocking(move || write_started.recv()).await??;

    assert_eq!(pos(&store).await?.as_deref(), Some("old"));

    read_finished.send(())?;
    write.await??;
    assert_eq!(pos(&store).await?.as_deref(), Some("new"));
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn a_full_read_pool_leaves_the_writer_free() -> TestResult {
    let (store, _directory) = store().await?;
    let all_reading = Arc::new(Barrier::new(POOL_SIZE + 1));
    let release = Arc::new(Barrier::new(POOL_SIZE + 1));

    let mut reads = JoinSet::new();
    for _ in 0..POOL_SIZE {
        let reader = store.clone();
        let (all_reading, release) = (Arc::clone(&all_reading), Arc::clone(&release));
        reads.spawn(async move {
            reader
                .read(move |tx| {
                    tx.sync_pos(SyncConnection::Rooms)?;
                    all_reading.wait();
                    release.wait();
                    Ok(())
                })
                .await
        });
    }
    let barrier = Arc::clone(&all_reading);
    tokio::task::spawn_blocking(move || barrier.wait()).await?;

    set_pos(&store, "written").await?;

    tokio::task::spawn_blocking(move || release.wait()).await?;
    while let Some(read) = reads.join_next().await {
        read??;
    }
    assert_eq!(pos(&store).await?.as_deref(), Some("written"));
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn more_reads_than_connections_all_finish() -> TestResult {
    let (store, _directory) = store().await?;
    set_pos(&store, "value").await?;

    let mut reads = JoinSet::new();
    for _ in 0..POOL_SIZE * 16 {
        let reader = store.clone();
        reads.spawn(async move { pos(&reader).await });
    }

    while let Some(read) = reads.join_next().await {
        assert_eq!(read??.as_deref(), Some("value"));
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn concurrent_writers_are_serialized_without_a_lost_update() -> TestResult {
    let (store, _directory) = store().await?;
    let mut writes = JoinSet::new();
    for _ in 0..64 {
        let writer = store.clone();
        writes.spawn(async move {
            writer
                .write_replayable(|tx| {
                    let count = tx
                        .sync_pos(SyncConnection::E2ee)?
                        .map_or(0, |pos| pos.len());
                    tx.set_sync_pos(SyncConnection::E2ee, &"x".repeat(count + 1))
                })
                .await
        });
    }
    while let Some(write) = writes.join_next().await {
        write??;
    }

    let count = store.read(|tx| tx.sync_pos(SyncConnection::E2ee)).await?;
    assert_eq!(count.map(|pos| pos.len()), Some(64));
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn a_commit_is_visible_to_the_next_read_at_once() -> TestResult {
    let (store, _directory) = store().await?;
    for round in 0..200_u32 {
        store
            .write_replayable(move |tx| tx.set_sync_pos(SyncConnection::Rooms, &round.to_string()))
            .await?;
        assert_eq!(pos(&store).await?, Some(round.to_string()));
    }
    Ok(())
}
