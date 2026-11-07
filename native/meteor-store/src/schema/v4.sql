-- A read may also move the room's `m.fully_read` marker. A notification's
-- button does: it names an event that sync may not have brought yet, which
-- can be in a thread, and `/read_markers` takes any event.
ALTER TABLE pending_reads ADD COLUMN sets_fully_read INTEGER NOT NULL DEFAULT 0;
