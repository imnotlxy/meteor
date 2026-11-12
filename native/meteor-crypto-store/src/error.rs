//! Why the crypto store failed.

use matrix_sdk_crypto::store::CryptoStoreError;
use std::{error::Error, fmt, sync::Arc};

/// The lease could not be read, so whether this process may still write is
/// unknown. Shared, as every later write of the turn reports the same thing.
#[derive(Clone, Debug)]
pub struct LeaseFault(Arc<rusqlite::Error>);

impl From<rusqlite::Error> for LeaseFault {
    fn from(error: rusqlite::Error) -> Self {
        Self(Arc::new(error))
    }
}

impl fmt::Display for LeaseFault {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "the crypto lease could not be read: {}", self.0)
    }
}

/// By hand: `Arc`'s own impl would hide the SQLite error from a downcast.
impl Error for LeaseFault {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        Some(&*self.0)
    }
}

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error("the crypto store's folder could not be created: {0}")]
    CreateDir(#[source] std::io::Error),
    #[error("the crypto store's write lock failed: {0}")]
    WriteLock(#[source] std::io::Error),
    /// Not transparent: damage is told by finding this error in the chain of
    /// sources, and a transparent one would hide itself from it.
    #[error("the crypto store's database failed: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Encode(#[from] rmp_serde::encode::Error),
    #[error(transparent)]
    Decode(#[from] rmp_serde::decode::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("the crypto store has no version")]
    MissingVersion,
    #[error("the crypto store's version is not one")]
    InvalidVersion,
    #[error("an object failed to be unpickled")]
    Unpickle,
    #[error("nothing of Olm can be loaded before the account is")]
    AccountUnset,
    #[error("the crypto store is closed")]
    Closed,
    #[error("work on the crypto store panicked")]
    Panicked,
    /// Another process has the lease this one wrote under, so nothing of the
    /// transaction was saved.
    #[error("the crypto store's lease went to another process")]
    LeaseLost,
    /// The process never took the lease, or let go of the store, so nothing
    /// of the transaction was saved.
    #[error("the crypto store was written to without its lease")]
    LeaseNotTaken,
    /// Nothing of the transaction was saved, and nothing else is until a new
    /// turn starts.
    #[error("{0}")]
    LeaseUnverified(#[from] LeaseFault),
    /// A write of the sync that a [`crate::HeldSave`] holds the saves of
    /// failed, so the commit saves none of them.
    #[error("a write of the sync failed before its commit")]
    SyncSaveFailed,
    /// A file the SDK encrypted with a passphrase, which Meteor never gave it.
    /// It was left as it is.
    #[error("the crypto store is encrypted, which is not supported")]
    UnsupportedEncryptedStore,
}

impl From<StoreError> for CryptoStoreError {
    fn from(error: StoreError) -> Self {
        Self::backend(error)
    }
}

pub(crate) type Result<T, E = StoreError> = std::result::Result<T, E>;
