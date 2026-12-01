//! Event bodies, deduplicated per room. Their order lives in `chunks`.

use crate::{
    ReadTx, ReplayableTx, StoreError,
    sql::{Json, Parsed, Timestamp, json_bytes, stored_timestamp},
};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UserId,
    events::{AnySyncTimelineEvent, TimelineEventType, relation::RelationType},
    serde::Raw,
};
use rusqlite::{OptionalExtension, Row, params};
use std::collections::BTreeSet;

/// One event as the server sent it, and what decrypting it produced.
/// `encryption_info` is encoded by the timeline; `push_actions` is only set on
/// a redacted event, with what the push rules said of it before.
#[derive(Debug, Clone)]
pub struct StoredEvent {
    pub room_id: OwnedRoomId,
    pub event_id: OwnedEventId,
    pub sender: OwnedUserId,
    pub ts: MilliSecondsSinceUnixEpoch,
    pub event_type: TimelineEventType,
    pub raw: Raw<AnySyncTimelineEvent>,
    pub decrypted: Option<Raw<AnySyncTimelineEvent>>,
    /// The Megolm session whose key is missing; `None` once decrypted.
    pub utd_session_id: Option<String>,
    pub encryption_info: Option<Vec<u8>>,
    pub relates_to: Option<OwnedEventId>,
    pub rel_type: Option<RelationType>,
    pub thread_root: Option<OwnedEventId>,
    pub push_actions: Option<Vec<u8>>,
    /// `raw` is the copy a redaction left. There is no way back from it.
    pub redacted: bool,
}

const EVENT_COLUMNS: &str = "room_id, event_id, sender, ts, type, raw, decrypted, utd_session_id,
    encryption_info, relates_to, rel_type, thread_root, push_actions, redacted";

const POSITION_COLUMN: usize = 14;

pub(crate) fn chunk_page_sql() -> String {
    let columns = EVENT_COLUMNS
        .split(',')
        .map(|column| format!("events.{}", column.trim()))
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "SELECT {columns}, chunk_events.position FROM chunk_events
         JOIN events ON events.room_id = chunk_events.room_id
            AND events.event_id = chunk_events.event_id
         WHERE chunk_events.room_id = ?1 AND chunk_events.chunk_id = ?2
            AND chunk_events.position < ?3
         ORDER BY chunk_events.position DESC LIMIT ?4"
    )
}

/// Repeats the condition of the `events_calls` index word for word, as
/// SQLite only uses a partial index for a query that names its condition.
pub(crate) const CALL_EVENTS: &str = "(type IN ('org.matrix.msc4143.rtc.member', 'm.rtc.member',
        'org.matrix.msc3401.call.member', 'org.matrix.msc4075.rtc.notification',
        'm.rtc.invite', 'org.matrix.msc4310.rtc.decline', 'm.rtc.decline')
    OR clear_type IN ('org.matrix.msc4143.rtc.member', 'm.rtc.member',
        'org.matrix.msc3401.call.member', 'org.matrix.msc4075.rtc.notification',
        'm.rtc.invite', 'org.matrix.msc4310.rtc.decline', 'm.rtc.decline'))";

pub(crate) fn call_events_sql() -> String {
    format!(
        "SELECT {EVENT_COLUMNS} FROM events
         WHERE room_id = ?1 AND {CALL_EVENTS} AND NOT redacted ORDER BY ts"
    )
}

pub(crate) fn rooms_with_call_events_sql() -> String {
    format!("SELECT DISTINCT room_id FROM events WHERE {CALL_EVENTS}")
}

pub(crate) fn events_missing_session_sql() -> String {
    format!("SELECT {EVENT_COLUMNS} FROM events WHERE room_id = ?1 AND utd_session_id = ?2")
}

pub(crate) fn related_events_sql() -> String {
    format!(
        "SELECT {EVENT_COLUMNS} FROM events
         WHERE room_id = ?1 AND relates_to = ?2 AND (?3 IS NULL OR rel_type = ?3)"
    )
}

fn event_columns_of_events() -> String {
    EVENT_COLUMNS
        .split(',')
        .map(|column| format!("events.{}", column.trim()))
        .collect::<Vec<_>>()
        .join(", ")
}

/// `?2` is a JSON array of event IDs, as for the other lookups of many.
/// `CROSS JOIN` has SQLite walk the IDs and look up each: left to choose, it
/// may walk the room's events instead.
pub(crate) fn events_among_sql() -> String {
    format!(
        "SELECT {} FROM json_each(?2) AS wanted
         CROSS JOIN events ON events.room_id = ?1 AND events.event_id = wanted.value
         ORDER BY wanted.key",
        event_columns_of_events()
    )
}

/// The condition matches what an event without a key is everywhere else:
/// one still of the encrypted type with nothing decrypted beside it.
pub(crate) const UNDECRYPTED_AMONG_SQL: &str = "SELECT events.raw FROM json_each(?2) AS wanted
     CROSS JOIN events ON events.room_id = ?1 AND events.event_id = wanted.value
     WHERE events.type = 'm.room.encrypted' AND events.decrypted IS NULL
     ORDER BY wanted.key";

pub(crate) fn related_events_of_many_sql() -> String {
    related_events_of_many_where("")
}

/// A reply in a thread is the only relation that makes its event no part of
/// the one it relates to.
pub(crate) fn aggregated_events_of_many_sql() -> String {
    related_events_of_many_where("AND (events.rel_type IS NULL OR events.rel_type != 'm.thread')")
}

fn related_events_of_many_where(condition: &str) -> String {
    format!(
        "SELECT {} FROM json_each(?2) AS wanted
         CROSS JOIN events INDEXED BY events_rel
            ON events.room_id = ?1 AND events.relates_to = wanted.value {condition}
         ORDER BY wanted.key, events.rel_type, events.rowid",
        event_columns_of_events()
    )
}

pub(crate) const THREAD_ROOTS_AMONG_SQL: &str = "SELECT wanted.value FROM json_each(?2) AS wanted
     WHERE EXISTS (SELECT 1 FROM events
            WHERE events.room_id = ?1 AND events.thread_root = wanted.value)
        OR EXISTS (SELECT 1 FROM thread_counts
            WHERE thread_counts.room_id = ?1 AND thread_counts.thread_root = wanted.value)";

fn json_ids(event_ids: &[OwnedEventId]) -> Result<String, StoreError> {
    serde_json::to_string(event_ids).map_err(|error| StoreError::Io(error.into()))
}

pub(crate) fn messages_newest_first_sql() -> String {
    format!(
        "SELECT {EVENT_COLUMNS} FROM events
         WHERE type = 'm.room.message' AND (ts, event_id) < (?1, ?2)
         ORDER BY ts DESC, event_id DESC LIMIT ?3"
    )
}

/// Whoever stores a redaction event is the one to rewrite its target's row, so
/// the row alone doesn't tell.
const IS_REDACTED: &str = "(redacted OR EXISTS (
    SELECT 1 FROM events AS redaction
    WHERE redaction.room_id = events.room_id AND redaction.relates_to = events.event_id
        AND redaction.type = 'm.room.redaction'))";

/// What the server said of a thread's size. It took in the replies up to
/// `until`, the time of the latest one it knew of, so those newer come on top,
/// and those redacted since come off.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ThreadCountRow {
    pub room_id: OwnedRoomId,
    pub thread_root: OwnedEventId,
    pub replies: u64,
    /// `None` as long as the server gave no time, which leaves no telling
    /// which stored replies it took in.
    pub until: Option<MilliSecondsSinceUnixEpoch>,
    /// How many of the replies up to `until` the store knew as redacted
    /// before the server was asked, of those by someone not ignored. The
    /// server knew of those redactions and had left them out. `None` when
    /// the count came along with an event, asked for without knowing that.
    pub redacted: Option<u64>,
    /// The replies, newest first, when the server listed them rather than
    /// counting them. Those of them that stand are the count then.
    pub listed: Vec<OwnedEventId>,
}

/// A redacted reply of a thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RedactedReply {
    pub thread_root: OwnedEventId,
    pub ts: MilliSecondsSinceUnixEpoch,
    pub sender: OwnedUserId,
}

pub(crate) fn thread_events_sql() -> String {
    format!("SELECT {EVENT_COLUMNS} FROM events WHERE room_id = ?1 AND thread_root = ?2")
}

fn stored_event(row: &Row<'_>) -> rusqlite::Result<StoredEvent> {
    Ok(StoredEvent {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        event_id: row.get::<_, Parsed<_>>(1)?.0,
        sender: row.get::<_, Parsed<_>>(2)?.0,
        ts: row.get::<_, Timestamp>(3)?.0,
        event_type: row.get::<_, String>(4)?.into(),
        raw: row.get::<_, Json<_>>(5)?.0,
        decrypted: row.get::<_, Option<Json<_>>>(6)?.map(|json| json.0),
        utd_session_id: row.get(7)?,
        encryption_info: row.get(8)?,
        relates_to: row.get::<_, Option<Parsed<_>>>(9)?.map(|id| id.0),
        rel_type: row.get::<_, Option<String>>(10)?.map(RelationType::from),
        thread_root: row.get::<_, Option<Parsed<_>>>(11)?.map(|id| id.0),
        push_actions: row.get(12)?,
        redacted: row.get(13)?,
    })
}

/// What decrypting said of a sender's events in a room, for all that it said
/// the same of.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SenderEncryptionInfo {
    pub room_id: OwnedRoomId,
    pub sender: OwnedUserId,
    pub encryption_info: Vec<u8>,
}

fn sender_encryption_info(row: &Row<'_>) -> rusqlite::Result<SenderEncryptionInfo> {
    Ok(SenderEncryptionInfo {
        room_id: row.get::<_, Parsed<_>>(0)?.0,
        sender: row.get::<_, Parsed<_>>(1)?.0,
        encryption_info: row.get(2)?,
    })
}

impl ReadTx<'_> {
    /// What decrypting said of the events of `sender`.
    pub fn encryption_infos_of(
        &self,
        sender: &UserId,
    ) -> Result<Vec<SenderEncryptionInfo>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT DISTINCT room_id, sender, encryption_info FROM events
             WHERE sender = ?1 AND encryption_info IS NOT NULL",
        )?;
        let rows = statement.query_map(params![sender.as_str()], sender_encryption_info)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// What decrypting said of anyone's events.
    pub fn encryption_infos(&self) -> Result<Vec<SenderEncryptionInfo>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT DISTINCT room_id, sender, encryption_info FROM events
             WHERE encryption_info IS NOT NULL",
        )?;
        let rows = statement.query_map([], sender_encryption_info)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn event(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Option<StoredEvent>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {EVENT_COLUMNS} FROM events WHERE room_id = ?1 AND event_id = ?2"
        ))?;
        Ok(statement
            .query_row(params![room_id.as_str(), event_id.as_str()], stored_event)
            .optional()?)
    }

    /// Those of `event_ids` that are stored, in their order: [`Self::event`]
    /// of each in one statement.
    pub fn events_among(
        &self,
        room_id: &RoomId,
        event_ids: &[OwnedEventId],
    ) -> Result<Vec<StoredEvent>, StoreError> {
        if event_ids.is_empty() {
            return Ok(Vec::new());
        }
        let mut statement = self.connection.prepare_cached(&events_among_sql())?;
        let rows = statement.query_map(
            params![room_id.as_str(), json_ids(event_ids)?],
            stored_event,
        )?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// Those of `event_ids` that are stored without the key to them, in
    /// their order and as the server sent them. Reads nothing of the others,
    /// which in most rooms is all of them.
    pub fn undecrypted_among(
        &self,
        room_id: &RoomId,
        event_ids: &[OwnedEventId],
    ) -> Result<Vec<Raw<AnySyncTimelineEvent>>, StoreError> {
        if event_ids.is_empty() {
            return Ok(Vec::new());
        }
        let mut statement = self.connection.prepare_cached(UNDECRYPTED_AMONG_SQL)?;
        let rows = statement.query_map(params![room_id.as_str(), json_ids(event_ids)?], |row| {
            Ok(row.get::<_, Json<_>>(0)?.0)
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// A stored redaction of the event.
    pub fn redaction_of(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
    ) -> Result<Option<StoredEvent>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT {EVENT_COLUMNS} FROM events
             WHERE room_id = ?1 AND relates_to = ?2 AND type = 'm.room.redaction' LIMIT 1"
        ))?;
        Ok(statement
            .query_row(params![room_id.as_str(), event_id.as_str()], stored_event)
            .optional()?)
    }

    /// At most `limit` events of a chunk with their positions, newest first,
    /// from the one before `before` on, or from the chunk's end.
    pub fn chunk_events_newest_first(
        &self,
        room_id: &RoomId,
        chunk_id: i64,
        before: Option<i64>,
        limit: u32,
    ) -> Result<Vec<(i64, StoredEvent)>, StoreError> {
        let mut statement = self.connection.prepare_cached(&chunk_page_sql())?;
        let rows = statement.query_map(
            params![
                room_id.as_str(),
                chunk_id,
                before.unwrap_or(i64::MAX),
                limit
            ],
            |row| Ok((row.get(POSITION_COLUMN)?, stored_event(row)?)),
        )?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// At most `limit` events of every room that came as readable messages,
    /// newest first and then by ID, from the one after `after` on. Edits are
    /// among them, and so is what was redacted since.
    pub fn messages_newest_first(
        &self,
        after: Option<(MilliSecondsSinceUnixEpoch, &EventId)>,
        limit: u32,
    ) -> Result<Vec<StoredEvent>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached(&messages_newest_first_sql())?;
        let (ts, event_id) = match after {
            Some((ts, event_id)) => (stored_timestamp(ts), event_id.as_str()),
            None => (i64::MAX, ""),
        };
        let rows = statement.query_map(params![ts, event_id, limit], stored_event)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The events of calls of a room that are not redacted, in the order they
    /// were sent: what its call log is drawn from.
    pub fn call_events(&self, room_id: &RoomId) -> Result<Vec<StoredEvent>, StoreError> {
        let mut statement = self.connection.prepare_cached(&call_events_sql())?;
        let rows = statement.query_map([room_id.as_str()], stored_event)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The rooms with stored events of calls, or memberships of calls that
    /// came as state.
    pub fn rooms_with_call_events(&self) -> Result<Vec<OwnedRoomId>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached(&rooms_with_call_events_sql())?;
        let rows = statement.query_map([], |row| Ok(row.get::<_, Parsed<_>>(0)?.0))?;
        let mut rooms: BTreeSet<OwnedRoomId> = rows.collect::<Result<_, _>>()?;
        let mut statement = self
            .connection
            .prepare_cached("SELECT DISTINCT room_id FROM call_state_events")?;
        let rows = statement.query_map([], |row| Ok(row.get::<_, Parsed<_>>(0)?.0))?;
        for room_id in rows {
            rooms.insert(room_id?);
        }
        Ok(rooms.into_iter().collect())
    }

    /// The events waiting for the key of `session_id`, for the retry when it
    /// arrives; an index answers this without scanning the room.
    pub fn events_missing_session(
        &self,
        room_id: &RoomId,
        session_id: &str,
    ) -> Result<Vec<StoredEvent>, StoreError> {
        let mut statement = self
            .connection
            .prepare_cached(&events_missing_session_sql())?;
        let rows = statement.query_map(params![room_id.as_str(), session_id], stored_event)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The events relating to `target`, of one relation type or of all.
    pub fn related_events(
        &self,
        room_id: &RoomId,
        target: &EventId,
        rel_type: Option<&RelationType>,
    ) -> Result<Vec<StoredEvent>, StoreError> {
        let mut statement = self.connection.prepare_cached(&related_events_sql())?;
        let rows = statement.query_map(
            params![
                room_id.as_str(),
                target.as_str(),
                rel_type.map(RelationType::as_str)
            ],
            stored_event,
        )?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The events relating to any of `targets`, those of one target together:
    /// [`Self::related_events`] of each in one statement.
    pub fn related_events_of_many(
        &self,
        room_id: &RoomId,
        targets: &[OwnedEventId],
    ) -> Result<Vec<StoredEvent>, StoreError> {
        if targets.is_empty() {
            return Ok(Vec::new());
        }
        let mut statement = self
            .connection
            .prepare_cached(&related_events_of_many_sql())?;
        let rows =
            statement.query_map(params![room_id.as_str(), json_ids(targets)?], stored_event)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// [`Self::related_events_of_many`] without the replies in threads,
    /// which are events of their own rather than part of their target: a
    /// page of roots has any number of them.
    pub fn aggregated_events_of_many(
        &self,
        room_id: &RoomId,
        targets: &[OwnedEventId],
    ) -> Result<Vec<StoredEvent>, StoreError> {
        if targets.is_empty() {
            return Ok(Vec::new());
        }
        let mut statement = self
            .connection
            .prepare_cached(&aggregated_events_of_many_sql())?;
        let rows =
            statement.query_map(params![room_id.as_str(), json_ids(targets)?], stored_event)?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// Those of `event_ids` the store knows a thread of: a reply, or what
    /// the server said of its size. Of any other, [`Self::thread_count`],
    /// [`Self::thread_latest`] and [`Self::thread_events`] have nothing.
    pub fn thread_roots_among(
        &self,
        room_id: &RoomId,
        event_ids: &[OwnedEventId],
    ) -> Result<BTreeSet<OwnedEventId>, StoreError> {
        if event_ids.is_empty() {
            return Ok(BTreeSet::new());
        }
        let mut statement = self.connection.prepare_cached(THREAD_ROOTS_AMONG_SQL)?;
        let rows = statement.query_map(params![room_id.as_str(), json_ids(event_ids)?], |row| {
            Ok(row.get::<_, Parsed<_>>(0)?.0)
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// Every session some stored event waits for the key of. Keys another
    /// process stored raise no signal here, so this is what gets checked
    /// against the crypto store after such a change, and after a restart.
    pub fn undecrypted_sessions(&self) -> Result<Vec<(OwnedRoomId, String)>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT DISTINCT room_id, utd_session_id FROM events
             WHERE utd_session_id IS NOT NULL",
        )?;
        let rows =
            statement.query_map([], |row| Ok((row.get::<_, Parsed<_>>(0)?.0, row.get(1)?)))?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// The newest reply stored of the thread.
    pub fn thread_latest(
        &self,
        room_id: &RoomId,
        thread_root: &EventId,
    ) -> Result<Option<StoredEvent>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "{} ORDER BY ts DESC, event_id DESC LIMIT 1",
            thread_events_sql()
        ))?;
        Ok(statement
            .query_row(
                params![room_id.as_str(), thread_root.as_str()],
                stored_event,
            )
            .optional()?)
    }

    /// Whether the store holds the event and nothing redacted it.
    pub fn event_stands(&self, room_id: &RoomId, event_id: &EventId) -> Result<bool, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT EXISTS (SELECT 1 FROM events
             WHERE room_id = ?1 AND event_id = ?2 AND NOT {IS_REDACTED})"
        ))?;
        Ok(
            statement.query_row(params![room_id.as_str(), event_id.as_str()], |row| {
                row.get(0)
            })?,
        )
    }

    /// The newest stored reply of the thread that was not redacted.
    pub fn thread_latest_unredacted(
        &self,
        room_id: &RoomId,
        thread_root: &EventId,
    ) -> Result<Option<StoredEvent>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "{} AND NOT {IS_REDACTED} ORDER BY ts DESC, event_id DESC LIMIT 1",
            thread_events_sql()
        ))?;
        Ok(statement
            .query_row(
                params![room_id.as_str(), thread_root.as_str()],
                stored_event,
            )
            .optional()?)
    }

    pub fn thread_count(
        &self,
        room_id: &RoomId,
        thread_root: &EventId,
    ) -> Result<Option<ThreadCountRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT replies, until, redacted FROM thread_counts
             WHERE room_id = ?1 AND thread_root = ?2",
        )?;
        let thread = params![room_id.as_str(), thread_root.as_str()];
        let Some((replies, until, redacted)) = statement
            .query_row(thread, |row| {
                Ok((
                    row.get(0)?,
                    row.get::<_, Option<Timestamp>>(1)?.map(|until| until.0),
                    row.get(2)?,
                ))
            })
            .optional()?
        else {
            return Ok(None);
        };
        let mut statement = self.connection.prepare_cached(
            "SELECT event_id FROM thread_count_replies
             WHERE room_id = ?1 AND thread_root = ?2 ORDER BY position",
        )?;
        let listed = statement
            .query_map(thread, |row| Ok(row.get::<_, Parsed<_>>(0)?.0))?
            .collect::<Result<_, _>>()?;
        Ok(Some(ThreadCountRow {
            room_id: room_id.to_owned(),
            thread_root: thread_root.to_owned(),
            replies,
            until,
            redacted,
            listed,
        }))
    }

    /// The redacted replies of the room's threads, or of the thread of
    /// `thread_root` alone.
    pub fn redacted_thread_replies(
        &self,
        room_id: &RoomId,
        thread_root: Option<&EventId>,
    ) -> Result<Vec<RedactedReply>, StoreError> {
        let of_thread = if thread_root.is_some() {
            "thread_root = ?2"
        } else {
            "thread_root IS NOT NULL AND ?2 IS NULL"
        };
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT thread_root, ts, sender FROM events
             WHERE room_id = ?1 AND {of_thread} AND {IS_REDACTED}"
        ))?;
        let rows = statement.query_map(
            params![room_id.as_str(), thread_root.map(EventId::as_str)],
            |row| {
                Ok(RedactedReply {
                    thread_root: row.get::<_, Parsed<_>>(0)?.0,
                    ts: row.get::<_, Timestamp>(1)?.0,
                    sender: row.get::<_, Parsed<_>>(2)?.0,
                })
            },
        )?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// Those of `events` that are stored and were not redacted, in their
    /// order, with their senders.
    pub fn standing_senders(
        &self,
        room_id: &RoomId,
        events: &[OwnedEventId],
    ) -> Result<Vec<(OwnedEventId, OwnedUserId)>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT sender FROM events
             WHERE room_id = ?1 AND event_id = ?2 AND NOT {IS_REDACTED}"
        ))?;
        let mut standing = Vec::new();
        for event_id in events {
            let sender = statement
                .query_row(params![room_id.as_str(), event_id.as_str()], |row| {
                    Ok(row.get::<_, Parsed<OwnedUserId>>(0)?.0)
                })
                .optional()?;
            if let Some(sender) = sender {
                standing.push((event_id.clone(), sender));
            }
        }
        Ok(standing)
    }

    /// The thread's stored replies newer than `after` that were not
    /// redacted, newest first, with their senders.
    pub fn thread_standing_after(
        &self,
        room_id: &RoomId,
        thread_root: &EventId,
        after: Option<MilliSecondsSinceUnixEpoch>,
    ) -> Result<Vec<(OwnedEventId, OwnedUserId)>, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT event_id, sender FROM events
             WHERE room_id = ?1 AND thread_root = ?2 AND ts > ?3 AND NOT {IS_REDACTED}
             ORDER BY ts DESC, event_id DESC"
        ))?;
        let after = after.map_or(i64::MIN, stored_timestamp);
        let rows = statement.query_map(
            params![room_id.as_str(), thread_root.as_str(), after],
            |row| Ok((row.get::<_, Parsed<_>>(0)?.0, row.get::<_, Parsed<_>>(1)?.0)),
        )?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// How many replies stored of the thread are newer than `after`.
    pub fn thread_replies_after(
        &self,
        room_id: &RoomId,
        thread_root: &EventId,
        after: Option<MilliSecondsSinceUnixEpoch>,
    ) -> Result<u64, StoreError> {
        let mut statement = self.connection.prepare_cached(&format!(
            "SELECT COUNT(*) FROM events
             WHERE room_id = ?1 AND thread_root = ?2 AND ts > ?3 AND NOT {IS_REDACTED}"
        ))?;
        let after = after.map_or(i64::MIN, stored_timestamp);
        Ok(statement.query_row(
            params![room_id.as_str(), thread_root.as_str(), after],
            |row| row.get(0),
        )?)
    }

    pub fn thread_events(
        &self,
        room_id: &RoomId,
        thread_root: &EventId,
    ) -> Result<Vec<StoredEvent>, StoreError> {
        let mut statement = self.connection.prepare_cached(&thread_events_sql())?;
        let rows = statement.query_map(
            params![room_id.as_str(), thread_root.as_str()],
            stored_event,
        )?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}

/// `conflict` says what becomes of a row of the same ID.
fn write_event(
    tx: &ReplayableTx<'_>,
    conflict: &str,
    event: &StoredEvent,
) -> Result<usize, StoreError> {
    Ok(tx
        .connection
        .prepare_cached(&format!(
            "INSERT INTO events({EVENT_COLUMNS})
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
             ON CONFLICT(room_id, event_id) {conflict}"
        ))?
        .execute(params![
            event.room_id.as_str(),
            event.event_id.as_str(),
            event.sender.as_str(),
            stored_timestamp(event.ts),
            event.event_type.to_string(),
            json_bytes(&event.raw),
            event.decrypted.as_ref().map(json_bytes),
            event.utd_session_id,
            event.encryption_info,
            event.relates_to.as_ref().map(|id| id.as_str()),
            event.rel_type.as_ref().map(RelationType::as_str),
            event.thread_root.as_ref().map(|id| id.as_str()),
            event.push_actions,
            event.redacted,
        ])?)
}

const REPLACE_UNLESS_REDACTED: &str = "DO UPDATE SET
    sender = excluded.sender,
    ts = excluded.ts,
    type = excluded.type,
    raw = excluded.raw,
    decrypted = excluded.decrypted,
    utd_session_id = excluded.utd_session_id,
    encryption_info = excluded.encryption_info,
    relates_to = excluded.relates_to,
    rel_type = excluded.rel_type,
    thread_root = excluded.thread_root,
    push_actions = excluded.push_actions,
    redacted = excluded.redacted
    WHERE NOT events.redacted OR excluded.redacted";

impl ReplayableTx<'_> {
    /// Replaces what `stored` says with `encryption_info`, and returns the
    /// events that said it.
    pub fn replace_encryption_info(
        &mut self,
        stored: &SenderEncryptionInfo,
        encryption_info: &[u8],
    ) -> Result<Vec<OwnedEventId>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "UPDATE events SET encryption_info = ?4
             WHERE room_id = ?1 AND sender = ?2 AND encryption_info = ?3
             RETURNING event_id",
        )?;
        let rows = statement.query_map(
            params![
                stored.room_id.as_str(),
                stored.sender.as_str(),
                stored.encryption_info,
                encryption_info,
            ],
            |row| Ok(row.get::<_, Parsed<_>>(0)?.0),
        )?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    /// Stores `event`, replacing the row of the same ID. A redacted row stays
    /// as it is, whatever is in flight for it, such as a decryption that
    /// began before the redaction arrived.
    pub fn put_event(&mut self, event: &StoredEvent) -> Result<(), StoreError> {
        self.wrote_of(&event.room_id);
        write_event(self, REPLACE_UNLESS_REDACTED, event)?;
        Ok(())
    }

    /// Leaves every thread count without a bound, so that each is asked for
    /// anew when it shows.
    pub fn unbound_thread_counts(&mut self) -> Result<(), StoreError> {
        self.connection
            .prepare_cached("UPDATE thread_counts SET until = NULL")?
            .execute(())?;
        Ok(())
    }

    pub fn put_thread_count(&mut self, count: &ThreadCountRow) -> Result<(), StoreError> {
        let thread = params![count.room_id.as_str(), count.thread_root.as_str()];
        self.connection
            .prepare_cached(
                "INSERT OR REPLACE INTO thread_counts(room_id, thread_root, replies, until, redacted)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )?
            .execute(params![
                count.room_id.as_str(),
                count.thread_root.as_str(),
                count.replies,
                count.until.map(stored_timestamp),
                count.redacted,
            ])?;
        self.connection
            .prepare_cached(
                "DELETE FROM thread_count_replies WHERE room_id = ?1 AND thread_root = ?2",
            )?
            .execute(thread)?;
        let mut listing = self.connection.prepare_cached(
            "INSERT OR IGNORE INTO thread_count_replies(room_id, thread_root, event_id, position)
             VALUES (?1, ?2, ?3, ?4)",
        )?;
        for (position, reply) in count.listed.iter().enumerate() {
            listing.execute(params![
                count.room_id.as_str(),
                count.thread_root.as_str(),
                reply.as_str(),
                i64::try_from(position).unwrap_or(i64::MAX),
            ])?;
        }
        Ok(())
    }

    /// Stores `event` unless the room already has it, and tells whether it
    /// was new. A copy arriving again leaves what decryption stored intact.
    pub fn insert_event(&mut self, event: &StoredEvent) -> Result<bool, StoreError> {
        self.wrote_of(&event.room_id);
        Ok(write_event(self, "DO NOTHING", event)? > 0)
    }

    /// Replaces a stored event with the copy its redaction left, and tells
    /// whether that changed anything. What decryption produced goes with the
    /// old copy. The relation stays: a redacted copy has lost it, and it still
    /// says that the event was an edit or part of a thread. `push_actions`
    /// of `copy` is what the rules said of the event before.
    pub fn redact_event(&mut self, copy: &StoredEvent) -> Result<bool, StoreError> {
        self.redacted_in(&copy.room_id);
        let changed = self
            .connection
            .prepare_cached(
                "UPDATE events SET raw = ?3, decrypted = NULL, utd_session_id = NULL,
                    encryption_info = NULL, push_actions = ?4, redacted = 1
                 WHERE room_id = ?1 AND event_id = ?2 AND NOT redacted",
            )?
            .execute(params![
                copy.room_id.as_str(),
                copy.event_id.as_str(),
                json_bytes(&copy.raw),
                copy.push_actions,
            ])?;
        Ok(changed > 0)
    }

    pub fn remove_event(&mut self, room_id: &RoomId, event_id: &EventId) -> Result<(), StoreError> {
        self.redacted_in(room_id);
        self.connection
            .prepare_cached("DELETE FROM events WHERE room_id = ?1 AND event_id = ?2")?
            .execute(params![room_id.as_str(), event_id.as_str()])?;
        Ok(())
    }
}
