-- What the room list shows of a room, encoded when the room's row was last
-- worked out, so that starting up reads the list in one pass. Rows from
-- before this start as stale and are encoded on the next start.
ALTER TABLE rooms ADD COLUMN summary BLOB;
ALTER TABLE rooms ADD COLUMN listed_unread INTEGER NOT NULL DEFAULT 0;
ALTER TABLE rooms ADD COLUMN listed_mentions INTEGER NOT NULL DEFAULT 0;
ALTER TABLE rooms ADD COLUMN stale INTEGER NOT NULL DEFAULT 1;
