//! The connections to the file: one to write on and a few to read on, opened
//! as they are needed, so that a short-lived notification process pays for
//! what it uses. Reads see the last commit and neither wait for writes nor
//! hold them up.
//!
//! Processes on the file take turns on an OS lock of their own before anything
//! SQLite makes them wait for: SQLite's wait gives up after a fixed time, and
//! some steps, like turning a new file into a WAL one, don't wait at all. This
//! one waits as long as it takes and ends with the process that holds it.
//!
//! It is held for one transaction or step on a blocking thread and never over
//! an `.await`, so it says nothing about who may write: that is the lease,
//! which outlives transactions and lapses for a suspended process, as a file
//! lock must not be held into a suspension on iOS. A process can only be
//! suspended holding it while it is in a transaction, where it holds SQLite's
//! lock as well. In the order they are taken, each one with the ones before it
//! held or not, and none waited for with a later one held:
//!
//! 1. the lease on the store, and the one on token refreshes;
//! 2. the store's lock on saving;
//! 3. [`Live::writer`], for this store's connection;
//! 4. the OS lock;
//! 5. SQLite's write lock.
//!
//! Taking a lease is a transaction, so it goes through 3 to 5 and lets go of
//! them before it waits for anything.
//!
//! A tool that doesn't know the OS lock still meets SQLite's lock, whose wait
//! ends in a `DatabaseBusy` after rusqlite's default time. Nothing of Meteor's
//! relies on that wait.

use crate::error::{Result, StoreError};
use rusqlite::{Connection, OpenFlags, Transaction, TransactionBehavior};
use std::{
    fs::{File, OpenOptions},
    io::ErrorKind,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::{
    runtime::Handle,
    sync::{Mutex as AsyncMutex, Semaphore},
    task,
};

/// The file next to the database that the OS lock is on. Nothing is ever in it.
pub const WRITE_LOCK_NAME: &str = "crypto-writers.lock";

const MAX_READERS: u32 = 4;
const WRITER_STATEMENT_CACHE: usize = 64;
const READER_STATEMENT_CACHE: usize = 32;

/// `FULL`, as Olm state exists nowhere else and reusing it is what breaks a
/// session: every commit is synced but those of [`Commit::Unsynced`]. Two
/// megabytes of cache, as with the SDK.
const WRITER_PRAGMAS: &str = "
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous = FULL;
    PRAGMA journal_size_limit = 10000000;
    PRAGMA cache_size = -1953;
";

#[derive(Debug)]
struct WriteLock(File);

/// Lets go when dropped. Lives on a blocking thread only.
struct HeldWriteLock<'lock>(&'lock File);

impl Drop for HeldWriteLock<'_> {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

impl WriteLock {
    fn open(database: &Path) -> Result<Self> {
        OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(database.with_file_name(WRITE_LOCK_NAME))
            .map(Self)
            .map_err(StoreError::WriteLock)
    }

    /// Blocks until no other process is in a transaction.
    fn hold(&self) -> Result<HeldWriteLock<'_>> {
        loop {
            match self.0.lock() {
                Ok(()) => return Ok(HeldWriteLock(&self.0)),
                Err(error) if error.kind() == ErrorKind::Interrupted => {}
                Err(error) => return Err(StoreError::WriteLock(error)),
            }
        }
    }
}

/// What a power cut may take back of a commit. Killing the process takes
/// back nothing of either.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Commit {
    /// The log is synced before the commit returns, and with it every commit
    /// before, as the sync is of the whole file.
    Synced,
    /// The commit is in the log and synced with the next [`Commit::Synced`]
    /// or the next checkpoint. Until then a power cut may take it back, along
    /// with every commit after it and none before it.
    Unsynced,
}

impl Commit {
    fn level(self) -> &'static str {
        match self {
            Self::Synced => "FULL",
            Self::Unsynced => "NORMAL",
        }
    }
}

/// `None` in the connection's place is a store that closed while this was
/// waiting for it, which is not to reach the file any more.
struct Writer {
    connection: Option<Connection>,
    lock: Arc<WriteLock>,
    /// The `synchronous` level the connection was last set to, which SQLite
    /// only lets change between transactions.
    commits: Commit,
}

/// Has the commits of `connection` be `commits` from the next transaction on.
/// The level only counts as set once SQLite took it, so a transaction never
/// starts at another level than its own.
fn set_commits(connection: &Connection, set: &mut Commit, commits: Commit) -> Result<()> {
    if *set != commits {
        connection.pragma_update(None, "synchronous", commits.level())?;
        *set = commits;
    }
    Ok(())
}

impl Writer {
    /// The last connection to a file to close moves the log into it under an
    /// exclusive lock, which a process opening the file at that moment would
    /// run into.
    fn close(&mut self) {
        if let Some(connection) = self.connection.take() {
            let held = self.lock.hold();
            let _ = set_commits(&connection, &mut self.commits, Commit::Synced);
            let _ = connection.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
            drop(connection);
            drop(held);
        }
    }
}

impl Drop for Writer {
    fn drop(&mut self) {
        let Some(connection) = self.connection.take() else {
            return;
        };
        let lock = self.lock.clone();
        let closing = move || {
            let held = lock.hold();
            drop(connection);
            drop(held);
        };
        match Handle::try_current() {
            Ok(runtime) => drop(runtime.spawn_blocking(closing)),
            Err(_) => closing(),
        }
    }
}

fn open_writer(path: &PathBuf) -> Result<Connection> {
    let connection = Connection::open(path)?;
    connection.set_prepared_statement_cache_capacity(WRITER_STATEMENT_CACHE);
    connection.execute_batch(WRITER_PRAGMAS)?;
    Ok(connection)
}

fn open_reader(path: &PathBuf) -> Result<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let connection = Connection::open_with_flags(path, flags)?;
    connection.set_prepared_statement_cache_capacity(READER_STATEMENT_CACHE);
    Ok(connection)
}

async fn finished<T>(work: task::JoinHandle<Result<T>>) -> Result<T> {
    match work.await {
        Ok(result) => result,
        Err(error) if error.is_panic() => Err(StoreError::Panicked),
        Err(_) => Err(StoreError::Closed),
    }
}

struct Readers {
    path: PathBuf,
    idle: Mutex<Vec<Connection>>,
    slots: Arc<Semaphore>,
}

impl Readers {
    fn idle(&self) -> MutexGuard<'_, Vec<Connection>> {
        self.idle.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn check_out(&self) -> Result<Connection> {
        let idle = self.idle().pop();
        idle.map_or_else(|| open_reader(&self.path), Ok)
    }
}

#[derive(Clone)]
struct Live {
    writer: Arc<AsyncMutex<Writer>>,
    readers: Arc<Readers>,
}

impl Live {
    fn new(path: PathBuf, writer: Writer) -> Self {
        Self {
            writer: Arc::new(AsyncMutex::new(writer)),
            readers: Arc::new(Readers {
                path,
                idle: Mutex::default(),
                slots: Arc::new(Semaphore::new(MAX_READERS as usize)),
            }),
        }
    }
}

pub(crate) struct Connections {
    path: PathBuf,
    live: Mutex<Option<Live>>,
    #[cfg(feature = "test-scope")]
    open_stores: Arc<meteor_net::testing::OpenStores>,
    #[cfg(any(test, feature = "test-scope"))]
    write_counts: Arc<crate::write_counts::WriteCounts>,
}

impl Connections {
    pub(crate) async fn open(path: PathBuf) -> Result<Self> {
        let live = Self::opened(path.clone()).await?;
        let connections = Self {
            path,
            live: Mutex::new(Some(live)),
            #[cfg(feature = "test-scope")]
            open_stores: meteor_net::testing::OpenStores::of_this_scope(),
            #[cfg(any(test, feature = "test-scope"))]
            write_counts: Arc::default(),
        };
        connections.note_opened();
        Ok(connections)
    }

    #[cfg(any(test, feature = "test-scope"))]
    pub(crate) fn write_cost(&self) -> crate::WriteCost {
        self.write_counts.so_far()
    }

    fn note_opened(&self) {
        #[cfg(feature = "test-scope")]
        self.open_stores.opened(&self.path);
    }

    async fn opened(path: PathBuf) -> Result<Live> {
        let opening = path.clone();
        let writer = finished(task::spawn_blocking(move || {
            let lock = Arc::new(WriteLock::open(&opening)?);
            let held = lock.hold()?;
            let connection = open_writer(&opening)?;
            drop(held);
            Ok(Writer {
                connection: Some(connection),
                lock,
                commits: Commit::Synced,
            })
        }))
        .await?;
        Ok(Live::new(path, writer))
    }

    fn live_slot(&self) -> MutexGuard<'_, Option<Live>> {
        self.live.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn live(&self) -> Result<Live> {
        self.live_slot().clone().ok_or(StoreError::Closed)
    }

    /// Runs `work` on one snapshot of the file.
    pub(crate) async fn read<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Connection) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let readers = self.live()?.readers;
        let slot = readers
            .slots
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| StoreError::Closed)?;
        finished(task::spawn_blocking(move || {
            let _slot = slot;
            let connection = readers.check_out()?;
            let value = work(&connection);
            readers.idle().push(connection);
            value
        }))
        .await
    }

    /// Runs `work` in a transaction that holds SQLite's write lock from its
    /// first statement to its commit, which no process gets past.
    pub(crate) async fn write<T: Send + 'static>(
        &self,
        commits: Commit,
        work: impl FnOnce(&Transaction<'_>) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let mut writer = self.live()?.writer.lock_owned().await;
        #[cfg(any(test, feature = "test-scope"))]
        let counts = self.write_counts.clone();
        finished(task::spawn_blocking(move || {
            let Writer {
                connection,
                lock,
                commits: set,
            } = &mut *writer;
            let connection = connection.as_mut().ok_or(StoreError::Closed)?;
            let _held = lock.hold()?;
            set_commits(connection, set, commits)?;
            let transaction =
                connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
            #[cfg(any(test, feature = "test-scope"))]
            let changes_before = transaction.total_changes();
            let value = work(&transaction)?;
            #[cfg(any(test, feature = "test-scope"))]
            let committing = crate::write_counts::Committing::of(&transaction, changes_before)?;
            transaction.commit()?;
            #[cfg(any(test, feature = "test-scope"))]
            counts.committed(commits, committing);
            Ok(value)
        }))
        .await
    }

    /// Runs `work` outside of a transaction, for what can't run in one.
    pub(crate) async fn on_writer<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Connection) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let mut writer = self.live()?.writer.lock_owned().await;
        finished(task::spawn_blocking(move || {
            let Writer {
                connection,
                lock,
                commits: set,
            } = &mut *writer;
            let connection = connection.as_ref().ok_or(StoreError::Closed)?;
            let _held = lock.hold()?;
            set_commits(connection, set, Commit::Synced)?;
            work(connection)
        }))
        .await
    }

    /// Waits for what is under way and lets go of the file, its log moved into
    /// it, until [`Self::reopen`]. A connection left to end by itself writes
    /// the log back some time later, whatever has become of the file by then.
    pub(crate) async fn close(&self) {
        let Some(live) = self.live_slot().take() else {
            return;
        };
        if let Ok(all_slots) = live.readers.slots.acquire_many(MAX_READERS).await {
            live.readers.slots.close();
            drop(all_slots);
        }
        let mut writer = live.writer.lock_owned().await;
        let ending = task::spawn_blocking(move || {
            live.readers.idle().clear();
            writer.close();
        });
        let _ = ending.await;
        #[cfg(feature = "test-scope")]
        self.open_stores.closed(&self.path);
    }

    pub(crate) async fn reopen(&self) -> Result<()> {
        if self.live_slot().is_some() {
            return Ok(());
        }
        let live = Self::opened(self.path.clone()).await?;
        let mut slot = self.live_slot();
        if slot.is_none() {
            *slot = Some(live);
            drop(slot);
            self.note_opened();
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::{Connections, WriteLock};
    use std::{error::Error, path::Path, sync::Arc, thread, time::Duration};
    use tempfile::tempdir;
    use tokio::time::sleep;

    type TestResult = Result<(), Box<dyn Error>>;

    /// Nothing ends a wait for the lock but letting go of it, so this is only
    /// how long a wait that wrongly isn't one gets to show.
    const TIME_TO_GET_THROUGH: Duration = Duration::from_millis(100);

    fn database(dir: &Path) -> std::path::PathBuf {
        dir.join("database")
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_step_outside_of_a_transaction_waits_for_its_turn() -> TestResult {
        let dir = tempdir()?;
        let connections = Arc::new(Connections::open(database(dir.path())).await?);
        let other_process = WriteLock::open(&database(dir.path()))?;
        let held = other_process.hold()?;

        let step = tokio::spawn({
            let connections = connections.clone();
            async move { connections.on_writer(|_| Ok(())).await }
        });
        sleep(TIME_TO_GET_THROUGH).await;
        assert!(!step.is_finished());
        drop(held);

        step.await??;
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn closing_waits_for_its_turn() -> TestResult {
        let dir = tempdir()?;
        let connections = Arc::new(Connections::open(database(dir.path())).await?);
        let other_process = WriteLock::open(&database(dir.path()))?;
        let held = other_process.hold()?;

        let closing = tokio::spawn({
            let connections = connections.clone();
            async move { connections.close().await }
        });
        sleep(TIME_TO_GET_THROUGH).await;
        assert!(!closing.is_finished());
        drop(held);

        closing.await?;
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_store_left_to_end_by_itself_waits_for_its_turn() -> TestResult {
        let dir = tempdir()?;
        let connections = Connections::open(database(dir.path())).await?;
        let other_process = WriteLock::open(&database(dir.path()))?;
        let held = other_process.hold()?;

        let ending = thread::spawn(move || drop(connections));
        sleep(TIME_TO_GET_THROUGH).await;
        assert!(!ending.is_finished());
        drop(held);

        assert!(ending.join().is_ok());
        Ok(())
    }
}
