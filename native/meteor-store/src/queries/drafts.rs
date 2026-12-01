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

impl ReadTx<'_> {
    /// Every stored draft. One whose room or thread is not a valid ID any
    /// more is left out.
    pub fn drafts(&self) -> Result<Vec<DraftRow>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT room_id, thread, kind, body FROM drafts")?;
        let rows = statement.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, DraftKind>(2)?,
                row.get::<_, Vec<u8>>(3)?,
            ))
        })?;
        let mut drafts = Vec::new();
        for row in rows {
            let (room_id, thread, kind, body) = row?;
            let Ok(room_id) = OwnedRoomId::try_from(room_id) else {
                continue;
            };
            let thread = match thread.as_str() {
                "" => None,
                thread => match OwnedEventId::try_from(thread) {
                    Ok(thread) => Some(thread),
                    Err(_) => continue,
                },
            };
            drafts.push(DraftRow {
                room_id,
                thread,
                kind,
                body,
            });
        }
        Ok(drafts)
    }
}

impl DurableTx<'_> {
    pub fn put_draft(&mut self, draft: &DraftRow) -> Result<(), StoreError> {
        self.wrote_beside(&draft.room_id);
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
        self.wrote_beside(room_id);
        self.connection
            .prepare_cached("DELETE FROM drafts WHERE room_id = ?1 AND thread = ?2 AND kind = ?3")?
            .execute(params![room_id.as_str(), thread_key(thread), kind])?;
        Ok(())
    }
}
