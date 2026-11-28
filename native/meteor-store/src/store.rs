//! The store handle and its single writer thread.

use crate::{
    DurableTx, ReadStore, ReadTx, ReplayableTx, StoreError,
    connection::open_writer,
    migrations::{MIGRATIONS, migrate},
    writer::{Ending, Message, Writer},
};
use rusqlite::Connection;
use std::{
    ffi::OsString,
    fs, io,
    panic::{AssertUnwindSafe, catch_unwind},
    path::{Path, PathBuf},
    sync::mpsc,
    thread,
};
use tokio::sync::oneshot;

/// SQLite keeps these next to a database while it is in use.
const DATABASE_FILE_SUFFIXES: [&str; 4] = ["", "-wal", "-shm", "-journal"];

/// An open database: the writer thread and a pool of readers. Clones share
/// both.
#[derive(Clone)]
pub struct Store {
    jobs: mpsc::Sender<Message>,
    reader: ReadStore,
    #[cfg(feature = "test-scope")]
    open_stores: (std::sync::Arc<meteor_net::testing::OpenStores>, PathBuf),
}

impl Store {
    /// Opens the database at `path`, creating it and its directory if needed,
    /// and migrates it. Migrating can take a while, so it happens on the
    /// writer thread rather than in the caller's task.
    pub async fn open(path: impl Into<PathBuf>) -> Result<Self, StoreError> {
        let path = path.into();
        let (jobs, inbox) = mpsc::channel();
        let (opened, open_result) = oneshot::channel();
        let writer_path = path.clone();
        #[cfg(feature = "test-scope")]
        let opener_scope = meteor_net::testing::scope::current();
        #[cfg(feature = "test-scope")]
        let writer_scope = opener_scope.clone();
        thread::Builder::new()
            .name("meteor-store-writer".to_owned())
            .spawn(move || {
                #[cfg(feature = "test-scope")]
                meteor_net::testing::scope::enter(&writer_scope);
                match open_migrated(&writer_path) {
                    Ok(connection) => {
                        let _ = opened.send(Ok(()));
                        Writer::new(connection, writer_path).serve(inbox);
                    }
                    Err(error) => {
                        let _ = opened.send(Err(error));
                    }
                }
            })?;
        open_result.await.map_err(|_| StoreError::Panicked)??;
        #[cfg(feature = "test-scope")]
        let open_stores = {
            let open_stores = opener_scope.part::<meteor_net::testing::OpenStores>();
            open_stores.opened(&path);
            (open_stores, path.clone())
        };
        Ok(Self {
            jobs,
            reader: ReadStore::over_migrated(path),
            #[cfg(feature = "test-scope")]
            open_stores,
        })
    }

    /// Runs `work` after the writes already queued, for data the homeserver
    /// can give again. It commits if `work` returns `Ok`, and rolls back on
    /// `Err` or a panic. The commit survives the process dying, but a power cut
    /// can take it back; see [`ReplayableTx`].
    ///
    /// Once queued, `work` runs even if this future is dropped.
    pub async fn write_replayable<T: Send + 'static>(
        &self,
        work: impl FnOnce(&mut ReplayableTx<'_>) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        self.submit(move |writer| writer.replayable(work)).await
    }

    /// Like [`Self::write_replayable`], for what exists nowhere else: when this
    /// returns `Ok`, the commit is on disk. See [`DurableTx`].
    pub async fn write_durable<T: Send + 'static>(
        &self,
        work: impl FnOnce(&mut DurableTx<'_>) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        self.submit(move |writer| writer.durable(work)).await
    }

    async fn submit<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Writer) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        let (result, outcome) = oneshot::channel();
        let job = Box::new(move |writer: &Writer| {
            let ran = catch_unwind(AssertUnwindSafe(|| work(writer)));
            let _ = result.send(ran.unwrap_or(Err(StoreError::Panicked)));
        });
        self.jobs
            .send(Message::Job(job))
            .map_err(|_| StoreError::Closed)?;
        outcome.await.map_err(|_| StoreError::Closed)?
    }

    /// See [`ReadStore::read`].
    pub async fn read<T: Send + 'static>(
        &self,
        work: impl FnOnce(&ReadTx<'_>) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        self.reader.read(work).await
    }

    /// A handle for tasks that only ever read.
    pub fn reader(&self) -> ReadStore {
        self.reader.clone()
    }

    /// Finishes the reads running and the writes queued, then closes this
    /// store's connections. Other connections to the database, such as a
    /// notification process, go on working, so the WAL may stay; to move the
    /// file, use [`Self::finalize`]. Any further use of a clone fails with
    /// [`StoreError::Closed`].
    pub async fn close(&self) -> Result<(), StoreError> {
        self.end(Ending::Close).await
    }

    /// Closes like [`Self::close`] and makes sure the main file alone holds
    /// the whole database, so it can be moved. Moving it is only safe after
    /// `Ok`. With another connection open this fails at once with
    /// [`StoreError::InUse`]: the store is closed all the same, nothing is
    /// lost, and the next open finds everything at this path.
    pub async fn finalize(&self) -> Result<(), StoreError> {
        self.end(Ending::Finalize).await
    }

    async fn end(&self, ending: Ending) -> Result<(), StoreError> {
        self.reader.close().await;
        let (ended, done) = oneshot::channel();
        self.jobs
            .send(Message::End(ending, ended))
            .map_err(|_| StoreError::Closed)?;
        let ended = done.await.map_err(|_| StoreError::Closed)?;
        #[cfg(feature = "test-scope")]
        self.open_stores.0.closed(&self.open_stores.1);
        ended
    }
}

fn open_migrated(path: &Path) -> Result<Connection, StoreError> {
    if let Some(directory) = path.parent() {
        fs::create_dir_all(directory)?;
    }
    let mut connection = open_writer(path)?;
    migrate(&mut connection, MIGRATIONS)?;
    Ok(connection)
}

pub(crate) fn side_file(path: &Path, suffix: &str) -> PathBuf {
    let mut file = OsString::from(path);
    file.push(suffix);
    file.into()
}

/// Deletes the database at `path` with its side files, for a damaged database
/// the homeserver can fill again. No store may be open on it. Lost with it is
/// what was never on the server: drafts and unsent messages.
pub fn remove_database(path: &Path) -> io::Result<()> {
    for suffix in DATABASE_FILE_SUFFIXES {
        match fs::remove_file(side_file(path, suffix)) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error),
            _ => {}
        }
    }
    Ok(())
}
