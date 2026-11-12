-- A search of every room at once goes through the messages the server could
-- read, newest first, whichever room they are in.
CREATE INDEX events_messages_by_time ON events(ts, event_id) WHERE type = 'm.room.message';
