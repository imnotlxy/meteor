//! The read side: a small pool of read-only WAL connections.

use crate::{
    ReadTx, StoreError,
    connection::{open_reader, schema_version},
    migrations::current_version,
    tx::run_read,
};
use rusqlite::Connection;
use std::{
    fs, io,
    path::PathBuf,
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::{sync::Semaphore, task};

const MAX_READERS: u32 = 4;

/// Runs reads on a pool of connections, opened as they are needed, so an
/// account that mostly reads from memory and a short-lived notification
/// process pay for what they use. Clones share the pool.
#[derive(Clone)]
pub struct ReadStore {
    pool: Arc<Pool>,
}

struct Pool {
    path: PathBuf,
    idle: Mutex<Vec<Connection>>,
    slots: Arc<Semaphore>,
}

impl ReadStore {
    /// Opens the database at `path` for reading only, for a process that must
    /// not change it. Fails with [`StoreError::Missing`] if there is none yet,
    /// and with [`StoreError::OlderSchema`] if the app hasn't migrated it yet.
    pub async fn open(path: impl Into<PathBuf>) -> Result<Self, StoreError> {
        let store = Self::over_migrated(path.into());
        let path = store.pool.path.clone();
        let found = task::spawn_blocking(move || {
            fs::metadata(&path).map_err(|error| match error.kind() {
                io::ErrorKind::NotFound => StoreError::Missing,
                _ => StoreError::Io(error),
            })?;
            schema_version(&open_reader(&path)?)
        })
        .await
        .map_err(|_| StoreError::Panicked)??;
        let supported = current_version();
        if found < supported {
            return Err(StoreError::OlderSchema { found, supported });
        }
        if found > supported {
            return Err(StoreError::NewerSchema { found, supported });
        }
        Ok(store)
    }

    pub(crate) fn over_migrated(path: PathBuf) -> Self {
        Self {
            pool: Arc::new(Pool {
                path,
                idle: Mutex::new(Vec::new()),
                slots: Arc::new(Semaphore::new(MAX_READERS as usize)),
            }),
        }
    }

    /// Runs `work` on one snapshot of the database, which holds every commit
    /// that finished before the read began. Writes neither wait for it nor
    /// show up in it.
    pub async fn read<T: Send + 'static>(
        &self,
        work: impl FnOnce(&ReadTx<'_>) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        let slot = Arc::clone(&self.pool.slots)
            .acquire_owned()
            .await
            .map_err(|_| StoreError::Closed)?;
        let pool = Arc::clone(&self.pool);
        let reading = task::spawn_blocking(move || {
            let _slot = slot;
            let connection = pool.check_out()?;
            let value = run_read(&connection, work);
            pool.check_in(connection);
            value
        });
        match reading.await {
            Ok(value) => value,
            Err(error) if error.is_panic() => Err(StoreError::Panicked),
            Err(_) => Err(StoreError::Closed),
        }
    }

    /// Waits for running reads, refuses new ones and closes the connections.
    pub(crate) async fn close(&self) {
        if let Ok(all_slots) = self.pool.slots.acquire_many(MAX_READERS).await {
            self.pool.slots.close();
            drop(all_slots);
        }
        self.pool.idle().clear();
    }
}

impl Pool {
    fn idle(&self) -> MutexGuard<'_, Vec<Connection>> {
        self.idle.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn check_out(&self) -> Result<Connection, StoreError> {
        let idle = self.idle().pop();
        idle.map_or_else(|| open_reader(&self.path), Ok)
    }

    fn check_in(&self, connection: Connection) {
        self.idle().push(connection);
    }
}
