//! Room state, and the stripped state of invites and knocks.

use crate::{
    ReadTx, ReplayableTx, StoreError,
    sql::{Json, Parsed, json_bytes},
};
use ruma::{
    OwnedEventId, OwnedRoomId, RoomId,
    events::{AnyStrippedStateEvent, AnySyncStateEvent, StateEventType},
    serde::Raw,
};
use rusqlite::{OptionalExtension, Row, params};

#[derive(Debug, Clone)]
pub struct StateRow {
    pub room_id: OwnedRoomId,
    pub event_type: StateEventType,
    pub state_key: String,
    pub event_id: OwnedEventId,
    pub raw: Raw<AnySyncStateEvent>,
}

#[derive(Debug, Clone)]
pub struct StrippedStateRow {
    pub room_id: OwnedRoomId,
    pub event_type: StateEventType,
    pub state_key: String,
    pub raw: Raw<AnyStrippedStateEvent>,
}

const STATE_COLUMNS: &str = "room_id, type, state_key, event_id, raw";
const STRIPPED_COLUMNS: &str = "room_id, type, state_key, raw";

fn state_row(row: &Row<'_>) -> rusqlite::Result<StateRow> {
    Ok(StateRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        event_type: row.get::<_, String>(1)?.into(),
        state_key: row.get(2)?,
        event_id: row.get::<_, Parsed<_>>(3)?.0,
        raw: row.get::<_, Json<_>>(4)?.0,
    })
}

fn stripped_row(row: &Row<'_>) -> rusqlite::Result<StrippedStateRow> {
    Ok(StrippedStateRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        event_type: row.get::<_, String>(1)?.into(),
        state_key: row.get(2)?,
        raw: row.get::<_, Json<_>>(3)?.0,
    })
}

impl ReadTx<'_> {
    pub fn state_event(
        &self,
        room_id: &RoomId,
        event_type: &StateEventType,
        state_key: &str,
    ) -> Result<Option<StateRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {STATE_COLUMNS} FROM room_state
             WHERE room_id = ?1 AND type = ?2 AND state_key = ?3"
        ))?;
        Ok(statement
            .query_row(
                params![room_id.as_str(), event_type.to_string(), state_key],
                state_row,
            )
            .optional()?)
    }

    pub fn state_events_of_type(
        &self,
        room_id: &RoomId,
        event_type: &StateEventType,
    ) -> Result<Vec<StateRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {STATE_COLUMNS} FROM room_state WHERE room_id = ?1 AND type = ?2"
        ))?;
        let rows =
            statement.query_map(params![room_id.as_str(), event_type.to_string()], state_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn room_state(&self, room_id: &RoomId) -> Result<Vec<StateRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {STATE_COLUMNS} FROM room_state WHERE room_id = ?1"
        ))?;
        let rows = statement.query_map([room_id.as_str()], state_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// Every membership of calls the room's state brought, by event: what
    /// the call log is drawn from besides the timeline.
    pub fn call_state_events(
        &self,
        room_id: &RoomId,
    ) -> Result<Vec<(OwnedEventId, Raw<AnySyncStateEvent>)>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT event_id, raw FROM call_state_events WHERE room_id = ?1")?;
        let rows = statement.query_map([room_id.as_str()], |row| {
            Ok((row.get::<_, Parsed<_>>(0)?.0, row.get::<_, Json<_>>(1)?.0))
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn stripped_state(&self, room_id: &RoomId) -> Result<Vec<StrippedStateRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {STRIPPED_COLUMNS} FROM stripped_state WHERE room_id = ?1"
        ))?;
        let rows = statement.query_map([room_id.as_str()], stripped_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}

impl ReplayableTx<'_> {
    pub fn put_state_event(&mut self, state: &StateRow) -> Result<(), StoreError> {
        self.wrote_of(&state.room_id);
        self.connection
            .prepare_cached(&format!(
                "INSERT OR REPLACE INTO room_state({STATE_COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5)"
            ))?
            .execute(params![
                state.room_id.as_str(),
                state.event_type.to_string(),
                state.state_key,
                state.event_id.as_str(),
                json_bytes(&state.raw),
            ])?;
        Ok(())
    }

    /// Keeps a membership of calls the room's state brought, which the
    /// state itself keeps only until the next of its key.
    pub fn keep_call_state_event(&mut self, state: &StateRow) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(
                "INSERT OR REPLACE INTO call_state_events(room_id, event_id, raw)
                 VALUES (?1, ?2, ?3)",
            )?
            .execute(params![
                state.room_id.as_str(),
                state.event_id.as_str(),
                json_bytes(&state.raw),
            ])?;
        Ok(())
    }

    pub fn put_stripped_state(&mut self, state: &StrippedStateRow) -> Result<(), StoreError> {
        self.wrote_of(&state.room_id);
        self.connection
            .prepare_cached(&format!(
                "INSERT OR REPLACE INTO stripped_state({STRIPPED_COLUMNS}) VALUES (?1, ?2, ?3, ?4)"
            ))?
            .execute(params![
                state.room_id.as_str(),
                state.event_type.to_string(),
                state.state_key,
                json_bytes(&state.raw),
            ])?;
        Ok(())
    }

    /// Drops a state event a whole answer of the server proved gone.
    pub fn remove_state_event(
        &mut self,
        room_id: &RoomId,
        event_type: &StateEventType,
        state_key: &str,
    ) -> Result<bool, StoreError> {
        self.wrote_of(room_id);
        let removed = self
            .connection
            .prepare_cached(
                "DELETE FROM room_state WHERE room_id = ?1 AND type = ?2 AND state_key = ?3",
            )?
            .execute(params![room_id.as_str(), event_type.to_string(), state_key])?;
        Ok(removed > 0)
    }

    /// Drops an invite's stripped state, once the room is joined or gone.
    pub fn clear_stripped_state(&mut self, room_id: &RoomId) -> Result<(), StoreError> {
        self.wrote_of(room_id);
        self.connection
            .prepare_cached("DELETE FROM stripped_state WHERE room_id = ?1")?
            .execute([room_id.as_str()])?;
        Ok(())
    }
}
