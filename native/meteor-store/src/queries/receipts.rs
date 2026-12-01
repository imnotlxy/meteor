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
    /// The `m.fully_read` marker moves along, in the one request that takes
    /// both, which unlike a receipt of the main timeline takes any event.
    pub sets_fully_read: bool,
}

const PENDING_READ_COLUMNS: &str =
    "room_id, event_id, receipt_type, clears_mark, echo_before, sets_fully_read";

fn pending_read_row(row: &Row<'_>) -> rusqlite::Result<PendingReadRow> {
    Ok(PendingReadRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        event_id: row.get::<_, Option<Parsed<_>>>(1)?.map(|event| event.0),
        receipt_type: row.get(2)?,
        clears_mark: row.get(3)?,
        echo_before: row.get::<_, Option<Parsed<_>>>(4)?.map(|event| event.0),
        sets_fully_read: row.get(5)?,
    })
}

/// The part of a room's read progress that has not reached the server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingReadProgressRow {
    pub room_id: OwnedRoomId,
    pub fully_read: Option<OwnedEventId>,
    pub read: Option<OwnedEventId>,
    /// The room counts as read once this is sent, if it still is the newest.
    pub settles_at: Option<OwnedEventId>,
}

const PENDING_READ_PROGRESS_COLUMNS: &str = "room_id, fully_read, read, settles_at";

fn pending_read_progress_row(row: &Row<'_>) -> rusqlite::Result<PendingReadProgressRow> {
    Ok(PendingReadProgressRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        fully_read: row.get::<_, Option<Parsed<_>>>(1)?.map(|event| event.0),
        read: row.get::<_, Option<Parsed<_>>>(2)?.map(|event| event.0),
        settles_at: row.get::<_, Option<Parsed<_>>>(3)?.map(|event| event.0),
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

    pub fn pending_read_progress(
        &self,
        room_id: &RoomId,
    ) -> Result<Option<PendingReadProgressRow>, StoreError> {
        Ok(self
            .connection
            .prepare_cached(&format!(
                "SELECT {PENDING_READ_PROGRESS_COLUMNS} FROM pending_read_progress
                 WHERE room_id = ?1"
            ))?
            .query_row([room_id.as_str()], pending_read_progress_row)
            .optional()?)
    }

    pub fn all_pending_read_progress(&self) -> Result<Vec<PendingReadProgressRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {PENDING_READ_PROGRESS_COLUMNS} FROM pending_read_progress ORDER BY room_id"
        ))?;
        let rows = statement.query_map([], pending_read_progress_row)?;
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
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)"
            ))?
            .execute(params![
                read.room_id.as_str(),
                read.event_id.as_ref().map(|event| event.as_str()),
                read.receipt_type,
                read.clears_mark,
                read.echo_before.as_ref().map(|event| event.as_str()),
                read.sets_fully_read,
            ])?;
        Ok(())
    }

    pub fn remove_pending_read(&mut self, room_id: &RoomId) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("DELETE FROM pending_reads WHERE room_id = ?1")?
            .execute([room_id.as_str()])?;
        Ok(())
    }

    pub fn put_pending_read_progress(
        &mut self,
        progress: &PendingReadProgressRow,
    ) -> Result<(), StoreError> {
        let event = |event: &Option<OwnedEventId>| event.as_ref().map(|id| id.to_string());
        self.connection
            .prepare_cached(&format!(
                "INSERT OR REPLACE INTO pending_read_progress({PENDING_READ_PROGRESS_COLUMNS})
                 VALUES (?1, ?2, ?3, ?4)"
            ))?
            .execute(params![
                progress.room_id.as_str(),
                event(&progress.fully_read),
                event(&progress.read),
                event(&progress.settles_at),
            ])?;
        Ok(())
    }

    pub fn remove_pending_read_progress(&mut self, room_id: &RoomId) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("DELETE FROM pending_read_progress WHERE room_id = ?1")?
            .execute([room_id.as_str()])?;
        Ok(())
    }

    pub fn put_receipt(&mut self, receipt: &ReceiptRow) -> Result<(), StoreError> {
        self.wrote_of(&receipt.room_id);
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
