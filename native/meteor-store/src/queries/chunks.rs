//! The persisted chunk chain of a room's timeline: chunks linked by
//! `prev`/`next`, each holding either ordered events or a gap.

use crate::{
    ReadTx, ReplayableTx, StoreError,
    sql::{Count, Parsed},
};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId};
use rusqlite::{OptionalExtension, Row, params};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChunkRow {
    pub room_id: OwnedRoomId,
    pub chunk_id: i64,
    pub prev: Option<i64>,
    pub next: Option<i64>,
    /// The pagination token of a gap; `None` for a chunk of events.
    pub gap_token: Option<String>,
}

/// Where an event sits in the chain.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ChunkEventPosition {
    pub chunk_id: i64,
    pub position: i64,
}

const CHUNK_COLUMNS: &str = "room_id, chunk_id, prev, next, gap_token";

pub(crate) const EVENT_POSITION_SQL: &str =
    "SELECT chunk_id, position FROM chunk_events WHERE room_id = ?1 AND event_id = ?2";

/// Named because the planner prefers the primary key, which walks every chunk
/// of the room, over a partial index that isn't covering.
pub(crate) fn last_chunk_sql() -> String {
    format!(
        "SELECT {CHUNK_COLUMNS} FROM chunks INDEXED BY chunks_tail
         WHERE room_id = ?1 AND next IS NULL"
    )
}

pub(crate) fn gap_with_token_sql() -> String {
    format!(
        "SELECT {CHUNK_COLUMNS} FROM chunks INDEXED BY chunks_gap
         WHERE room_id = ?1 AND gap_token = ?2"
    )
}

fn chunk_row(row: &Row<'_>) -> rusqlite::Result<ChunkRow> {
    Ok(ChunkRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        chunk_id: row.get(1)?,
        prev: row.get(2)?,
        next: row.get(3)?,
        gap_token: row.get(4)?,
    })
}

impl ReadTx<'_> {
    pub fn chunk(&self, room_id: &RoomId, chunk_id: i64) -> Result<Option<ChunkRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {CHUNK_COLUMNS} FROM chunks WHERE room_id = ?1 AND chunk_id = ?2"
        ))?;
        Ok(statement
            .query_row(params![room_id.as_str(), chunk_id], chunk_row)
            .optional()?)
    }

    /// The gaps history is fetched from `token` for.
    pub fn gaps_with_token(
        &self,
        room_id: &RoomId,
        token: &str,
    ) -> Result<Vec<ChunkRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&gap_with_token_sql())?;
        let rows = statement.query_map(params![room_id.as_str(), token], chunk_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The chain's newest chunk, the one nothing follows.
    pub fn last_chunk(&self, room_id: &RoomId) -> Result<Option<ChunkRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&last_chunk_sql())?;
        Ok(statement
            .query_row([room_id.as_str()], chunk_row)
            .optional()?)
    }

    /// The highest chunk ID of the room, whatever its place in the chain.
    pub fn last_chunk_id(&self, room_id: &RoomId) -> Result<Option<i64>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT MAX(chunk_id) FROM chunks WHERE room_id = ?1")?;
        Ok(statement.query_row([room_id.as_str()], |row| row.get(0))?)
    }

    pub fn chunks(&self, room_id: &RoomId) -> Result<Vec<ChunkRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {CHUNK_COLUMNS} FROM chunks WHERE room_id = ?1"
        ))?;
        let rows = statement.query_map([room_id.as_str()], chunk_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The events of a chunk, in timeline order.
    pub fn chunk_events(
        &self,
        room_id: &RoomId,
        chunk_id: i64,
    ) -> Result<Vec<OwnedEventId>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT event_id FROM chunk_events WHERE room_id = ?1 AND chunk_id = ?2
             ORDER BY position",
        )?;
        let rows = statement.query_map(params![room_id.as_str(), chunk_id], |row| {
            Ok(row.get::<_, Parsed<_>>(0)?.0)
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// How many events a chunk holds, and the position after its last one.
    pub fn chunk_fill(&self, room_id: &RoomId, chunk_id: i64) -> Result<(u64, i64), StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT COUNT(*), COALESCE(MAX(position) + 1, 0) FROM chunk_events
             WHERE room_id = ?1 AND chunk_id = ?2",
        )?;
        Ok(
            statement.query_row(params![room_id.as_str(), chunk_id], |row| {
                Ok((row.get::<_, Count>(0)?.0, row.get(1)?))
            })?,
        )
    }

    pub fn event_position(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Option<ChunkEventPosition>, StoreError> {
        let mut statement = self.connection.prepare_cached(EVENT_POSITION_SQL)?;
        Ok(statement
            .query_row(params![room_id.as_str(), event_id.as_str()], |row| {
                Ok(ChunkEventPosition {
                    chunk_id: row.get(0)?,
                    position: row.get(1)?,
                })
            })
            .optional()?)
    }
}

impl ReplayableTx<'_> {
    pub fn put_chunk(&mut self, chunk: &ChunkRow) -> Result<(), StoreError> {
        self.wrote_of(&chunk.room_id);
        self.connection
            .prepare_cached(&format!(
                "INSERT OR REPLACE INTO chunks({CHUNK_COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5)"
            ))?
            .execute(params![
                chunk.room_id.as_str(),
                chunk.chunk_id,
                chunk.prev,
                chunk.next,
                chunk.gap_token,
            ])?;
        Ok(())
    }

    /// Removes a chunk with its events. Relinking its neighbours is the
    /// caller's part of the same transaction.
    pub fn remove_chunk(&mut self, room_id: &RoomId, chunk_id: i64) -> Result<(), StoreError> {
        self.wrote_of(room_id);
        for table in ["chunks", "chunk_events"] {
            self.connection
                .prepare_cached(&format!(
                    "DELETE FROM {table} WHERE room_id = ?1 AND chunk_id = ?2"
                ))?
                .execute(params![room_id.as_str(), chunk_id])?;
        }
        Ok(())
    }

    pub fn put_chunk_event(
        &mut self,
        room_id: &RoomId,
        at: ChunkEventPosition,
        event_id: &EventId,
    ) -> Result<(), StoreError> {
        self.wrote_of(room_id);
        self.connection
            .prepare_cached(
                "INSERT OR REPLACE INTO chunk_events(room_id, chunk_id, position, event_id)
                 VALUES (?1, ?2, ?3, ?4)",
            )?
            .execute(params![
                room_id.as_str(),
                at.chunk_id,
                at.position,
                event_id.as_str()
            ])?;
        Ok(())
    }

    pub fn remove_chunk_event(
        &mut self,
        room_id: &RoomId,
        at: ChunkEventPosition,
    ) -> Result<(), StoreError> {
        self.wrote_of(room_id);
        self.connection
            .prepare_cached(
                "DELETE FROM chunk_events WHERE room_id = ?1 AND chunk_id = ?2 AND position = ?3",
            )?
            .execute(params![room_id.as_str(), at.chunk_id, at.position])?;
        Ok(())
    }
}
