//! Composer drafts, one per room, thread and kind.

use crate::{DurableTx, ReadTx, StoreError, sql::stored_enum};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId};
use rusqlite::{OptionalExtension, params};

stored_enum! {
    /// The composer's two draft slots.
    pub enum DraftKind {
        Message = 0,
        Edit = 1,
    }
}

/// One saved draft. `body` is encoded by the composer's owner.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DraftRow {
    pub room_id: OwnedRoomId,
    pub thread: Option<OwnedEventId>,
    pub kind: DraftKind,
    pub body: Vec<u8>,
}

fn thread_key(thread: Option<&EventId>) -> &str {
    thread.map_or("", EventId::as_str)
}

impl ReadTx<'_> {
    pub fn draft(
        &self,
        room_id: &RoomId,
        thread: Option<&EventId>,
        kind: DraftKind,
    ) -> Result<Option<Vec<u8>>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT body FROM drafts WHERE room_id = ?1 AND thread = ?2 AND kind = ?3",
        )?;
        Ok(statement
            .query_row(params![room_id.as_str(), thread_key(thread), kind], |row| {
                row.get(0)
            })
            .optional()?)
    }
}

impl DurableTx<'_> {
    pub fn put_draft(&mut self, draft: &DraftRow) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(
                "INSERT OR REPLACE INTO drafts(room_id, thread, kind, body)
                 VALUES (?1, ?2, ?3, ?4)",
            )?
            .execute(params![
                draft.room_id.as_str(),
                thread_key(draft.thread.as_deref()),
                draft.kind,
                draft.body,
            ])?;
        Ok(())
    }

    pub fn remove_draft(
        &mut self,
        room_id: &RoomId,
        thread: Option<&EventId>,
        kind: DraftKind,
    ) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("DELETE FROM drafts WHERE room_id = ?1 AND thread = ?2 AND kind = ?3")?
            .execute(params![room_id.as_str(), thread_key(thread), kind])?;
        Ok(())
    }
}
