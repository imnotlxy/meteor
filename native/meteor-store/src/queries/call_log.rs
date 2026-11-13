//! The calls of every room in one list, drawn from each room's events of
//! calls by `meteor_matrix`, with what the user did to them on this device:
//! hidden from the list, or seen while missed.

use crate::{
    DurableTx, ReadTx, ReplayableTx, StoreError,
    sql::{Parsed, Timestamp, stored_enum, stored_timestamp},
};
use ruma::{EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId};
use rusqlite::{Row, params};
use std::collections::BTreeMap;

stored_enum! {
    /// How a call went for the user.
    pub enum CallLogOutcome {
        Ended = 0,
        Missed = 1,
        Declined = 2,
        DeclinedByOthers = 3,
        NoAnswer = 4,
    }
}

stored_enum! {
    pub enum CallLogIntent {
        Audio = 0,
        Video = 1,
    }
}

/// One call of a room.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CallLogRow {
    pub room_id: OwnedRoomId,
    /// The first event of the call, where its timeline shows it.
    pub anchor: OwnedEventId,
    pub started_at: MilliSecondsSinceUnixEpoch,
    pub ended_at: Option<MilliSecondsSinceUnixEpoch>,
    pub started_by: OwnedUserId,
    pub intent: Option<CallLogIntent>,
    pub outcome: CallLogOutcome,
    pub is_open: bool,
    /// In the order they first joined.
    pub participants: Vec<OwnedUserId>,
    pub decliners: Vec<OwnedUserId>,
    /// Only read: writing the calls of a room keeps what the user did.
    pub hidden: bool,
    pub seen: bool,
}

/// Where a page of the call log ends, the newest first.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CallLogPosition {
    pub started_at: MilliSecondsSinceUnixEpoch,
    pub room_id: OwnedRoomId,
    pub anchor: OwnedEventId,
}

impl CallLogRow {
    pub fn position(&self) -> CallLogPosition {
        CallLogPosition {
            started_at: self.started_at,
            room_id: self.room_id.clone(),
            anchor: self.anchor.clone(),
        }
    }
}

/// Which calls a page of the call log holds.
#[derive(Debug, Clone, Default)]
pub struct CallLogFilter {
    pub missed_only: bool,
    /// Only the calls of these rooms, or that these users started or were
    /// in; `None` for every call.
    pub matching: Option<(Vec<OwnedRoomId>, Vec<OwnedUserId>)>,
}

/// The memberships of calls, of MatrixRTC and from before it.
const CALL_MEMBER_TYPES: &str =
    "('org.matrix.msc4143.rtc.member', 'm.rtc.member', 'org.matrix.msc3401.call.member')";

const COLUMNS: &str = "room_id, anchor, started_at, ended_at, started_by, intent, outcome,
    is_open, participants, decliners, hidden, seen";

fn user_ids(json: String) -> rusqlite::Result<Vec<OwnedUserId>> {
    serde_json::from_str(&json).map_err(|error| {
        rusqlite::Error::FromSqlConversionFailure(0, rusqlite::types::Type::Text, Box::new(error))
    })
}

fn call_log_row(row: &Row<'_>) -> rusqlite::Result<CallLogRow> {
    Ok(CallLogRow {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        anchor: row.get::<_, Parsed<_>>(1)?.0,
        started_at: row.get::<_, Timestamp>(2)?.0,
        ended_at: row.get::<_, Option<Timestamp>>(3)?.map(|ts| ts.0),
        started_by: row.get::<_, Parsed<_>>(4)?.0,
        intent: row.get(5)?,
        outcome: row.get(6)?,
        is_open: row.get(7)?,
        participants: user_ids(row.get(8)?)?,
        decliners: user_ids(row.get(9)?)?,
        hidden: row.get(10)?,
        seen: row.get(11)?,
    })
}

fn json_ids<T: AsRef<str>>(ids: &[T]) -> String {
    serde_json::Value::from(ids.iter().map(AsRef::as_ref).collect::<Vec<_>>()).to_string()
}

impl ReadTx<'_> {
    /// The calls of joined rooms not hidden, the newest first, from before
    /// `before` on.
    pub fn call_log_page(
        &self,
        before: Option<&CallLogPosition>,
        limit: u32,
        filter: &CallLogFilter,
    ) -> Result<Vec<CallLogRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {COLUMNS} FROM call_log
             WHERE NOT hidden
                AND room_id IN (SELECT room_id FROM rooms WHERE membership = 'join')
                AND (?1 IS NULL OR (started_at, room_id, anchor) < (?1, ?2, ?3))
                AND (NOT ?4 OR (outcome = 1 AND NOT is_open))
                AND (?5 IS NULL
                    OR room_id IN (SELECT value FROM json_each(?5))
                    OR started_by IN (SELECT value FROM json_each(?6))
                    OR EXISTS (SELECT 1 FROM json_each(call_log.participants) AS participant
                        WHERE participant.value IN (SELECT value FROM json_each(?6))))
             ORDER BY started_at DESC, room_id DESC, anchor DESC LIMIT ?7"
        ))?;
        let (rooms, users) = match &filter.matching {
            Some((rooms, users)) => (Some(json_ids(rooms)), json_ids(users)),
            None => (None, "[]".to_owned()),
        };
        let rows = statement.query_map(
            params![
                before.map(|position| stored_timestamp(position.started_at)),
                before.map(|position| position.room_id.as_str()),
                before.map(|position| position.anchor.as_str()),
                filter.missed_only,
                rooms,
                users,
                limit,
            ],
            call_log_row,
        )?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The calls of `room_id`, hidden ones too.
    pub fn room_calls(&self, room_id: &RoomId) -> Result<Vec<CallLogRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {COLUMNS} FROM call_log WHERE room_id = ?1 ORDER BY started_at"
        ))?;
        let rows = statement.query_map([room_id.as_str()], call_log_row)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The joined rooms with memberships of calls in their state or among
    /// their sticky events still sticky at `now`: where a call may go on.
    pub fn rooms_with_call_members(
        &self,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Result<Vec<OwnedRoomId>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT room_id FROM rooms WHERE membership = 'join' AND (
                EXISTS (SELECT 1 FROM room_state WHERE room_state.room_id = rooms.room_id
                    AND type IN {CALL_MEMBER_TYPES})
                OR EXISTS (SELECT 1 FROM sticky_events
                    WHERE sticky_events.room_id = rooms.room_id
                        AND event_type IN {CALL_MEMBER_TYPES} AND expires_at > ?1))"
        ))?;
        let rows = statement.query_map([stored_timestamp(now)], |row| {
            Ok(row.get::<_, Parsed<_>>(0)?.0)
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The rooms the call log has calls of.
    pub fn rooms_in_call_log(&self) -> Result<Vec<OwnedRoomId>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached("SELECT DISTINCT room_id FROM call_log")?;
        let rows = statement.query_map([], |row| Ok(row.get::<_, Parsed<_>>(0)?.0))?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// How many missed calls of joined rooms that started from `since` on the
    /// user has neither seen nor hidden.
    pub fn unseen_missed_calls(
        &self,
        since: MilliSecondsSinceUnixEpoch,
    ) -> Result<u64, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT count(*) FROM call_log
             WHERE outcome = 1 AND NOT is_open AND NOT seen AND NOT hidden
                AND started_at >= ?1
                AND room_id IN (SELECT room_id FROM rooms WHERE membership = 'join')",
        )?;
        let count: i64 = statement.query_row([stored_timestamp(since)], |row| row.get(0))?;
        Ok(u64::try_from(count).unwrap_or(0))
    }
}

/// Of the calls a room had, the one `call` is drawn anew from: the one whose
/// start it now covers, as when history brought an earlier start of it.
fn earlier_form<'a>(call: &CallLogRow, gone: &'a [CallLogRow]) -> Option<&'a CallLogRow> {
    gone.iter().find(|old| {
        old.started_at >= call.started_at
            && call
                .ended_at
                .is_none_or(|ended_at| old.started_at <= ended_at)
    })
}

impl ReplayableTx<'_> {
    /// Puts `calls` in place of the calls of `room_id`, keeping what the
    /// user did to each. Returns whether the room's calls read differently.
    pub fn replace_room_calls(
        &mut self,
        room_id: &RoomId,
        calls: &[CallLogRow],
    ) -> Result<bool, StoreError> {
        let mut known: BTreeMap<OwnedEventId, CallLogRow> = self
            .room_calls(room_id)?
            .into_iter()
            .map(|row| (row.anchor.clone(), row))
            .collect();
        let gone: Vec<CallLogRow> = known
            .values()
            .filter(|row| !calls.iter().any(|call| call.anchor == row.anchor))
            .cloned()
            .collect();
        let mut changed = !gone.is_empty();
        for row in &gone {
            self.connection
                .prepare_cached("DELETE FROM call_log WHERE room_id = ?1 AND anchor = ?2")?
                .execute(params![room_id.as_str(), row.anchor.as_str()])?;
        }
        for call in calls {
            let (hidden, seen) = match known.remove(&call.anchor) {
                Some(old) => {
                    let unchanged = CallLogRow {
                        hidden: old.hidden,
                        seen: old.seen,
                        ..call.clone()
                    };
                    if unchanged == old {
                        continue;
                    }
                    (old.hidden, old.seen)
                }
                None => {
                    earlier_form(call, &gone).map_or((false, false), |old| (old.hidden, old.seen))
                }
            };
            changed = true;
            self.connection
                .prepare_cached(&format!(
                    "INSERT OR REPLACE INTO call_log({COLUMNS})
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)"
                ))?
                .execute(params![
                    room_id.as_str(),
                    call.anchor.as_str(),
                    stored_timestamp(call.started_at),
                    call.ended_at.map(stored_timestamp),
                    call.started_by.as_str(),
                    call.intent,
                    call.outcome,
                    call.is_open,
                    json_ids(&call.participants),
                    json_ids(&call.decliners),
                    hidden,
                    seen,
                ])?;
        }
        Ok(changed)
    }
}

impl DurableTx<'_> {
    /// Takes the call out of the list on this device. Returns whether it was
    /// there.
    pub fn hide_call(&mut self, room_id: &RoomId, anchor: &EventId) -> Result<bool, StoreError> {
        Ok(self
            .connection
            .prepare_cached("UPDATE call_log SET hidden = 1 WHERE room_id = ?1 AND anchor = ?2")?
            .execute(params![room_id.as_str(), anchor.as_str()])?
            > 0)
    }

    /// The user saw every missed call there is. Returns whether any was
    /// unseen.
    pub fn mark_missed_calls_seen(&mut self) -> Result<bool, StoreError> {
        Ok(self
            .connection
            .prepare_cached(
                "UPDATE call_log SET seen = 1 WHERE outcome = 1 AND NOT is_open AND NOT seen",
            )?
            .execute([])?
            > 0)
    }
}
