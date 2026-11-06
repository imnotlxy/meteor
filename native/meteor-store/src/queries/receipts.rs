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

/// A read the user made that the server has yet to hear of, kept with its
/// local echo so that a process dying in between still sends it. Without an
/// event only the unread mark is left to clear.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingReadRow {
    pub room_id: OwnedRoomId,
    pub event_id: Option<OwnedEventId>,
    pub receipt_type: String,
    pub clears_mark: bool,
    /// What the echo goes back to if the server won't take the receipt.
    pub echo_before: Option<OwnedEventId>,
}

const PENDING_READ_COLUMNS: &str = "room_id, event_id, receipt_type, clears_mark, echo_before";

fn pending_read_row(row: &Row<'_>) -> rusqlite::Result<PendingReadRow> {
    Ok(PendingReadRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        event_id: row.get::<_, Option<Parsed<_>>>(1)?.map(|event| event.0),
        receipt_type: row.get(2)?,
        clears_mark: row.get(3)?,
        echo_before: row.get::<_, Option<Parsed<_>>>(4)?.map(|event| event.0),
    })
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
    pub fn pending_read(&self, room_id: &RoomId) -> Result<Option<PendingReadRow>, StoreError> {
        Ok(self
            .connection
            .prepare_cached(&format!(
                "SELECT {PENDING_READ_COLUMNS} FROM pending_reads WHERE room_id = ?1"
            ))?
            .query_row([room_id.as_str()], pending_read_row)
            .optional()?)
    }

    pub fn pending_reads(&self) -> Result<Vec<PendingReadRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {PENDING_READ_COLUMNS} FROM pending_reads ORDER BY room_id"
        ))?;
        let rows = statement.query_map([], pending_read_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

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
    pub fn put_pending_read(&mut self, read: &PendingReadRow) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(&format!(
                "INSERT OR REPLACE INTO pending_reads({PENDING_READ_COLUMNS})
                 VALUES (?1, ?2, ?3, ?4, ?5)"
            ))?
            .execute(params![
                read.room_id.as_str(),
                read.event_id.as_ref().map(|event| event.as_str()),
                read.receipt_type,
                read.clears_mark,
                read.echo_before.as_ref().map(|event| event.as_str()),
            ])?;
        Ok(())
    }

    pub fn remove_pending_read(&mut self, room_id: &RoomId) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("DELETE FROM pending_reads WHERE room_id = ?1")?
            .execute([room_id.as_str()])?;
        Ok(())
    }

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
