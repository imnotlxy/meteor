//! The room list's rows.

use crate::{
    DurableTx, ReadTx, ReplayableTx, StoreError,
    sql::{Count, Parsed, Timestamp, stored_count, stored_enum, stored_timestamp},
};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedMxcUri, OwnedRoomId, OwnedUserId, RoomId,
    events::room::member::MembershipState,
};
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

stored_enum! {
    /// Whether a room is encrypted. A room stands as not encrypted only once
    /// something proved it, since sending goes by this.
    pub enum RoomEncryption {
        NotEncrypted = 0,
        Encrypted = 1,
        Unknown = 2,
    }
}

/// One room of the account. `preview` is encoded by the room list, which alone
/// reads it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoomRow {
    pub room_id: OwnedRoomId,
    pub membership: MembershipState,
    pub name: Option<String>,
    pub avatar: Option<OwnedMxcUri>,
    pub encryption: RoomEncryption,
    pub is_direct: bool,
    pub is_space: bool,
    pub bump_stamp: Option<i64>,
    pub members_complete: bool,
    pub joined_count: u64,
    pub invited_count: u64,
    pub notification_count: u64,
    pub highlight_count: u64,
    pub unread_messages: u64,
    pub marked_unread: bool,
    pub read_up_to: Option<OwnedEventId>,
    /// What the user just read, until the server echoes the receipt. A power
    /// cut may take it back, and the room then waits for that echo.
    pub local_read_echo: Option<OwnedEventId>,
    /// The oldest event that can count as unread when no read event says
    /// where to stop: history coming in behind it was never counted.
    pub unread_floor: Option<OwnedEventId>,
    /// This event and all before it arrived with [`Self::own_member_known`]
    /// unset, so that they never notify.
    pub notifies_after: Option<OwnedEventId>,
    /// The required state or `/members` named the user since joining. The
    /// timeline doesn't count: only these two let the push rules judge what
    /// arrives, as they do for the Matrix SDK this replaces.
    pub own_member_known: bool,
    /// When an invite was first seen, for servers that leave the timestamp
    /// out of the stripped state.
    pub invite_seen_at: Option<MilliSecondsSinceUnixEpoch>,
    /// Counts the sync updates that named the room, so a check against the
    /// server can tell that a room moved while it was asking.
    pub sync_generation: u64,
    /// The room its tombstone leads to.
    pub successor: Option<OwnedRoomId>,
    /// The room its creation names as replaced.
    pub predecessor: Option<OwnedRoomId>,
    pub preview: Option<Vec<u8>>,
    pub preview_status: PreviewStatus,
}

impl RoomRow {
    pub fn is_encrypted(&self) -> bool {
        self.encryption == RoomEncryption::Encrypted
    }
}

/// A member the server picked to describe the room.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HeroRow {
    pub user_id: OwnedUserId,
    pub name: Option<String>,
    pub avatar: Option<OwnedMxcUri>,
}

const ROOM_COLUMNS: &str = "room_id, membership, name, avatar, encryption, is_direct, is_space,
    bump_stamp, members_complete, joined_count, invited_count, notification_count,
    highlight_count, unread_messages, marked_unread, read_up_to, local_read_echo, invite_seen_at,
    sync_generation, successor, predecessor, preview, preview_status, unread_floor, notifies_after,
    own_member_known";

pub(crate) const ROOMS_NEEDING_BACKFILL_SQL: &str =
    "SELECT room_id FROM rooms WHERE preview_status = 2";
pub(crate) const ROOMS_UPGRADED_TO_SQL: &str = "SELECT room_id FROM rooms WHERE successor = ?1";
pub(crate) const ROOMS_UPGRADED_FROM_SQL: &str = "SELECT room_id FROM rooms WHERE predecessor = ?1";

fn room_row(row: &Row<'_>) -> rusqlite::Result<RoomRow> {
    Ok(RoomRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        membership: row.get::<_, String>(1)?.into(),
        name: row.get(2)?,
        avatar: row.get::<_, Option<String>>(3)?.map(OwnedMxcUri::from),
        encryption: row.get(4)?,
        is_direct: row.get(5)?,
        is_space: row.get(6)?,
        bump_stamp: row.get(7)?,
        members_complete: row.get(8)?,
        joined_count: row.get::<_, Count>(9)?.0,
        invited_count: row.get::<_, Count>(10)?.0,
        notification_count: row.get::<_, Count>(11)?.0,
        highlight_count: row.get::<_, Count>(12)?.0,
        unread_messages: row.get::<_, Count>(13)?.0,
        marked_unread: row.get(14)?,
        read_up_to: row.get::<_, Option<Parsed<_>>>(15)?.map(|id| id.0),
        local_read_echo: row.get::<_, Option<Parsed<_>>>(16)?.map(|id| id.0),
        invite_seen_at: row.get::<_, Option<Timestamp>>(17)?.map(|ts| ts.0),
        sync_generation: row.get::<_, Count>(18)?.0,
        successor: row.get::<_, Option<Parsed<_>>>(19)?.map(|id| id.0),
        predecessor: row.get::<_, Option<Parsed<_>>>(20)?.map(|id| id.0),
        preview: row.get(21)?,
        preview_status: row.get(22)?,
        unread_floor: row.get::<_, Option<Parsed<_>>>(23)?.map(|id| id.0),
        notifies_after: row.get::<_, Option<Parsed<_>>>(24)?.map(|id| id.0),
        own_member_known: row.get(25)?,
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

    fn linked_rooms(&self, sql: &str, target: &RoomId) -> Result<Vec<OwnedRoomId>, StoreError> {
        let mut statement = self.connection.prepare_cached(sql)?;
        let rooms =
            statement.query_map([target.as_str()], |row| Ok(row.get::<_, Parsed<_>>(0)?.0))?;
        Ok(rooms.collect::<Result<_, _>>()?)
    }

    /// The rooms whose tombstone leads to `target`.
    pub fn rooms_upgraded_to(&self, target: &RoomId) -> Result<Vec<OwnedRoomId>, StoreError> {
        self.linked_rooms(ROOMS_UPGRADED_TO_SQL, target)
    }

    /// The rooms whose creation names `target` as replaced.
    pub fn rooms_upgraded_from(&self, target: &RoomId) -> Result<Vec<OwnedRoomId>, StoreError> {
        self.linked_rooms(ROOMS_UPGRADED_FROM_SQL, target)
    }

    /// The room's heroes, in the order the server gave them.
    pub fn room_heroes(&self, room_id: &RoomId) -> Result<Vec<HeroRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT user_id, name, avatar FROM room_heroes WHERE room_id = ?1 ORDER BY ordinal",
        )?;
        let heroes = statement.query_map([room_id.as_str()], |row| {
            Ok(HeroRow {
                user_id: row.get::<_, Parsed<_>>(0)?.0,
                name: row.get(1)?,
                avatar: row.get::<_, Option<String>>(2)?.map(OwnedMxcUri::from),
            })
        })?;
        Ok(heroes.collect::<Result<_, _>>()?)
    }
}

impl ReplayableTx<'_> {
    pub fn put_room(&mut self, room: &RoomRow) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(&format!(
                "INSERT OR REPLACE INTO rooms({ROOM_COLUMNS})
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16,
                         ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26)"
            ))?
            .execute(params![
                room.room_id.as_str(),
                room.membership.as_str(),
                room.name,
                room.avatar.as_ref().map(|avatar| avatar.as_str()),
                room.encryption,
                room.is_direct,
                room.is_space,
                room.bump_stamp,
                room.members_complete,
                stored_count(room.joined_count),
                stored_count(room.invited_count),
                stored_count(room.notification_count),
                stored_count(room.highlight_count),
                stored_count(room.unread_messages),
                room.marked_unread,
                room.read_up_to.as_ref().map(|event| event.as_str()),
                room.local_read_echo.as_ref().map(|event| event.as_str()),
                room.invite_seen_at.map(stored_timestamp),
                stored_count(room.sync_generation),
                room.successor.as_ref().map(|room| room.as_str()),
                room.predecessor.as_ref().map(|room| room.as_str()),
                room.preview,
                room.preview_status,
                room.unread_floor.as_ref().map(|event| event.as_str()),
                room.notifies_after.as_ref().map(|event| event.as_str()),
                room.own_member_known,
            ])?;
        Ok(())
    }

    /// Puts `heroes` in place of the room's heroes.
    pub fn set_room_heroes(
        &mut self,
        room_id: &RoomId,
        heroes: &[HeroRow],
    ) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("DELETE FROM room_heroes WHERE room_id = ?1")?
            .execute([room_id.as_str()])?;
        let mut insert = self.connection.prepare_cached(
            "INSERT INTO room_heroes(room_id, ordinal, user_id, name, avatar)
             VALUES (?1, ?2, ?3, ?4, ?5)",
        )?;
        for (ordinal, hero) in heroes.iter().enumerate() {
            insert.execute(params![
                room_id.as_str(),
                i64::try_from(ordinal).unwrap_or(i64::MAX),
                hero.user_id.as_str(),
                hero.name,
                hero.avatar.as_ref().map(|avatar| avatar.as_str()),
            ])?;
        }
        Ok(())
    }
}

impl DurableTx<'_> {
    /// Removes the room and everything stored for it, the send queue included.
    pub fn remove_room(&mut self, room_id: &RoomId) -> Result<(), StoreError> {
        self.remove_room_sends(room_id)?;
        for table in [
            "rooms",
            "room_heroes",
            "room_state",
            "stripped_state",
            "members",
            "room_account_data",
            "receipts",
            "events",
            "chunks",
            "chunk_events",
            "drafts",
            "pending_reads",
            "pending_read_progress",
            "thread_counts",
            "thread_count_replies",
            "unread_baselines",
            "sticky_events",
            "call_log",
            "call_state_events",
        ] {
            self.connection
                .prepare_cached(&format!("DELETE FROM {table} WHERE room_id = ?1"))?
                .execute([room_id.as_str()])?;
        }
        Ok(())
    }
}
