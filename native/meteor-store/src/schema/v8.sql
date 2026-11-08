-- A thread count leaves out the replies redacted before the server answered.
-- Which those are is only certain for the redactions the store held before it
-- asked, so `redacted` now counts those, and a count that came along with an
-- event, where that is not known, has none. A count of replies the server
-- listed goes by which it listed instead. Bounds stored so far took the
-- redactions known when they were written, so they are dropped, and the next
-- showing of a thread asks the server again.
ALTER TABLE thread_counts DROP COLUMN redacted;
ALTER TABLE thread_counts ADD COLUMN redacted INTEGER;
UPDATE thread_counts SET until = NULL;
CREATE TABLE thread_count_replies(
    room_id TEXT NOT NULL,
    thread_root TEXT NOT NULL,
    event_id TEXT NOT NULL,
    position INTEGER NOT NULL,
    PRIMARY KEY(room_id, thread_root, event_id)
) STRICT, WITHOUT ROWID;
