//! Sticky events, kept until they expire.

use crate::{
    ReadTx, ReplayableTx, StoreError,
    sql::{Count, Json, Parsed, Timestamp, json_bytes, stored_count, stored_timestamp},
};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId,
    events::AnySyncTimelineEvent, serde::Raw,
};
use rusqlite::{Row, params};

#[derive(Debug, Clone)]
pub struct StickyEventRow {
    pub room_id: OwnedRoomId,
    pub event_id: OwnedEventId,
    pub sender: OwnedUserId,
    /// Of [`Self::clear`] once there is one.
    pub event_type: String,
    pub sticky_key: Option<String>,
    pub origin_server_ts: MilliSecondsSinceUnixEpoch,
    pub duration_ms: u64,
    pub expires_at: MilliSecondsSinceUnixEpoch,
    pub raw: Raw<AnySyncTimelineEvent>,
    /// The decrypted event, for an encrypted one that could be decrypted.
    pub clear: Option<Raw<AnySyncTimelineEvent>>,
}

const COLUMNS: &str = "room_id, event_id, sender, event_type, sticky_key, origin_server_ts, \
                       duration_ms, expires_at, raw, clear";

fn sticky_row(row: &Row<'_>) -> rusqlite::Result<StickyEventRow> {
    Ok(StickyEventRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        event_id: row.get::<_, Parsed<_>>(1)?.0,
        sender: row.get::<_, Parsed<_>>(2)?.0,
        event_type: row.get(3)?,
        sticky_key: row.get(4)?,
        origin_server_ts: row.get::<_, Timestamp>(5)?.0,
        duration_ms: row.get::<_, Count>(6)?.0,
        expires_at: row.get::<_, Timestamp>(7)?.0,
        raw: row.get::<_, Json<_>>(8)?.0,
        clear: row.get::<_, Option<Json<_>>>(9)?.map(|clear| clear.0),
    })
}

impl ReadTx<'_> {
    /// The room's sticky events that are still sticky at `now`.
    pub fn sticky_events(
        &self,
        room_id: &RoomId,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Result<Vec<StickyEventRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {COLUMNS} FROM sticky_events WHERE room_id = ?1 AND expires_at > ?2
             ORDER BY event_id"
        ))?;
        let rows =
            statement.query_map(params![room_id.as_str(), stored_timestamp(now)], sticky_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The encrypted sticky events of all rooms not decrypted yet that are
    /// still sticky at `now`.
    pub fn undecrypted_sticky_events(
        &self,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Result<Vec<StickyEventRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {COLUMNS} FROM sticky_events
             WHERE event_type = 'm.room.encrypted' AND clear IS NULL AND expires_at > ?1
             ORDER BY room_id, event_id"
        ))?;
        let rows = statement.query_map([stored_timestamp(now)], sticky_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}

impl ReplayableTx<'_> {
    /// Keeps what is stored of an event that comes again, as a timeline and
    /// the sticky events of a later response may both bring it. Whether the
    /// event is new.
    pub fn put_sticky_event(&mut self, row: &StickyEventRow) -> Result<bool, StoreError> {
        let inserted = self
            .connection
            .prepare_cached(&format!(
                "INSERT INTO sticky_events({COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
                 ON CONFLICT(room_id, event_id) DO NOTHING"
            ))?
            .execute(params![
                row.room_id.as_str(),
                row.event_id.as_str(),
                row.sender.as_str(),
                row.event_type,
                row.sticky_key,
                stored_timestamp(row.origin_server_ts),
                stored_count(row.duration_ms),
                stored_timestamp(row.expires_at),
                json_bytes(&row.raw),
                row.clear.as_ref().map(json_bytes),
            ])?;
        Ok(inserted > 0)
    }

    /// Records what decrypting an encrypted sticky event revealed.
    pub fn put_clear_sticky_event(
        &mut self,
        room_id: &RoomId,
        event_id: &EventId,
        event_type: &str,
        sticky_key: Option<&str>,
        clear: &Raw<AnySyncTimelineEvent>,
    ) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(
                "UPDATE sticky_events SET event_type = ?3, sticky_key = ?4, clear = ?5
                 WHERE room_id = ?1 AND event_id = ?2",
            )?
            .execute(params![
                room_id.as_str(),
                event_id.as_str(),
                event_type,
                sticky_key,
                json_bytes(clear),
            ])?;
        Ok(())
    }

    /// A redacted event is sticky no more.
    pub fn remove_sticky_event(
        &mut self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<bool, StoreError> {
        let removed = self
            .connection
            .prepare_cached("DELETE FROM sticky_events WHERE room_id = ?1 AND event_id = ?2")?
            .execute(params![room_id.as_str(), event_id.as_str()])?;
        Ok(removed > 0)
    }

    pub fn remove_expired_sticky_events(
        &mut self,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("DELETE FROM sticky_events WHERE expires_at <= ?1")?
            .execute([stored_timestamp(now)])?;
        Ok(())
    }
}
