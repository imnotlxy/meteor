//! The writer thread's side of the store: its connection, how durable each
//! commit is, and how the connection ends.

use crate::{
    StoreError,
    store::side_file,
    tx::{DurableTx, ReplayableTx, run_durable, run_replayable},
};
use rusqlite::Connection;
use std::{cell::Cell, path::PathBuf, sync::mpsc, time::Duration};
use tokio::sync::oneshot;

pub(crate) type Job = Box<dyn FnOnce(&Writer) + Send>;

pub(crate) enum Message {
    Job(Job),
    End(Ending, oneshot::Sender<Result<(), StoreError>>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Ending {
    /// Lets go of the database, which other connections may go on using.
    Close,
    /// Also proves that the main file alone is now the whole database.
    Finalize,
}

/// SQLite's `synchronous` level, which can only change between transactions.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Synchronous {
    /// The commit is in the WAL, synced at the next checkpoint. Killing the
    /// process loses nothing; a power cut can take back the newest commits,
    /// whole and in order.
    Normal,
    /// The WAL is synced before the commit returns.
    Full,
}

pub(crate) struct Writer {
    connection: Connection,
    path: PathBuf,
    synchronous: Cell<Synchronous>,
}

impl Writer {
    /// Takes a connection from `open_writer`, which starts at `FULL`.
    pub(crate) fn new(connection: Connection, path: PathBuf) -> Self {
        Self {
            connection,
            path,
            synchronous: Cell::new(Synchronous::Full),
        }
    }

    fn set_synchronous(&self, level: Synchronous) -> Result<(), StoreError> {
        if self.synchronous.get() != level {
            let value = match level {
                Synchronous::Normal => "NORMAL",
                Synchronous::Full => "FULL",
            };
            self.connection.pragma_update(None, "synchronous", value)?;
            self.synchronous.set(level);
        }
        Ok(())
    }

    pub(crate) fn replayable<T>(
        &self,
        work: impl FnOnce(&mut ReplayableTx<'_>) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.set_synchronous(Synchronous::Normal)?;
        run_replayable(&self.connection, work)
    }

    pub(crate) fn durable<T>(
        &self,
        work: impl FnOnce(&mut DurableTx<'_>) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        self.set_synchronous(Synchronous::Full)?;
        run_durable(&self.connection, work)
    }

    /// Moves the whole WAL into the main file, or says why it can't. Nothing
    /// waits here: a reader in the way is an answer, not something to sit out.
    fn checkpoint_everything(&self) -> Result<(), StoreError> {
        self.connection.busy_timeout(Duration::ZERO)?;
        let (busy, wal_frames, checkpointed_frames) =
            self.connection
                .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        row.get::<_, i64>(1)?,
                        row.get::<_, i64>(2)?,
                    ))
                })?;
        if busy != 0 || wal_frames != checkpointed_frames {
            return Err(StoreError::InUse);
        }
        Ok(())
    }

    fn end(self, ending: Ending) -> Result<(), StoreError> {
        // Only refreshes the query planner's statistics.
        let _ = self.connection.execute_batch("PRAGMA optimize;");
        if ending == Ending::Finalize {
            self.checkpoint_everything()?;
        }
        self.connection.close().map_err(|(_, error)| error)?;
        // SQLite removes the WAL with the last connection, so one still here
        // means somebody else has the database open, idle or not.
        if ending == Ending::Finalize && side_file(&self.path, "-wal").exists() {
            return Err(StoreError::InUse);
        }
        Ok(())
    }

    pub(crate) fn serve(self, inbox: mpsc::Receiver<Message>) {
        while let Ok(message) = inbox.recv() {
            match message {
                Message::Job(job) => job(&self),
                Message::End(ending, done) => {
                    drop(inbox);
                    let _ = done.send(self.end(ending));
                    return;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Writer;
    use crate::{
        DraftKind, DraftRow, ReadTx, Store, StoreError, SyncConnection, connection::open_writer,
    };
    use ruma::owned_room_id;
    use rusqlite::Connection;

    const NORMAL: i64 = 1;
    const FULL: i64 = 2;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn synchronous(tx: &ReadTx<'_>) -> Result<i64, StoreError> {
        Ok(tx
            .connection
            .pragma_query_value(None, "synchronous", |row| row.get(0))?)
    }

    async fn durable_level(store: &Store) -> Result<i64, StoreError> {
        store
            .write_durable(|tx| {
                tx.put_draft(&DraftRow {
                    room_id: owned_room_id!("!room:server"),
                    thread: None,
                    kind: DraftKind::Message,
                    body: vec![1],
                })?;
                synchronous(tx)
            })
            .await
    }

    async fn replayable_level(store: &Store) -> Result<i64, StoreError> {
        store
            .write_replayable(|tx| {
                tx.set_sync_pos(SyncConnection::Rooms, "pos")?;
                synchronous(tx)
            })
            .await
    }

    #[tokio::test]
    async fn each_commit_runs_at_the_level_its_transaction_declares() -> TestResult {
        let directory = tempfile::tempdir()?;
        let store = Store::open(directory.path().join("meteor.sqlite3")).await?;

        assert_eq!(durable_level(&store).await?, FULL);
        assert_eq!(replayable_level(&store).await?, NORMAL);
        assert_eq!(replayable_level(&store).await?, NORMAL);
        assert_eq!(durable_level(&store).await?, FULL);
        assert_eq!(durable_level(&store).await?, FULL);
        assert_eq!(replayable_level(&store).await?, NORMAL);
        Ok(())
    }

    #[tokio::test]
    async fn a_durable_transaction_after_a_failed_one_is_still_durable() -> TestResult {
        let directory = tempfile::tempdir()?;
        let store = Store::open(directory.path().join("meteor.sqlite3")).await?;

        let failed = store
            .write_replayable(|_| Err::<(), _>(StoreError::Closed))
            .await;

        assert!(failed.is_err());
        assert_eq!(durable_level(&store).await?, FULL);
        Ok(())
    }

    #[test]
    fn a_checkpoint_blocked_by_a_reader_is_not_taken_for_complete() -> TestResult {
        let directory = tempfile::tempdir()?;
        let path = directory.path().join("meteor.sqlite3");
        let writer = Writer::new(open_writer(&path)?, path.clone());
        writer
            .connection
            .execute_batch("CREATE TABLE t(x); INSERT INTO t VALUES (1);")?;
        let other = Connection::open(&path)?;
        other.execute_batch("BEGIN; SELECT * FROM t;")?;
        writer
            .connection
            .execute_batch("INSERT INTO t VALUES (2);")?;

        let blocked = writer.checkpoint_everything();

        assert!(matches!(blocked, Err(StoreError::InUse)), "{blocked:?}");
        let wait: i64 = writer
            .connection
            .pragma_query_value(None, "busy_timeout", |row| row.get(0))?;
        assert_eq!(wait, 0);
        other.execute_batch("COMMIT;")?;
        writer.checkpoint_everything()?;
        Ok(())
    }

    /// Such a reader lets every frame into the main file, and only keeps the
    /// WAL from being reset, so the frame counts alone would look complete.
    #[test]
    fn a_reader_of_the_newest_commit_still_blocks_the_checkpoint() -> TestResult {
        let directory = tempfile::tempdir()?;
        let path = directory.path().join("meteor.sqlite3");
        let writer = Writer::new(open_writer(&path)?, path.clone());
        writer
            .connection
            .execute_batch("CREATE TABLE t(x); INSERT INTO t VALUES (1);")?;
        let other = Connection::open(&path)?;
        other.execute_batch("BEGIN; SELECT * FROM t;")?;

        let blocked = writer.checkpoint_everything();

        assert!(matches!(blocked, Err(StoreError::InUse)), "{blocked:?}");
        Ok(())
    }

    #[tokio::test]
    async fn a_migrating_connection_starts_durable() -> TestResult {
        let directory = tempfile::tempdir()?;
        let path = directory.path().join("meteor.sqlite3");

        let connection = open_writer(&path)?;

        let level: i64 = connection.pragma_query_value(None, "synchronous", |row| row.get(0))?;
        assert_eq!(level, FULL);
        Ok(())
    }
}
