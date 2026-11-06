-- 0 not encrypted, 1 encrypted, 2 not known yet. What used to read as not
-- encrypted may only have been unknown, and asking the server once settles it.
ALTER TABLE rooms RENAME COLUMN encrypted TO encryption;
UPDATE rooms SET encryption = 2 WHERE encryption = 0;

-- What the user read and the server has yet to hear of.
CREATE TABLE pending_reads(
    room_id TEXT PRIMARY KEY NOT NULL,
    event_id TEXT,
    receipt_type TEXT NOT NULL,
    clears_mark INTEGER NOT NULL,
    echo_before TEXT
) STRICT, WITHOUT ROWID;

-- How far the room's open timeline got and the server has yet to hear of.
CREATE TABLE pending_read_progress(
    room_id TEXT PRIMARY KEY NOT NULL,
    fully_read TEXT,
    read TEXT,
    settles_at TEXT
) STRICT, WITHOUT ROWID;

-- What the server last said of a thread's size, which replies stored later
-- are told apart from.
CREATE TABLE thread_counts(
    room_id TEXT NOT NULL,
    thread_root TEXT NOT NULL,
    replies INTEGER NOT NULL,
    until INTEGER,
    redacted INTEGER NOT NULL,
    PRIMARY KEY(room_id, thread_root)
) STRICT, WITHOUT ROWID;
