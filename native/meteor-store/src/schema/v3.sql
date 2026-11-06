-- What an SDK-based build had counted of a room whose read marker lies beyond
-- the imported history, which no count from the stored events can reach.
CREATE TABLE unread_baselines(
    room_id TEXT PRIMARY KEY NOT NULL,
    read_up_to TEXT,
    counted_up_to TEXT,
    notifications INTEGER NOT NULL,
    highlights INTEGER NOT NULL,
    messages INTEGER NOT NULL
) STRICT, WITHOUT ROWID;
