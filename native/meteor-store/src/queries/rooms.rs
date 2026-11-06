//! The room list's rows.

use crate::{
    DurableTx, ReadTx, ReplayableTx, StoreError,
    sql::{Count, Parsed, stored_count, stored_enum},
};
use ruma::{OwnedEventId, OwnedMxcUri, OwnedRoomId, RoomId, events::room::member::MembershipState};
use rusqlite::{OptionalExtension, Row, params};

stored_enum! {
    /// How far a room's `preview` can be trusted.
    pub enum PreviewStatus {
        /// Nothing was worked out yet.
        Unset = 0,
        Known = 1,
        /// The preview is certainly missing, and one `/messages` backfill
        /// settles it.
        NeedsBackfill = 2,
    }
}

/// One room of the account. `preview` and `heroes` are encoded by the room
/// list, which alone reads them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoomRow {
    pub room_id: OwnedRoomId,
    pub membership: MembershipState,
    pub name: Option<String>,
    pub avatar: Option<OwnedMxcUri>,
    pub encrypted: bool,
    pub is_direct: bool,
    pub is_space: bool,
    pub bump_stamp: Option<i64>,
    pub members_complete: bool,
    pub notification_count: u64,
    pub highlight_count: u64,
    pub unread_messages: u64,
    pub marked_unread: bool,
    pub read_up_to: Option<OwnedEventId>,
    pub preview: Option<Vec<u8>>,
    pub preview_status: PreviewStatus,
    pub heroes: Option<Vec<u8>>,
}

const ROOM_COLUMNS: &str = "room_id, membership, name, avatar, encrypted, is_direct, is_space,
    bump_stamp, members_complete, notification_count, highlight_count, unread_messages,
    marked_unread, read_up_to, preview, preview_status, heroes";

pub(crate) const ROOMS_NEEDING_BACKFILL_SQL: &str =
    "SELECT room_id FROM rooms WHERE preview_status = 2";

fn room_row(row: &Row<'_>) -> rusqlite::Result<RoomRow> {
    Ok(RoomRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        membership: row.get::<_, String>(1)?.into(),
        name: row.get(2)?,
        avatar: row.get::<_, Option<String>>(3)?.map(OwnedMxcUri::from),
        encrypted: row.get(4)?,
        is_direct: row.get(5)?,
        is_space: row.get(6)?,
        bump_stamp: row.get(7)?,
        members_complete: row.get(8)?,
        notification_count: row.get::<_, Count>(9)?.0,
        highlight_count: row.get::<_, Count>(10)?.0,
        unread_messages: row.get::<_, Count>(11)?.0,
        marked_unread: row.get(12)?,
        read_up_to: row.get::<_, Option<Parsed<_>>>(13)?.map(|id| id.0),
        preview: row.get(14)?,
        preview_status: row.get(15)?,
        heroes: row.get(16)?,
    })
}

impl ReadTx<'_> {
    pub fn room(&self, room_id: &RoomId) -> Result<Option<RoomRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {ROOM_COLUMNS} FROM rooms WHERE room_id = ?1"
        ))?;
        Ok(statement
            .query_row([room_id.as_str()], room_row)
            .optional()?)
    }

    pub fn rooms(&self) -> Result<Vec<RoomRow>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached(&format!("SELECT {ROOM_COLUMNS} FROM rooms"))?;
        let rooms = statement.query_map([], room_row)?;
        Ok(rooms.collect::<Result<_, _>>()?)
    }

    /// The rooms whose preview waits for a backfill.
    pub fn rooms_needing_preview_backfill(&self) -> Result<Vec<OwnedRoomId>, StoreError> {
        let mut statement = self.connection.prepare_cached(ROOMS_NEEDING_BACKFILL_SQL)?;
        let rooms = statement.query_map([], |row| Ok(row.get::<_, Parsed<_>>(0)?.0))?;
        Ok(rooms.collect::<Result<_, _>>()?)
    }
}

impl ReplayableTx<'_> {
    pub fn put_room(&mut self, room: &RoomRow) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(&format!(
                "INSERT OR REPLACE INTO rooms({ROOM_COLUMNS})
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)"
            ))?
            .execute(params![
                room.room_id.as_str(),
                room.membership.as_str(),
                room.name,
                room.avatar.as_ref().map(|avatar| avatar.as_str()),
                room.encrypted,
                room.is_direct,
                room.is_space,
                room.bump_stamp,
                room.members_complete,
                stored_count(room.notification_count),
                stored_count(room.highlight_count),
                stored_count(room.unread_messages),
                room.marked_unread,
                room.read_up_to.as_ref().map(|event| event.as_str()),
                room.preview,
                room.preview_status,
                room.heroes,
            ])?;
        Ok(())
    }
}

impl DurableTx<'_> {
    /// Removes the room and everything stored for it, the send queue included.
    pub fn remove_room(&mut self, room_id: &RoomId) -> Result<(), StoreError> {
        self.remove_room_sends(room_id)?;
        for table in [
            "rooms",
            "room_state",
            "stripped_state",
            "members",
            "room_account_data",
            "receipts",
            "events",
            "chunks",
            "chunk_events",
            "drafts",
        ] {
            self.connection
                .prepare_cached(&format!("DELETE FROM {table} WHERE room_id = ?1"))?
                .execute([room_id.as_str()])?;
        }
        Ok(())
    }
}
