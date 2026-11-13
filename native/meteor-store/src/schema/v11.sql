-- The calls of every room, one row per call, drawn from the room's stored
-- events of calls the way its timeline draws them. `hidden` and `seen` are
-- the user's on this device alone and outlive the row being drawn again.
-- `participants` and `decliners` are JSON arrays of user IDs.
CREATE TABLE call_log(
    room_id TEXT NOT NULL,
    anchor TEXT NOT NULL,
    started_at INTEGER NOT NULL,
    ended_at INTEGER,
    started_by TEXT NOT NULL,
    intent INTEGER,
    outcome INTEGER NOT NULL,
    is_open INTEGER NOT NULL,
    participants TEXT NOT NULL,
    decliners TEXT NOT NULL,
    hidden INTEGER NOT NULL,
    seen INTEGER NOT NULL,
    PRIMARY KEY(room_id, anchor)
) STRICT, WITHOUT ROWID;
CREATE INDEX call_log_by_time ON call_log(started_at, room_id, anchor);

-- What an encrypted event turned out to be once decrypted.
ALTER TABLE events ADD COLUMN clear_type TEXT GENERATED ALWAYS AS (
    CASE WHEN json_valid(CAST(decrypted AS TEXT))
        THEN json_extract(CAST(decrypted AS TEXT), '$.type') END
) VIRTUAL;
-- The events of calls of a room, which the call log is drawn from: the
-- memberships of calls, their notifications and declines, whose types
-- `meteor_timeline::calls::is_call_type` lists.
CREATE INDEX events_calls ON events(room_id, ts) WHERE
    type IN ('org.matrix.msc4143.rtc.member', 'm.rtc.member',
        'org.matrix.msc3401.call.member', 'org.matrix.msc4075.rtc.notification',
        'm.rtc.invite', 'org.matrix.msc4310.rtc.decline', 'm.rtc.decline')
    OR clear_type IN ('org.matrix.msc4143.rtc.member', 'm.rtc.member',
        'org.matrix.msc3401.call.member', 'org.matrix.msc4075.rtc.notification',
        'm.rtc.invite', 'org.matrix.msc4310.rtc.decline', 'm.rtc.decline');

-- The memberships of calls that came as state, by event: the room's state
-- keeps only the latest of each key, and a sync that skips events brings
-- some of them only as that, yet the call log is drawn from every one.
CREATE TABLE call_state_events(
    room_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    raw BLOB NOT NULL,
    PRIMARY KEY(room_id, event_id)
) STRICT, WITHOUT ROWID;
INSERT INTO call_state_events(room_id, event_id, raw)
    SELECT room_id, event_id, raw FROM room_state
    WHERE type = 'org.matrix.msc3401.call.member';
