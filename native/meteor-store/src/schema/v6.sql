-- MSC4354 sticky events, until they expire. `raw` is the event as it came,
-- `clear` the decrypted event of an encrypted one, whose `event_type` and
-- `sticky_key` are then those of `clear`.
CREATE TABLE sticky_events(
    room_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    sender TEXT NOT NULL,
    event_type TEXT NOT NULL,
    sticky_key TEXT,
    origin_server_ts INTEGER NOT NULL,
    duration_ms INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    raw BLOB NOT NULL,
    clear BLOB,
    PRIMARY KEY(room_id, event_id)
) STRICT, WITHOUT ROWID;
CREATE INDEX sticky_events_expiry ON sticky_events(expires_at);
