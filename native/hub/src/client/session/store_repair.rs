//! Tells which of an account's SDK stores is damaged and rebuilds the ones
//! the homeserver can fill again.
//!
//! Each store is a database file of its own, and the SDK ties none of them to
//! another: the device identity lives in the crypto store alone, and the state
//! store does not record the session. So a damaged state, event cache or media
//! store can go while the session and the crypto store stay. The one thing
//! that does tie them is the sync position, see `start_sync_service`. Lost with
//! such a store is what was never on the server: composer drafts and messages still waiting
//! in the send queue, which the state store holds.
//!
//! The crypto store is never touched here: its keys may exist nowhere else.

use super::{layout, layout::AccountDir, validity::is_corrupt};
use matrix_sdk::{
    STATE_STORE_DATABASE_NAME, SqliteCryptoStore, SqliteEventCacheStore, SqliteMediaStore,
    SqliteStateStore, SqliteStoreConfig,
};
use std::{error::Error, io, path::Path};

/// SQLite keeps these next to a database while it is in use.
const DATABASE_FILE_SUFFIXES: [&str; 4] = ["", "-wal", "-shm", "-journal"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::client) enum SdkStore {
    State,
    EventCache,
    Media,
    Crypto,
}

impl SdkStore {
    pub(in crate::client) const ALL: [Self; 4] =
        [Self::State, Self::EventCache, Self::Media, Self::Crypto];

    /// The SDK only exports the state store's name; a test keeps the others
    /// in step with what it creates.
    pub(in crate::client) fn database_name(self) -> &'static str {
        match self {
            Self::State => STATE_STORE_DATABASE_NAME,
            Self::EventCache => "matrix-sdk-event-cache.sqlite3",
            Self::Media => "matrix-sdk-media.sqlite3",
            Self::Crypto => "matrix-sdk-crypto.sqlite3",
        }
    }

    fn can_be_rebuilt(self) -> bool {
        self != Self::Crypto
    }

    /// Building a client opens all stores at once and its error does not say
    /// which one failed, so each is opened on its own the same way.
    async fn fails_to_open_as_corrupt(self, data_path: &Path) -> bool {
        let config = SqliteStoreConfig::new(data_path);
        match self {
            Self::State => corrupt(SqliteStateStore::open_with_config(&config).await),
            Self::EventCache => corrupt(SqliteEventCacheStore::open_with_config(&config).await),
            Self::Media => corrupt(SqliteMediaStore::open_with_config(&config).await),
            Self::Crypto => corrupt(SqliteCryptoStore::open_with_config(&config).await),
        }
    }
}

fn corrupt<T, E: Error + 'static>(opened: Result<T, E>) -> bool {
    opened.is_err_and(|error| is_corrupt(&error))
}

/// Removes the damaged stores of `account`, which the next client creates
/// anew, and returns whether that happened. Nothing is removed when no damage
/// shows, or when the crypto store is damaged too: such an account has to sign
/// in again, and whatever is left of it stays for the user to decide on.
/// `named` is a store an error already blamed, whose damage can lie deeper
/// than opening it reaches.
///
/// The caller closed its client. A notification process using the account
/// finishes first, as under a removal of the whole account.
pub(in crate::client) async fn rebuild_damaged_stores(
    account: &AccountDir,
    named: Option<SdkStore>,
) -> io::Result<bool> {
    let data_path = account.store();
    let mut damaged = Vec::new();
    for store in SdkStore::ALL {
        if named == Some(store) || store.fails_to_open_as_corrupt(&data_path).await {
            damaged.push(store);
        }
    }
    if damaged.is_empty() || !damaged.iter().copied().all(SdkStore::can_be_rebuilt) {
        return Ok(false);
    }
    let account = account.clone();
    tokio::task::spawn_blocking(move || {
        let _layout = account.app_dir().map(layout::take_layout).transpose()?;
        for store in damaged {
            eprintln!("meteor: rebuilding the damaged store {store:?}");
            remove_database(&account.store(), store)?;
        }
        Ok(true)
    })
    .await
    .map_err(io::Error::other)?
}

fn remove_database(data_path: &Path, store: SdkStore) -> io::Result<()> {
    for suffix in DATABASE_FILE_SUFFIXES {
        let file = data_path.join(format!("{}{suffix}", store.database_name()));
        match std::fs::remove_file(file) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error),
            _ => {}
        }
    }
    Ok(())
}
