//! The store's typed failures.

use rusqlite::ErrorCode;
use std::io;

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    /// The database file is damaged for good; see [`crate::remove_database`].
    #[error("the database is corrupt: {0}")]
    Corrupt(#[source] rusqlite::Error),
    /// One stored value doesn't read back as its type. The database itself is
    /// sound, so this is no reason to give up the rest of it.
    #[error("a stored value does not decode: {0}")]
    Decode(#[source] rusqlite::Error),
    /// A write broke a constraint, such as a second request at the same place
    /// of a room's queue. The transaction rolls back unless the closure
    /// recovers from it.
    #[error("a write broke a constraint: {0}")]
    Constraint(#[source] rusqlite::Error),
    /// Any other SQLite failure, such as a full disk, which may pass.
    #[error("SQLite failed: {0}")]
    Sqlite(#[source] rusqlite::Error),
    #[error("the database file can't be reached: {0}")]
    Io(#[from] io::Error),
    /// A read-only open found no database.
    #[error("the database does not exist")]
    Missing,
    /// A read-only open found a database this build would have to migrate,
    /// which only the process that writes it may do.
    #[error("the database has schema {found}, this build reads {supported}")]
    OlderSchema { found: u32, supported: u32 },
    /// A build from before the first release wrote this database, in a
    /// schema no build upgrades from. What it holds goes like that of a
    /// damaged database, see [`crate::remove_database`].
    #[error("the database has schema {found} of a build from before the first release")]
    PrereleaseSchema { found: u32 },
    /// A newer build wrote this database.
    #[error("the database has schema {found}, this build knows up to {supported}")]
    NewerSchema { found: u32, supported: u32 },
    /// Another connection has the database open, so it can't be declared
    /// complete in its main file.
    #[error("another connection has the database open")]
    InUse,
    #[error("the store is closed")]
    Closed,
    /// The caller's closure panicked. Its transaction was rolled back.
    #[error("work on the store panicked")]
    Panicked,
}

impl StoreError {
    /// For a value only its owner knows how to read.
    pub fn undecodable(error: impl std::error::Error + Send + Sync + 'static) -> Self {
        Self::Decode(rusqlite::Error::ToSqlConversionFailure(Box::new(error)))
    }

    /// Corruption is permanent, while a busy or full database may recover.
    pub fn is_corrupt(&self) -> bool {
        matches!(self, Self::Corrupt(_))
    }

    /// Whether the database is of no use and has to start over: damaged, or
    /// of a schema no build upgrades from.
    pub fn needs_rebuild(&self) -> bool {
        matches!(self, Self::Corrupt(_) | Self::PrereleaseSchema { .. })
    }
}

/// Whether SQLite says, anywhere in the chain of `error`, that a database is
/// damaged: stores that are not ours wrap its errors in their own.
pub fn is_database_damage(error: &(dyn std::error::Error + 'static)) -> bool {
    std::iter::successors(Some(error), |error| error.source()).any(|cause| {
        cause
            .downcast_ref::<rusqlite::Error>()
            .and_then(rusqlite::Error::sqlite_error_code)
            .is_some_and(|code| {
                matches!(code, ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase)
            })
    })
}

impl From<rusqlite::Error> for StoreError {
    fn from(error: rusqlite::Error) -> Self {
        match &error {
            rusqlite::Error::FromSqlConversionFailure(..)
            | rusqlite::Error::InvalidColumnType(..)
            | rusqlite::Error::IntegralValueOutOfRange(..) => Self::Decode(error),
            _ => match error.sqlite_error_code() {
                Some(ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase) => Self::Corrupt(error),
                Some(ErrorCode::ConstraintViolation) => Self::Constraint(error),
                _ => Self::Sqlite(error),
            },
        }
    }
}
