//! The persistent send queue and the dependencies between its requests.

use crate::{
    DurableTx, ReadTx, StoreError,
    sql::{Parsed, Timestamp, stored_enum, stored_timestamp},
};
use ruma::{MilliSecondsSinceUnixEpoch, OwnedRoomId, OwnedTransactionId, RoomId, TransactionId};
use rusqlite::{OptionalExtension, Row, params};

stored_enum! {
    /// What a queued request does.
    pub enum SendKind {
        Message = 0,
        Edit = 1,
        Reaction = 2,
        Redaction = 3,
        PollResponse = 4,
        Upload = 5,
    }
}

stored_enum! {
    /// How far a request got, which is where a restart picks it up.
    pub enum SendStage {
        Queued = 0,
        Uploading = 1,
        Prepared = 2,
        Sending = 3,
        Sent = 4,
        /// The row's `error` says why.
        Failed = 5,
    }
}

stored_enum! {
    /// What a dependent request takes from its parent's result.
    pub enum SendDependencyKind {
        /// The ID of the event the parent sent.
        Event = 0,
        /// The URI of the media the parent uploaded.
        Upload = 1,
        /// Nothing of the parent, only that it is through.
        After = 2,
    }
}

/// One queued request. `txn_id` stays the same across retries, which is what
/// makes resending after a crash idempotent. `payload` and `error` are encoded
/// by the send queue.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SendRow {
    pub txn_id: OwnedTransactionId,
    pub room_id: OwnedRoomId,
    pub seq: i64,
    pub kind: SendKind,
    pub payload: Vec<u8>,
    pub stage: SendStage,
    pub error: Option<Vec<u8>>,
    pub queued_at: MilliSecondsSinceUnixEpoch,
}

const SEND_COLUMNS: &str = "txn_id, room_id, seq, kind, payload, stage, error, queued_at";

fn send_row(row: &Row<'_>) -> rusqlite::Result<SendRow> {
    Ok(SendRow {
        txn_id: row.get::<_, String>(0)?.into(),
        room_id: row.get::<_, Parsed<_>>(1)?.0,
        seq: row.get(2)?,
        kind: row.get(3)?,
        payload: row.get(4)?,
        stage: row.get(5)?,
        error: row.get(6)?,
        queued_at: row.get::<_, Timestamp>(7)?.0,
    })
}

impl ReadTx<'_> {
    pub fn queued_send(&self, txn_id: &TransactionId) -> Result<Option<SendRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {SEND_COLUMNS} FROM send_queue WHERE txn_id = ?1"
        ))?;
        Ok(statement
            .query_row([txn_id.as_str()], send_row)
            .optional()?)
    }

    /// The room's queue, in the order it was enqueued.
    pub fn room_sends(&self, room_id: &RoomId) -> Result<Vec<SendRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {SEND_COLUMNS} FROM send_queue WHERE room_id = ?1 ORDER BY seq"
        ))?;
        let rows = statement.query_map([room_id.as_str()], send_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// When the oldest message of the room still on its way was queued. One
    /// that failed waits for the user, and is not on its way.
    pub fn oldest_unsent_message(
        &self,
        room_id: &RoomId,
    ) -> Result<Option<MilliSecondsSinceUnixEpoch>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT MIN(queued_at) FROM send_queue
             WHERE room_id = ?1 AND kind = ?2 AND stage NOT IN (?3, ?4)",
        )?;
        let oldest = statement.query_row(
            params![
                room_id.as_str(),
                SendKind::Message,
                SendStage::Sent,
                SendStage::Failed
            ],
            |row| row.get::<_, Option<Timestamp>>(0),
        )?;
        Ok(oldest.map(|ts| ts.0))
    }

    /// Every queue of the account, for picking them up after a restart.
    pub fn all_sends(&self) -> Result<Vec<SendRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {SEND_COLUMNS} FROM send_queue ORDER BY room_id, seq"
        ))?;
        let rows = statement.query_map([], send_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The requests waiting for `parent`.
    pub fn send_dependents(
        &self,
        parent: &TransactionId,
    ) -> Result<Vec<(OwnedTransactionId, SendDependencyKind)>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT child, kind FROM send_dependencies WHERE parent = ?1")?;
        let rows = statement.query_map([parent.as_str()], |row| {
            Ok((row.get::<_, String>(0)?.into(), row.get(1)?))
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The requests `child` waits for.
    pub fn send_parents(
        &self,
        child: &TransactionId,
    ) -> Result<Vec<(OwnedTransactionId, SendDependencyKind)>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT parent, kind FROM send_dependencies WHERE child = ?1")?;
        let rows = statement.query_map([child.as_str()], |row| {
            Ok((row.get::<_, String>(0)?.into(), row.get(1)?))
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}

impl DurableTx<'_> {
    /// Adds a request at the end of its room's queue and returns its `seq`.
    pub fn enqueue_send(
        &mut self,
        txn_id: &TransactionId,
        room_id: &RoomId,
        kind: SendKind,
        payload: &[u8],
        queued_at: MilliSecondsSinceUnixEpoch,
    ) -> Result<i64, StoreError> {
        let seq = self
            .connection
            .prepare_cached("SELECT COALESCE(MAX(seq), 0) + 1 FROM send_queue WHERE room_id = ?1")?
            .query_row([room_id.as_str()], |row| row.get(0))?;
        self.put_send(&SendRow {
            txn_id: txn_id.to_owned(),
            room_id: room_id.to_owned(),
            seq,
            kind,
            payload: payload.to_vec(),
            stage: SendStage::Queued,
            error: None,
            queued_at,
        })?;
        Ok(seq)
    }

    /// Writes back a row the queue read and changed, at the `seq` it had, or
    /// stores it whole if there is none of its `txn_id`. A place in the queue
    /// that another request holds is a [`StoreError::Constraint`]: that
    /// request stays where it is.
    pub fn put_send(&mut self, send: &SendRow) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(&format!(
                "INSERT INTO send_queue({SEND_COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(txn_id) DO UPDATE SET
                    room_id = excluded.room_id,
                    seq = excluded.seq,
                    kind = excluded.kind,
                    payload = excluded.payload,
                    stage = excluded.stage,
                    error = excluded.error,
                    queued_at = excluded.queued_at"
            ))?
            .execute(params![
                send.txn_id.as_str(),
                send.room_id.as_str(),
                send.seq,
                send.kind,
                send.payload,
                send.stage,
                send.error,
                stored_timestamp(send.queued_at),
            ])?;
        Ok(())
    }

    /// Moves a request to `stage`. `error` replaces what the row had, so
    /// leaving `Failed` clears the failure.
    pub fn set_send_stage(
        &mut self,
        txn_id: &TransactionId,
        stage: SendStage,
        error: Option<&[u8]>,
    ) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("UPDATE send_queue SET stage = ?2, error = ?3 WHERE txn_id = ?1")?
            .execute(params![txn_id.as_str(), stage, error])?;
        Ok(())
    }

    /// Takes a request out of the queue with the dependency edges touching it.
    pub fn remove_send(&mut self, txn_id: &TransactionId) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("DELETE FROM send_queue WHERE txn_id = ?1")?
            .execute([txn_id.as_str()])?;
        self.connection
            .prepare_cached("DELETE FROM send_dependencies WHERE parent = ?1 OR child = ?1")?
            .execute([txn_id.as_str()])?;
        Ok(())
    }

    pub fn add_send_dependency(
        &mut self,
        parent: &TransactionId,
        child: &TransactionId,
        kind: SendDependencyKind,
    ) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(
                "INSERT OR REPLACE INTO send_dependencies(parent, child, kind) VALUES (?1, ?2, ?3)",
            )?
            .execute(params![parent.as_str(), child.as_str(), kind])?;
        Ok(())
    }

    pub fn remove_send_dependency(
        &mut self,
        parent: &TransactionId,
        child: &TransactionId,
    ) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("DELETE FROM send_dependencies WHERE parent = ?1 AND child = ?2")?
            .execute([parent.as_str(), child.as_str()])?;
        Ok(())
    }

    pub(crate) fn remove_room_sends(&mut self, room_id: &RoomId) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(
                "DELETE FROM send_dependencies
                 WHERE parent IN (SELECT txn_id FROM send_queue WHERE room_id = ?1)
                    OR child IN (SELECT txn_id FROM send_queue WHERE room_id = ?1)",
            )?
            .execute([room_id.as_str()])?;
        self.connection
            .prepare_cached("DELETE FROM send_queue WHERE room_id = ?1")?
            .execute([room_id.as_str()])?;
        Ok(())
    }
}
