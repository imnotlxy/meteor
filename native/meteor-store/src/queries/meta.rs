//! Small per-account values.

use crate::{ReadTx, ReplayableTx, StoreError};
use rusqlite::{OptionalExtension, params};

/// The keys of the `meta` table.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MetaKey {
    RoomsPos,
    E2eePos,
    ServerCapabilities,
    SeenKnocks,
    KeysLookedUpInBackup,
    /// This device's call memberships and their delayed leaves, see
    /// `meteor_matrix::ops::calls_handover`.
    CallHandovers,
    /// Set in the store a share keeps the rooms to choose from in, once it
    /// has had the whole list, see `meteor_matrix::share`.
    ShareListWhole,
    /// When the call log was first drawn: missed calls from before count as
    /// seen, see `meteor_matrix::ops::call_log`.
    CallLogSince,
    /// The revisions and settings the stored list rows were made under, see
    /// `meteor_matrix::rooms`: rows made under others are made anew.
    ListedRowsStamp,
}

impl MetaKey {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::RoomsPos => "rooms_pos",
            Self::E2eePos => "e2ee_pos",
            Self::ServerCapabilities => "server_capabilities",
            Self::SeenKnocks => "seen_knocks",
            Self::KeysLookedUpInBackup => "keys_looked_up_in_backup",
            Self::CallHandovers => "call_handovers",
            Self::ShareListWhole => "share_list_whole",
            Self::CallLogSince => "call_log_since",
            Self::ListedRowsStamp => "listed_rows_stamp",
        }
    }
}

/// The two sync connections of an account.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyncConnection {
    Rooms,
    E2ee,
}

impl SyncConnection {
    fn key(self) -> MetaKey {
        match self {
            Self::Rooms => MetaKey::RoomsPos,
            Self::E2ee => MetaKey::E2eePos,
        }
    }
}

impl ReadTx<'_> {
    pub fn meta(&self, key: MetaKey) -> Result<Option<Vec<u8>>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT value FROM meta WHERE key = ?1")?;
        Ok(statement
            .query_row([key.as_str()], |row| row.get(0))
            .optional()?)
    }

    pub fn sync_pos(&self, connection: SyncConnection) -> Result<Option<String>, StoreError> {
        self.meta(connection.key())?
            .map(|pos| String::from_utf8(pos).map_err(not_text))
            .transpose()
    }
}

fn not_text(error: std::string::FromUtf8Error) -> StoreError {
    StoreError::Decode(rusqlite::Error::FromSqlConversionFailure(
        0,
        rusqlite::types::Type::Blob,
        Box::new(error),
    ))
}

impl ReplayableTx<'_> {
    pub fn set_meta(&mut self, key: MetaKey, value: &[u8]) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("INSERT OR REPLACE INTO meta(key, value) VALUES (?1, ?2)")?
            .execute(params![key.as_str(), value])?;
        Ok(())
    }

    pub fn remove_meta(&mut self, key: MetaKey) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("DELETE FROM meta WHERE key = ?1")?
            .execute([key.as_str()])?;
        Ok(())
    }

    /// Saves `pos` in the transaction that holds the data of its response, so
    /// a crash keeps both or neither.
    pub fn set_sync_pos(
        &mut self,
        connection: SyncConnection,
        pos: &str,
    ) -> Result<(), StoreError> {
        self.set_meta(connection.key(), pos.as_bytes())
    }

    /// Forgets `pos`, for a connection the server refused to continue.
    pub fn clear_sync_pos(&mut self, connection: SyncConnection) -> Result<(), StoreError> {
        self.remove_meta(connection.key())
    }
}
