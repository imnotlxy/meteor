//! What the unread counts of an SDK-based build stand on until the stored
//! events can tell by themselves. Goes away with `meteor_matrix::import`.

use crate::{
    ReadTx, ReplayableTx, StoreError,
    sql::{Count, Parsed, stored_count},
};
use ruma::{OwnedEventId, RoomId};
use rusqlite::{OptionalExtension, params};

/// The counts of a room up to `counted_up_to`, the newest event imported, with
/// the read marker they were counted from.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct UnreadBaseline {
    pub read_up_to: Option<OwnedEventId>,
    pub counted_up_to: Option<OwnedEventId>,
    pub notifications: u64,
    pub highlights: u64,
    pub messages: u64,
}

impl ReadTx<'_> {
    pub fn unread_baseline(&self, room_id: &RoomId) -> Result<Option<UnreadBaseline>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT read_up_to, counted_up_to, notifications, highlights, messages
             FROM unread_baselines WHERE room_id = ?1",
        )?;
        Ok(statement
            .query_row([room_id.as_str()], |row| {
                Ok(UnreadBaseline {
                    read_up_to: row.get::<_, Option<Parsed<_>>>(0)?.map(|id| id.0),
                    counted_up_to: row.get::<_, Option<Parsed<_>>>(1)?.map(|id| id.0),
                    notifications: row.get::<_, Count>(2)?.0,
                    highlights: row.get::<_, Count>(3)?.0,
                    messages: row.get::<_, Count>(4)?.0,
                })
            })
            .optional()?)
    }
}

impl ReplayableTx<'_> {
    pub fn put_unread_baseline(
        &mut self,
        room_id: &RoomId,
        baseline: &UnreadBaseline,
    ) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(
                "INSERT OR REPLACE INTO unread_baselines VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            )?
            .execute(params![
                room_id.as_str(),
                baseline.read_up_to.as_ref().map(|event| event.as_str()),
                baseline.counted_up_to.as_ref().map(|event| event.as_str()),
                stored_count(baseline.notifications),
                stored_count(baseline.highlights),
                stored_count(baseline.messages),
            ])?;
        Ok(())
    }
}
