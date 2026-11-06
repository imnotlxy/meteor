//! Read-only access to what the SDK's SQLite stores hold. Without a passphrase
//! they keep their keys as they are and their values as JSON or MessagePack.

use super::{CRYPTO_STORE, EVENT_CACHE_STORE, MEDIA_STORE, STATE_STORE};
use meteor_store::MetaKey;
use ruma::UserId;
use rusqlite::{Connection, ErrorCode, OpenFlags, OptionalExtension, Row, params, types::ValueRef};
use serde::Deserialize;
use std::{cell::Cell, collections::BTreeMap, io, ops::RangeInclusive, path::Path};
use thiserror::Error;

/// How many events go through memory at a time: a room's cache can be large.
const EVENT_PAGE: i64 = 512;

/// A store this module can read: its file and the versions of its schema that
/// the SDK of the last SDK-based build, 0.18, leaves behind. The crypto store
/// may be further along, as this build upgrades it in place before it imports.
struct OldStore {
    file: &'static str,
    versions: RangeInclusive<u8>,
}

const STATE: OldStore = OldStore {
    file: STATE_STORE,
    versions: 15..=15,
};
const EVENT_CACHE: OldStore = OldStore {
    file: EVENT_CACHE_STORE,
    versions: 14..=14,
};
const MEDIA: OldStore = OldStore {
    file: MEDIA_STORE,
    versions: 2..=2,
};
const CRYPTO: OldStore = OldStore {
    file: CRYPTO_STORE,
    versions: 17..=19,
};

#[derive(Debug, Error)]
pub enum LegacyError {
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Io(#[from] io::Error),
    /// What the store holds can't be told from noise. It stays as it is for a
    /// build that can read it.
    #[error("{store} has schema version {found}, which no SDK-based build wrote")]
    UnknownVersion { store: &'static str, found: u8 },
}

fn is_damage(error: &rusqlite::Error) -> bool {
    matches!(
        error.sqlite_error_code(),
        Some(ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase)
    )
}

enum Opened {
    /// There is no such store, or it was created and never got any further.
    Nothing,
    Damaged,
    Usable(Connection),
}

impl Opened {
    fn into_connection(self) -> Option<Connection> {
        match self {
            Self::Usable(connection) => Some(connection),
            Self::Nothing | Self::Damaged => None,
        }
    }
}

fn read_only(path: &Path) -> rusqlite::Result<Connection> {
    Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
}

fn has_table(connection: &Connection, table: &str) -> rusqlite::Result<bool> {
    connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)",
        [table],
        |row| row.get(0),
    )
}

/// `None` for a database that has no schema yet.
fn schema_version(connection: &Connection) -> rusqlite::Result<Option<u8>> {
    if !has_table(connection, "kv")? {
        return Ok(None);
    }
    let version = connection
        .query_row("SELECT value FROM kv WHERE key = 'version'", [], |row| {
            bytes(row, 0)
        })
        .optional()?;
    Ok(Some(
        version
            .and_then(|version| version.first().copied())
            .unwrap_or(0),
    ))
}

/// Only a file that isn't there counts as missing, and only damage SQLite
/// names as such as lost: whatever else stands in the way may pass, and the
/// import has to wait for that.
fn open(stores: &Path, store: &OldStore) -> Result<Opened, LegacyError> {
    let path = stores.join(store.file);
    if !path.try_exists()? {
        return Ok(Opened::Nothing);
    }
    let version = read_only(&path).and_then(|connection| {
        let version = schema_version(&connection)?;
        Ok((connection, version))
    });
    match version {
        Err(error) if is_damage(&error) => {
            eprintln!(
                "meteor: {} is damaged, the server fills it in: {error}",
                store.file
            );
            Ok(Opened::Damaged)
        }
        Err(error) => Err(error.into()),
        Ok((_, None)) => Ok(Opened::Nothing),
        Ok((connection, Some(found))) if store.versions.contains(&found) => {
            Ok(Opened::Usable(connection))
        }
        Ok((_, Some(found))) => Err(LegacyError::UnknownVersion {
            store: store.file,
            found,
        }),
    }
}

/// The SDK wrote these columns as blobs and SQLite hands back what is there.
fn bytes(row: &Row<'_>, index: usize) -> rusqlite::Result<Vec<u8>> {
    match row.get_ref(index)? {
        ValueRef::Blob(value) | ValueRef::Text(value) => Ok(value.to_vec()),
        other => Err(rusqlite::Error::InvalidColumnType(
            index,
            String::new(),
            other.data_type(),
        )),
    }
}

fn text(row: &Row<'_>, index: usize) -> rusqlite::Result<String> {
    Ok(String::from_utf8_lossy(&bytes(row, index)?).into_owned())
}

/// Reads the mark an import leaves behind. A damaged database has none: it
/// can be made again for as long as the old stores are there.
pub(super) fn has_import_mark(database: &Path) -> Result<bool, LegacyError> {
    if !database.try_exists()? {
        return Ok(false);
    }
    let marked = read_only(database).and_then(|connection| {
        Ok(has_table(&connection, "meta")?
            && connection
                .query_row(
                    "SELECT 1 FROM meta WHERE key = ?1",
                    [MetaKey::LegacyImported.as_str()],
                    |_| Ok(()),
                )
                .optional()?
                .is_some())
    });
    match marked {
        Err(error) if is_damage(&error) => Ok(false),
        other => Ok(other?),
    }
}

#[derive(Debug, Default, Deserialize)]
pub(super) struct LegacyHero {
    pub user_id: String,
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
pub(super) struct LegacySummary {
    #[serde(default)]
    pub room_heroes: Vec<LegacyHero>,
    #[serde(default)]
    pub joined_member_count: u64,
    #[serde(default)]
    pub invited_member_count: u64,
}

#[derive(Clone, Debug, Deserialize)]
pub(super) struct LegacyLatestRead {
    pub event_id: String,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub(super) struct LegacyReadReceipts {
    #[serde(default)]
    pub num_unread: u64,
    #[serde(default)]
    pub num_notifications: u64,
    #[serde(default)]
    pub num_mentions: u64,
    pub latest_active: Option<LegacyLatestRead>,
}

#[derive(Debug, Deserialize)]
pub(super) struct LegacyRemoteInvite {
    pub timestamp: Option<u64>,
}

#[derive(Debug, Default, Deserialize)]
pub(super) struct LegacyLatestEvent {
    #[serde(rename = "RemoteInvite")]
    pub remote_invite: Option<LegacyRemoteInvite>,
}

/// The fields of the SDK's `RoomInfo` that say something the room's state and
/// events don't.
#[derive(Debug, Deserialize)]
pub(super) struct LegacyRoomInfo {
    pub room_id: String,
    pub room_state: String,
    #[serde(default)]
    pub summary: LegacySummary,
    #[serde(default)]
    pub members_synced: bool,
    #[serde(default)]
    pub encryption_state_synced: bool,
    #[serde(default)]
    pub read_receipts: LegacyReadReceipts,
    pub recency_stamp: Option<i64>,
    #[serde(default, deserialize_with = "latest_event")]
    pub latest_event_value: LegacyLatestEvent,
}

/// The value is a plain string for the kinds that hold nothing.
fn latest_event<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<LegacyLatestEvent, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    Ok(serde_json::from_value(value).unwrap_or_default())
}

pub(super) struct LegacyState {
    pub event_type: String,
    pub state_key: String,
    pub stripped: bool,
    pub data: Vec<u8>,
}

pub(super) struct LegacyReceipt {
    pub receipt_type: String,
    pub user_id: String,
    pub thread: Vec<u8>,
    pub event_id: String,
    pub data: Vec<u8>,
}

pub(super) struct LegacyChunk {
    pub id: i64,
    pub previous: Option<i64>,
    pub next: Option<i64>,
    pub gap_token: Option<String>,
}

pub(super) struct LegacyPosition {
    pub chunk_id: i64,
    pub position: i64,
    pub event_id: String,
}

pub(super) struct LegacyEvent {
    pub room_id: String,
    pub event_id: String,
    pub content: Vec<u8>,
}

pub(super) struct LegacySend {
    pub transaction_id: String,
    pub content: Vec<u8>,
    pub wedge_reason: Option<Vec<u8>>,
    pub created_at: Option<i64>,
}

pub(super) struct LegacyDependent {
    pub parent: String,
    pub own: String,
    pub parent_key: Option<Vec<u8>>,
    pub content: Vec<u8>,
    pub created_at: Option<i64>,
}

#[derive(Deserialize)]
struct LegacySyncPosition {
    pos: Option<String>,
}

/// The stores of one account, whichever of them hold anything.
pub(super) struct Legacy {
    state: Option<Connection>,
    cache: Option<Connection>,
    media: Option<Connection>,
    crypto: Option<Connection>,
    /// Everything of the state store was read: what the server would only
    /// tell a connection that starts over is all here.
    state_is_whole: Cell<bool>,
}

impl Legacy {
    pub(super) fn open(stores: &Path) -> Result<Self, LegacyError> {
        let state = open(stores, &STATE)?.into_connection();
        Ok(Self {
            state_is_whole: Cell::new(state.is_some()),
            state,
            cache: open(stores, &EVENT_CACHE)?.into_connection(),
            media: open(stores, &MEDIA)?.into_connection(),
            crypto: open(stores, &CRYPTO)?.into_connection(),
        })
    }

    /// What is lost to damage was going to be lost with the SDK as well, which
    /// started over from the server. The account still has to open.
    fn salvaged<T: Default>(
        &self,
        read: Result<T, rusqlite::Error>,
        what: &str,
    ) -> Result<T, LegacyError> {
        match read {
            Err(error) if is_damage(&error) => {
                eprintln!("meteor: the old {what} are damaged, the server fills them in: {error}");
                Ok(T::default())
            }
            other => Ok(other?),
        }
    }

    fn state_rows<T>(
        &self,
        what: &str,
        sql: &str,
        arguments: impl rusqlite::Params,
        read: impl FnMut(&Row<'_>) -> rusqlite::Result<T>,
    ) -> Result<Vec<T>, LegacyError> {
        let rows = rows_of(self.state.as_ref(), sql, arguments, read);
        if rows.as_ref().is_err_and(is_damage) {
            self.state_is_whole.set(false);
        }
        self.salvaged(rows, what)
    }

    fn cache_rows<T>(
        &self,
        what: &str,
        sql: &str,
        arguments: impl rusqlite::Params,
        read: impl FnMut(&Row<'_>) -> rusqlite::Result<T>,
    ) -> Result<Vec<T>, LegacyError> {
        self.salvaged(rows_of(self.cache.as_ref(), sql, arguments, read), what)
    }

    /// Where the SDK's rooms connection had got to. Worth nothing unless what
    /// it had heard up to there came over: going on from it, the server won't
    /// tell again.
    /// Whether nothing of the state store got lost. The server won't repeat
    /// to a connection going on what the rest of it held.
    pub(super) fn state_is_whole(&self) -> bool {
        self.state_is_whole.get()
    }

    pub(super) fn stored_room_list_position(
        &self,
        user_id: &UserId,
    ) -> Result<Option<String>, LegacyError> {
        let Some(crypto) = self.crypto.as_ref() else {
            return Ok(None);
        };
        let key = format!("sliding_sync_store::room-list::{user_id}::instance");
        let value = crypto
            .query_row("SELECT value FROM kv WHERE key = ?1", [key], |row| {
                bytes(row, 0)
            })
            .optional();
        let value = self.salvaged(value, "sync position")?;
        Ok(value
            .and_then(|value| serde_json::from_slice::<LegacySyncPosition>(&value).ok())
            .and_then(|position| position.pos))
    }

    /// A room that can't be told apart from noise has no row to go into.
    pub(super) fn room_infos(&self) -> Result<Vec<LegacyRoomInfo>, LegacyError> {
        let rows = self.state_rows("rooms", "SELECT data FROM room_info", [], |row| {
            bytes(row, 0)
        })?;
        Ok(rows
            .iter()
            .filter_map(|data| match serde_json::from_slice(data) {
                Ok(info) => Some(info),
                Err(error) => {
                    eprintln!("meteor: skipping an old room that can't be read: {error}");
                    self.state_is_whole.set(false);
                    None
                }
            })
            .collect())
    }

    pub(super) fn room_state(&self, room_id: &str) -> Result<Vec<LegacyState>, LegacyError> {
        self.state_rows(
            "room state",
            "SELECT event_type, state_key, stripped, data FROM state_event WHERE room_id = ?1",
            [room_id.as_bytes()],
            |row| {
                Ok(LegacyState {
                    event_type: text(row, 0)?,
                    state_key: text(row, 1)?,
                    stripped: row.get(2)?,
                    data: bytes(row, 3)?,
                })
            },
        )
    }

    pub(super) fn account_data(&self) -> Result<Vec<(String, Vec<u8>)>, LegacyError> {
        self.state_rows(
            "account data",
            "SELECT event_type, data FROM global_account_data",
            [],
            |row| Ok((text(row, 0)?, bytes(row, 1)?)),
        )
    }

    pub(super) fn room_account_data(
        &self,
        room_id: &str,
    ) -> Result<Vec<(String, Vec<u8>)>, LegacyError> {
        self.state_rows(
            "room account data",
            "SELECT event_type, data FROM room_account_data WHERE room_id = ?1",
            [room_id.as_bytes()],
            |row| Ok((text(row, 0)?, bytes(row, 1)?)),
        )
    }

    pub(super) fn receipts(&self, room_id: &str) -> Result<Vec<LegacyReceipt>, LegacyError> {
        self.state_rows(
            "receipts",
            "SELECT receipt_type, user_id, thread, event_id, data FROM receipt WHERE room_id = ?1",
            [room_id.as_bytes()],
            |row| {
                Ok(LegacyReceipt {
                    receipt_type: text(row, 0)?,
                    user_id: text(row, 1)?,
                    thread: bytes(row, 2)?,
                    event_id: text(row, 3)?,
                    data: bytes(row, 4)?,
                })
            },
        )
    }

    /// The small values, by the key the SDK gave them.
    pub(super) fn values(&self) -> Result<BTreeMap<String, Vec<u8>>, LegacyError> {
        let rows = self.state_rows("values", "SELECT key, value FROM kv_blob", [], |row| {
            Ok((text(row, 0)?, bytes(row, 1)?))
        })?;
        Ok(rows.into_iter().collect())
    }

    pub(super) fn queue(&self, room_id: &str) -> Result<Vec<LegacySend>, LegacyError> {
        self.state_rows(
            "unsent messages",
            "SELECT transaction_id, content, wedge_reason, created_at FROM send_queue_events
             WHERE room_id = ?1 ORDER BY priority DESC, ROWID",
            [room_id.as_bytes()],
            |row| {
                Ok(LegacySend {
                    transaction_id: text(row, 0)?,
                    content: bytes(row, 1)?,
                    wedge_reason: row
                        .get_ref(2)?
                        .into_bytes_or_null()
                        .ok()
                        .flatten()
                        .map(<[u8]>::to_vec),
                    created_at: row.get(3)?,
                })
            },
        )
    }

    pub(super) fn dependents(&self, room_id: &str) -> Result<Vec<LegacyDependent>, LegacyError> {
        self.state_rows(
            "unsent messages",
            "SELECT parent_transaction_id, own_transaction_id, parent_key, content, created_at
             FROM dependent_send_queue_events WHERE room_id = ?1 ORDER BY ROWID",
            [room_id.as_bytes()],
            |row| {
                Ok(LegacyDependent {
                    parent: text(row, 0)?,
                    own: text(row, 1)?,
                    parent_key: row
                        .get_ref(2)?
                        .into_bytes_or_null()
                        .ok()
                        .flatten()
                        .map(<[u8]>::to_vec),
                    content: bytes(row, 3)?,
                    created_at: row.get(4)?,
                })
            },
        )
    }

    /// What the send queue put into the media store for `uri`.
    pub(super) fn media(&self, uri: &str, format: &str) -> Result<Option<Vec<u8>>, LegacyError> {
        let Some(connection) = &self.media else {
            return Ok(None);
        };
        let found = connection
            .query_row(
                "SELECT data FROM media WHERE uri = ?1 AND format = ?2",
                params![uri.as_bytes(), format.as_bytes()],
                |row| bytes(row, 0),
            )
            .optional();
        self.salvaged(found, "media")
    }

    pub(super) fn chain(&self, room_id: &str) -> Result<Vec<LegacyChunk>, LegacyError> {
        self.cache_rows(
            "timeline",
            "SELECT lc.id, lc.previous, lc.next, gc.prev_token FROM linked_chunks lc
             LEFT JOIN gap_chunks gc
                ON gc.linked_chunk_id = lc.linked_chunk_id AND gc.chunk_id = lc.id
             WHERE lc.linked_chunk_id = ?1",
            [room_id.as_bytes()],
            |row| {
                let token = row.get_ref(3)?.into_bytes_or_null().ok().flatten();
                Ok(LegacyChunk {
                    id: row.get(0)?,
                    previous: row.get(1)?,
                    next: row.get(2)?,
                    gap_token: token.and_then(|token| serde_json::from_slice(token).ok()),
                })
            },
        )
    }

    pub(super) fn chain_positions(
        &self,
        room_id: &str,
    ) -> Result<Vec<LegacyPosition>, LegacyError> {
        self.cache_rows(
            "timeline",
            "SELECT chunk_id, position, event_id FROM event_chunks WHERE linked_chunk_id = ?1
             ORDER BY chunk_id, position",
            [room_id.as_bytes()],
            |row| {
                Ok(LegacyPosition {
                    chunk_id: row.get(0)?,
                    position: row.get(1)?,
                    event_id: text(row, 2)?,
                })
            },
        )
    }

    /// The next cached events of all rooms, a page at a time: going through
    /// them by the table's own key costs one pass however many rooms there are.
    pub(super) fn events_after(&self, after: &str) -> Result<Vec<LegacyEvent>, LegacyError> {
        self.cache_rows(
            "events",
            "SELECT room_id, event_id, content FROM events WHERE event_id > ?1
             ORDER BY event_id LIMIT ?2",
            params![after, EVENT_PAGE],
            |row| {
                Ok(LegacyEvent {
                    room_id: text(row, 0)?,
                    event_id: text(row, 1)?,
                    content: bytes(row, 2)?,
                })
            },
        )
    }
}

fn rows_of<T>(
    connection: Option<&Connection>,
    sql: &str,
    arguments: impl rusqlite::Params,
    read: impl FnMut(&Row<'_>) -> rusqlite::Result<T>,
) -> Result<Vec<T>, rusqlite::Error> {
    let Some(connection) = connection else {
        return Ok(Vec::new());
    };
    connection
        .prepare(sql)
        .and_then(|mut statement| statement.query_map(arguments, read)?.collect())
}

trait OptionalBytes<'a> {
    fn into_bytes_or_null(self) -> Result<Option<&'a [u8]>, ()>;
}

impl<'a> OptionalBytes<'a> for ValueRef<'a> {
    fn into_bytes_or_null(self) -> Result<Option<&'a [u8]>, ()> {
        match self {
            ValueRef::Null => Ok(None),
            ValueRef::Blob(value) | ValueRef::Text(value) => Ok(Some(value)),
            _ => Err(()),
        }
    }
}
