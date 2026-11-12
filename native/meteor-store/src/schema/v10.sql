-- Who the user was in touch with lately reads the messages sent last, which
-- backfilled history inserts long after.
CREATE INDEX events_contact_by_time ON events(ts)
    WHERE type IN ('m.room.message', 'm.room.encrypted', 'm.sticker');
