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
}

impl ReplayableTx<'_> {
    pub fn put_member(&mut self, member: &MemberRow) -> Result<(), StoreError> {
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
}
