//! Global and per-room account data.

use crate::{
    ReadTx, ReplayableTx, StoreError,
    sql::{Json, json_bytes},
};
use ruma::{
    RoomId,
    events::{
        AnyGlobalAccountDataEvent, AnyRoomAccountDataEvent, GlobalAccountDataEventType,
        RoomAccountDataEventType,
    },
    serde::Raw,
};
use rusqlite::{OptionalExtension, params};

impl ReadTx<'_> {
    pub fn account_data(
        &self,
        event_type: &GlobalAccountDataEventType,
    ) -> Result<Option<Raw<AnyGlobalAccountDataEvent>>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT raw FROM account_data WHERE type = ?1")?;
        Ok(statement
            .query_row([event_type.to_string()], |row| {
                Ok(row.get::<_, Json<_>>(0)?.0)
            })
            .optional()?)
    }

    pub fn room_account_data(
        &self,
        room_id: &RoomId,
        event_type: &RoomAccountDataEventType,
    ) -> Result<Option<Raw<AnyRoomAccountDataEvent>>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT raw FROM room_account_data WHERE room_id = ?1 AND type = ?2")?;
        Ok(statement
            .query_row(params![room_id.as_str(), event_type.to_string()], |row| {
                Ok(row.get::<_, Json<_>>(0)?.0)
            })
            .optional()?)
    }
}

impl ReplayableTx<'_> {
    pub fn put_account_data(
        &mut self,
        event_type: &GlobalAccountDataEventType,
        raw: &Raw<AnyGlobalAccountDataEvent>,
    ) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("INSERT OR REPLACE INTO account_data(type, raw) VALUES (?1, ?2)")?
            .execute(params![event_type.to_string(), json_bytes(raw)])?;
        Ok(())
    }

    pub fn put_room_account_data(
        &mut self,
        room_id: &RoomId,
        event_type: &RoomAccountDataEventType,
        raw: &Raw<AnyRoomAccountDataEvent>,
    ) -> Result<(), StoreError> {
        self.wrote_of(room_id);
        self.connection
            .prepare_cached(
                "INSERT OR REPLACE INTO room_account_data(room_id, type, raw) VALUES (?1, ?2, ?3)",
            )?
            .execute(params![
                room_id.as_str(),
                event_type.to_string(),
                json_bytes(raw)
            ])?;
        Ok(())
    }
}
