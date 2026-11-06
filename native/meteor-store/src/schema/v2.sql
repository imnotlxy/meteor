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
