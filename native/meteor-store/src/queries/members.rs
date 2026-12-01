//! Room members.

use crate::{ReadTx, ReplayableTx, StoreError, sql::Parsed};
use ruma::{
    OwnedMxcUri, OwnedRoomId, OwnedUserId, RoomId, UserId, events::room::member::MembershipState,
};
use rusqlite::{OptionalExtension, Row, params};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemberRow {
    pub room_id: OwnedRoomId,
    pub user_id: OwnedUserId,
    pub membership: MembershipState,
    pub display_name: Option<String>,
    pub avatar: Option<OwnedMxcUri>,
    pub power: i64,
}

/// Someone the user shares a joined room with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoomMate {
    pub user_id: OwnedUserId,
    pub display_name: Option<String>,
    pub avatar: Option<OwnedMxcUri>,
    /// A room they spoke in lately, given only when the store has no
    /// membership of theirs: lazy loading left it out, and their member
    /// event there names them.
    pub unnamed_in: Option<OwnedRoomId>,
}

/// How many of the messages sent last tell who was in touch lately: enough to
/// order the people one talks to, without reading all of a large store. By
/// when they were sent, as backfilled history is stored after them.
pub(crate) const MESSAGES_TELLING_OF_CONTACT: u32 = 5000;

/// The messages sent last, at most `?3` of them.
pub(crate) const MESSAGES_SENT_LAST_SQL: &str = "
    SELECT room_id, sender, ts FROM events
    WHERE type IN ('m.room.message', 'm.room.encrypted', 'm.sticker')
    ORDER BY ts DESC LIMIT ?3";

const MEMBER_COLUMNS: &str = "room_id, user_id, membership, display_name, avatar, power";

fn member_row(row: &Row<'_>) -> rusqlite::Result<MemberRow> {
    Ok(MemberRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        user_id: row.get::<_, Parsed<_>>(1)?.0,
        membership: row.get::<_, String>(2)?.into(),
        display_name: row.get(3)?,
        avatar: row.get::<_, Option<String>>(4)?.map(OwnedMxcUri::from),
        power: row.get(5)?,
    })
}

impl ReadTx<'_> {
    pub fn member(
        &self,
        room_id: &RoomId,
        user_id: &UserId,
    ) -> Result<Option<MemberRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {MEMBER_COLUMNS} FROM members WHERE room_id = ?1 AND user_id = ?2"
        ))?;
        Ok(statement
            .query_row(params![room_id.as_str(), user_id.as_str()], member_row)
            .optional()?)
    }

    pub fn members(&self, room_id: &RoomId) -> Result<Vec<MemberRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {MEMBER_COLUMNS} FROM members WHERE room_id = ?1"
        ))?;
        let rows = statement.query_map([room_id.as_str()], member_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The people in the joined rooms whose name or user ID contains
    /// `search`, in any case, or all of them for an empty one; at most
    /// `limit`. Lazy loading leaves members out, so whoever spoke there
    /// lately is among them without a membership, and then without a name.
    /// Those last in touch come first: whoever sent one of the messages sent
    /// last, and whoever is in a direct chat one of them was sent in. The
    /// others follow by name, those of direct chats first. Named as in a
    /// room they have a name in, a direct chat if there is one: SQLite reads
    /// the other columns from the row its one `MAX` picked.
    pub fn room_mates(&self, search: &str, limit: u32) -> Result<Vec<RoomMate>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "WITH recent AS ({MESSAGES_SENT_LAST_SQL}),
             contact AS (
                 SELECT user_id, MAX(ts) AS ts FROM (
                     SELECT recent.sender AS user_id, recent.ts
                     FROM recent
                     UNION ALL
                     SELECT partner.user_id, recent.ts
                     FROM recent
                     JOIN rooms direct ON direct.room_id = recent.room_id
                         AND direct.is_direct = 1 AND direct.membership = 'join'
                     JOIN members partner ON partner.room_id = direct.room_id
                 )
                 GROUP BY user_id
             ),
             spoke AS (
                 SELECT recent.sender AS user_id, recent.room_id, MAX(recent.ts)
                 FROM recent
                 JOIN rooms room ON room.room_id = recent.room_id
                 WHERE room.membership = 'join' AND room.is_space = 0
                 GROUP BY recent.sender
             ),
             people AS (
                 SELECT member.user_id, member.display_name, member.avatar, room.is_direct,
                        1 AS is_member
                 FROM members member
                 JOIN rooms room ON room.room_id = member.room_id
                 WHERE room.membership = 'join'
                   AND room.is_space = 0
                   AND member.membership NOT IN ('invite', 'knock')
                 UNION ALL
                 SELECT user_id, NULL, NULL, 0, 0 FROM spoke
             )
             SELECT people.user_id, people.display_name, people.avatar,
                    MAX((people.display_name IS NOT NULL) * 2 + people.is_direct) AS naming,
                    SUM(people.is_direct) > 0 AS in_direct,
                    contact.ts AS contact_ts,
                    CASE WHEN SUM(people.is_member) = 0 THEN spoke.room_id END AS unnamed_in
             FROM people
             LEFT JOIN contact ON contact.user_id = people.user_id
             LEFT JOIN spoke ON spoke.user_id = people.user_id
             WHERE ?1 = ''
                OR instr(unicode_lower(people.user_id), ?1) > 0
                OR instr(unicode_lower(coalesce(people.display_name, '')), ?1) > 0
             GROUP BY people.user_id
             ORDER BY contact_ts IS NULL, contact_ts DESC, in_direct DESC,
                      unicode_lower(coalesce(people.display_name, substr(people.user_id, 2))),
                      people.user_id
             LIMIT ?2"
        ))?;
        let rows = statement.query_map(
            params![search.to_lowercase(), limit, MESSAGES_TELLING_OF_CONTACT],
            |row| {
                Ok(RoomMate {
                    user_id: row.get::<_, Parsed<_>>(0)?.0,
                    display_name: row.get(1)?,
                    avatar: row.get::<_, Option<String>>(2)?.map(OwnedMxcUri::from),
                    unnamed_in: row.get::<_, Option<Parsed<_>>>(6)?.map(|parsed| parsed.0),
                })
            },
        )?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}

impl ReplayableTx<'_> {
    pub fn put_member(&mut self, member: &MemberRow) -> Result<(), StoreError> {
        self.wrote_of(&member.room_id);
        self.connection
            .prepare_cached(&format!(
                "INSERT OR REPLACE INTO members({MEMBER_COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5, ?6)"
            ))?
            .execute(params![
                member.room_id.as_str(),
                member.user_id.as_str(),
                member.membership.as_str(),
                member.display_name,
                member.avatar.as_ref().map(|avatar| avatar.as_str()),
                member.power,
            ])?;
        Ok(())
    }

    /// Sets the power of every member of the room in one statement: `levels`
    /// for those it names, as a JSON object by user ID, and `default` for
    /// everyone else.
    pub fn set_member_powers(
        &mut self,
        room_id: &RoomId,
        levels: &str,
        default: i64,
    ) -> Result<(), StoreError> {
        self.wrote_of(room_id);
        self.connection
            .prepare_cached(
                "UPDATE members SET power = COALESCE(
                     (SELECT value FROM json_each(?2) WHERE key = members.user_id), ?3)
                 WHERE room_id = ?1",
            )?
            .execute(params![room_id.as_str(), levels, default])?;
        Ok(())
    }
}
