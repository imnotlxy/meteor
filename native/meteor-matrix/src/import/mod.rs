//! One-way import of the data directory the SDK-based builds left behind.
//!
//! An account keeps its session file and its crypto store as they are, which
//! is what keeps it signed in and verified: the crypto store is the same store
//! under the same name, and [`crate::crypto::CryptoDriver`] upgrades it in
//! place. Nothing here opens it. What moves is the rest: the state store, the
//! event cache and what the send queue kept in the media store become
//! `native/meteor.sqlite3`.
//!
//! The new database is written under a temporary name, and it is renamed into
//! place only when it is whole, so a crash leaves either the old stores alone
//! or the finished database. The old stores go only after that, the state
//! store last: while it exists an import is either due or has its clean-up
//! left to do, and the mark in the new database tells which. Each step can be
//! repeated, so whatever a crash cuts short the next start does over.
//!
//! The old stores are read through plain read-only SQL rather than the SDK's
//! store traits, which can't list what they hold and would upgrade the stores
//! they open: one that can't be read stays as it was for the next attempt,
//! and so does one of a schema version no SDK-based build wrote.
//!
//! The rooms connection goes on where the SDK's left off: it has the same
//! name, and its position comes over, by way of a file next to the old stores
//! as upgrading the crypto store drops it. A server that won't go on with it starts
//! the connection over like any other time. Either way responses can leave
//! gaps behind the imported history, as the list asks for one event a room. The
//! chunks of the import are numbered below zero, which tells those gaps from
//! the ones it brought along: timelines read on across them, so that what was
//! there before the upgrade stays there, and [`crate::timelines::Timelines`]
//! closes them
//! it in the background. Where the SDK's read marker is out of reach of the
//! imported events, its counts stay the room's baseline until the marker
//! moves or the events get connected to it, see [`crate::rooms::unread`].
//!
//! This module goes away, with [`MetaKey::LegacyImported`] and the seams it
//! has in `send` and `media`, once no SDK-based build has to be upgraded.

mod account;
mod legacy;
mod queue;
mod rooms;
mod sdk_types;
mod timeline;

#[cfg(all(test, unix))]
mod crash_tests;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod upgrade_tests;

use crate::accounts::layout::{AccountDir, write_atomically};
use crate::crypto::pause;
use crate::rooms::RoomRules;
use crate::uninterrupted::AccountLease;
use legacy::Legacy;
pub use legacy::LegacyError;
use meteor_faults::crash_point;
use meteor_store::{MetaKey, Store, StoreError, SyncConnection, remove_database};
use ruma::UserId;
use std::{
    fs::{File, OpenOptions, TryLockError},
    io,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
use thiserror::Error;
use tokio::task::JoinError;

const STATE_STORE: &str = "matrix-sdk-state.sqlite3";
const EVENT_CACHE_STORE: &str = "matrix-sdk-event-cache.sqlite3";
const MEDIA_STORE: &str = "matrix-sdk-media.sqlite3";
const CRYPTO_STORE: &str = "matrix-sdk-crypto.sqlite3";
const TEMPORARY_SUFFIX: &str = ".importing";
const POSITION_FILE: &str = "meteor-room-list-position";
pub(crate) const MIGRATION_LOCK: &str = "migration.lock";

/// Why an import did not finish. The old stores are all still there, and the
/// next start of the account tries again.
#[derive(Debug, Error)]
pub enum ImportError {
    #[error("the new store failed: {0}")]
    Store(#[from] StoreError),
    #[error("an old store could not be read: {0}")]
    Legacy(#[from] LegacyError),
    #[error("{0}")]
    Io(#[from] io::Error),
    #[error("the runtime is shutting down")]
    ShuttingDown(#[from] JoinError),
}

/// Whether the old stores are still around, finished with or not. Whoever
/// opens the account's database without holding the account's `.lock`, the
/// notification extension above all, has to leave it alone while this says
/// so: the database at that path is not there yet, or is about to be replaced.
///
/// The crypto store is different: a process beside the app needs it for keys
/// and for the refresh lock. While this says so, it may only be opened under
/// [`take_migration_turn`], after [`keep_what_upgrading_drops`].
pub fn is_pending(dir: &AccountDir) -> io::Result<bool> {
    dir.store().join(STATE_STORE).try_exists()
}

/// A lock of its own and not the account's `.lock`, which the app keeps for as
/// long as it runs and a process beside it would never see released. The app
/// has this one from before it first opens the crypto store until the import
/// ended, and a process beside it for as long as opening the store takes, as
/// the upgrade that does must not run twice at once. Dropping the file lets go.
///
/// `None` if no import is due any more, so that the store is safe to open
/// without it. Blocks until the lock is free, which only the kernel can tell:
/// it hears of a release, and of the death of whoever held the lock.
pub async fn take_migration_turn(dir: &AccountDir) -> Result<Option<File>, ImportError> {
    if !is_pending(dir)? {
        return Ok(None);
    }
    let path = dir.path().join(MIGRATION_LOCK);
    let tried = tokio::task::spawn_blocking(move || -> io::Result<(File, bool)> {
        let lock = File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(path)?;
        match lock.try_lock() {
            Ok(()) => Ok((lock, true)),
            Err(TryLockError::WouldBlock) => Ok((lock, false)),
            Err(TryLockError::Error(error)) => Err(error),
        }
    });
    let (lock, taken) = tried.await.map_err(io::Error::other)??;
    let lock = match taken {
        true => lock,
        false => {
            pause::at("import.turn.taken").await;
            let waiting = tokio::task::spawn_blocking(move || lock.lock().map(|()| lock));
            waiting.await.map_err(io::Error::other)??
        }
    };
    Ok(is_pending(dir)?.then_some(lock))
}

/// To be called before anything opens the crypto store, which upgrading takes
/// two things from: no one could tell afterwards what it had been, so stores
/// no SDK-based build left behind are refused here, and the upgrade drops the
/// position of the rooms connection, so that moves out of it.
pub async fn check_old_stores(
    lease: &AccountLease,
    dir: &AccountDir,
    user_id: &UserId,
) -> Result<(), ImportError> {
    if !is_pending(dir)? {
        return Ok(());
    }
    let (dir, user_id) = (dir.clone(), user_id.to_owned());
    lease
        .run(async move { keep_what_upgrading_drops(&dir, &user_id).await })
        .await?
}

/// [`check_old_stores`] for a process beside the app, which has no lease of
/// the account and does this under [`take_migration_turn`].
pub async fn keep_what_upgrading_drops(
    dir: &AccountDir,
    user_id: &UserId,
) -> Result<(), ImportError> {
    let stores = dir.store();
    let user_id = user_id.to_owned();
    let checked = tokio::task::spawn_blocking(move || -> Result<(), ImportError> {
        let position = Legacy::open(&stores)?.stored_room_list_position(&user_id)?;
        if let Some(position) = position {
            write_atomically(&stores.join(POSITION_FILE), position.as_bytes())?;
        }
        crash_point!("import.position.after");
        Ok(())
    });
    checked.await.map_err(io::Error::other)?
}

/// What [`check_old_stores`] kept, which a start cut short may have done long
/// before the crypto store lost it.
fn kept_position(stores: &Path) -> io::Result<Option<String>> {
    match std::fs::read(stores.join(POSITION_FILE)) {
        Ok(position) => Ok(String::from_utf8(position).ok()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// Brings the account's old stores over into `database`, if it has any, under
/// the account's `lease`.
pub async fn import_account(
    lease: &AccountLease,
    dir: &AccountDir,
    database: &Path,
    user_id: &UserId,
    rules: &Arc<RoomRules>,
) -> Result<(), ImportError> {
    if !is_pending(dir)? {
        return Ok(());
    }
    let (dir, database) = (dir.clone(), database.to_owned());
    let (user_id, rules) = (user_id.to_owned(), rules.clone());
    lease
        .run(async move {
            if !is_pending(&dir)? {
                return Ok(());
            }
            import_stores(&dir, &database, &user_id, &rules).await
        })
        .await?
}

async fn import_stores(
    dir: &AccountDir,
    database: &Path,
    user_id: &UserId,
    rules: &Arc<RoomRules>,
) -> Result<(), ImportError> {
    crash_point!("import.begin");
    if !is_imported(database).await? {
        let staged = staging_path(database);
        remove_database(&staged)?;
        write_database(dir, &staged, user_id, rules).await?;
        move_into_place(&staged, database).await?;
    }
    remove_old_stores(&dir.store()).await?;
    Ok(())
}

fn staging_path(database: &Path) -> PathBuf {
    let mut name = database.as_os_str().to_owned();
    name.push(TEMPORARY_SUFFIX);
    PathBuf::from(name)
}

async fn is_imported(database: &Path) -> Result<bool, ImportError> {
    let database = database.to_owned();
    let marked = tokio::task::spawn_blocking(move || legacy::has_import_mark(&database));
    Ok(marked.await.map_err(io::Error::other)??)
}

async fn write_database(
    dir: &AccountDir,
    staged: &Path,
    user_id: &UserId,
    rules: &Arc<RoomRules>,
) -> Result<(), ImportError> {
    if let Some(parent) = staged.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let old_stores = dir.store();
    let legacy = LegacyHandle::open(old_stores).await?;
    let store = Store::open(staged).await?;
    let written = write_everything(dir, &legacy, &store, user_id, rules).await;
    if let Err(error) = written {
        if let Err(close_error) = store.close().await {
            eprintln!("meteor: closing a broken-off import failed: {close_error}");
        }
        return Err(error);
    }
    store.finalize().await?;
    crash_point!("import.finalize.after");
    Ok(())
}

async fn write_everything(
    dir: &AccountDir,
    legacy: &LegacyHandle,
    store: &Store,
    user_id: &UserId,
    rules: &Arc<RoomRules>,
) -> Result<(), ImportError> {
    account::import_account_data(legacy, store).await?;
    crash_point!("import.account_data.after");
    let rooms = rooms::import_rooms(legacy, store).await?;
    crash_point!("import.rooms.after");
    account::import_small_values(dir, legacy, store).await?;
    crash_point!("import.values.after");
    queue::import_send_queue(dir, legacy, store, &rooms).await?;
    crash_point!("import.queue.after");
    rooms::refresh_imported(store, rooms, user_id, rules).await?;
    crash_point!("import.refresh.after");
    let state_is_whole = legacy.read(|legacy| Ok(legacy.state_is_whole())).await?;
    let position = match state_is_whole {
        true => kept_position(&dir.store())?,
        false => None,
    };
    store
        .write_durable(move |tx| {
            if let Some(position) = &position {
                tx.set_sync_pos(SyncConnection::Rooms, position)?;
            }
            tx.set_meta(MetaKey::LegacyImported, b"1")
        })
        .await?;
    crash_point!("import.marked.after");
    Ok(())
}

/// The rename is what makes the import count, so it comes after everything it
/// stands for is on disk, and is on disk itself before the old stores go.
async fn move_into_place(staged: &Path, database: &Path) -> Result<(), ImportError> {
    let (staged, database) = (staged.to_owned(), database.to_owned());
    let moved = tokio::task::spawn_blocking(move || -> io::Result<()> {
        // Windows refuses to flush a handle opened only for reading.
        OpenOptions::new().write(true).open(&staged)?.sync_all()?;
        remove_database(&database)?;
        crash_point!("import.rename.before");
        std::fs::rename(&staged, &database)?;
        crash_point!("import.rename.after");
        sync_parent(&database)
    });
    Ok(moved.await.map_err(io::Error::other)??)
}

#[cfg(unix)]
fn sync_parent(path: &Path) -> io::Result<()> {
    match path.parent() {
        Some(parent) => File::open(parent)?.sync_all(),
        None => Ok(()),
    }
}

/// Windows has no way to sync a directory, and renames durably by itself.
#[cfg(not(unix))]
fn sync_parent(_path: &Path) -> io::Result<()> {
    Ok(())
}

async fn remove_old_stores(stores: &Path) -> Result<(), ImportError> {
    let stores = stores.to_owned();
    let removed = tokio::task::spawn_blocking(move || -> io::Result<()> {
        remove_database(&stores.join(EVENT_CACHE_STORE))?;
        crash_point!("import.cleanup.cache.after");
        remove_database(&stores.join(MEDIA_STORE))?;
        crash_point!("import.cleanup.media.after");
        remove_database(&stores.join(POSITION_FILE))?;
        remove_database(&stores.join(STATE_STORE))?;
        crash_point!("import.cleanup.state.after");
        Ok(())
    });
    Ok(removed.await.map_err(io::Error::other)??)
}

/// The old stores, used off the runtime's threads.
struct LegacyHandle(Arc<Mutex<Legacy>>);

impl LegacyHandle {
    async fn open(stores: PathBuf) -> Result<Self, ImportError> {
        let opened = tokio::task::spawn_blocking(move || Legacy::open(&stores));
        let legacy = opened.await.map_err(io::Error::other)??;
        Ok(Self(Arc::new(Mutex::new(legacy))))
    }

    async fn read<T: Send + 'static>(
        &self,
        read: impl FnOnce(&Legacy) -> Result<T, LegacyError> + Send + 'static,
    ) -> Result<T, ImportError> {
        let legacy = self.0.clone();
        let result = tokio::task::spawn_blocking(move || {
            let legacy = legacy.lock().unwrap_or_else(|poison| poison.into_inner());
            read(&legacy)
        });
        Ok(result.await.map_err(io::Error::other)??)
    }
}
