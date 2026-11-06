//! Read receipts.

use crate::{
    ReadTx, ReplayableTx, StoreError,
    sql::{Parsed, Timestamp, stored_timestamp},
};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UserId,
    events::receipt::{ReceiptThread, ReceiptType},
};
use rusqlite::{OptionalExtension, Row, params};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReceiptRow {
    pub room_id: OwnedRoomId,
    pub thread: ReceiptThread,
    pub receipt_type: ReceiptType,
    pub user_id: OwnedUserId,
    pub event_id: OwnedEventId,
    pub ts: Option<MilliSecondsSinceUnixEpoch>,
}

const RECEIPT_COLUMNS: &str = "room_id, thread, receipt_type, user_id, event_id, ts";

fn thread_key(thread: &ReceiptThread) -> &str {
    thread.as_str().unwrap_or_default()
}

fn receipt_row(row: &Row<'_>) -> rusqlite::Result<ReceiptRow> {
    let thread = row.get::<_, String>(1)?;
    let thread =
        ReceiptThread::try_from((!thread.is_empty()).then_some(thread)).map_err(|error| {
            rusqlite::Error::FromSqlConversionFailure(
                1,
                rusqlite::types::Type::Text,
                Box::new(error),
            )
        })?;
    Ok(ReceiptRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        thread,
        receipt_type: row.get::<_, String>(2)?.into(),
        user_id: row.get::<_, Parsed<_>>(3)?.0,
        event_id: row.get::<_, Parsed<_>>(4)?.0,
        ts: row.get::<_, Option<Timestamp>>(5)?.map(|ts| ts.0),
    })
}

impl ReadTx<'_> {
    pub fn receipt(
        &self,
        room_id: &RoomId,
        thread: &ReceiptThread,
        receipt_type: &ReceiptType,
        user_id: &UserId,
    ) -> Result<Option<ReceiptRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {RECEIPT_COLUMNS} FROM receipts
             WHERE room_id = ?1 AND thread = ?2 AND receipt_type = ?3 AND user_id = ?4"
        ))?;
        Ok(statement
            .query_row(
                params![
                    room_id.as_str(),
                    thread_key(thread),
                    receipt_type.as_str(),
                    user_id.as_str()
                ],
                receipt_row,
            )
            .optional()?)
    }

    pub fn room_receipts(&self, room_id: &RoomId) -> Result<Vec<ReceiptRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {RECEIPT_COLUMNS} FROM receipts WHERE room_id = ?1"
        ))?;
        let rows = statement.query_map([room_id.as_str()], receipt_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn receipts_on_event(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Vec<ReceiptRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {RECEIPT_COLUMNS} FROM receipts WHERE room_id = ?1 AND event_id = ?2"
        ))?;
        let rows =
            statement.query_map(params![room_id.as_str(), event_id.as_str()], receipt_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}

impl ReplayableTx<'_> {
    pub fn put_receipt(&mut self, receipt: &ReceiptRow) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(&format!(
                "INSERT OR REPLACE INTO receipts({RECEIPT_COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5, ?6)"
            ))?
            .execute(params![
                receipt.room_id.as_str(),
                thread_key(&receipt.thread),
                receipt.receipt_type.as_str(),
                receipt.user_id.as_str(),
                receipt.event_id.as_str(),
                receipt.ts.map(stored_timestamp),
            ])?;
        Ok(())
    }
}
