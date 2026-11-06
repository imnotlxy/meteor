CREATE TABLE meta(
    key TEXT PRIMARY KEY NOT NULL,
    value BLOB NOT NULL
) STRICT, WITHOUT ROWID;

CREATE TABLE rooms(
    room_id TEXT PRIMARY KEY NOT NULL,
    membership TEXT NOT NULL,
    name TEXT,
    avatar TEXT,
    encrypted INTEGER NOT NULL,
    is_direct INTEGER NOT NULL,
    is_space INTEGER NOT NULL,
    bump_stamp INTEGER,
    members_complete INTEGER NOT NULL,
    joined_count INTEGER NOT NULL,
    invited_count INTEGER NOT NULL,
    notification_count INTEGER NOT NULL,
    highlight_count INTEGER NOT NULL,
    unread_messages INTEGER NOT NULL,
    marked_unread INTEGER NOT NULL,
    read_up_to TEXT,
    local_read_echo TEXT,
    invite_seen_at INTEGER,
    sync_generation INTEGER NOT NULL,
    successor TEXT,
    predecessor TEXT,
    preview BLOB,
    preview_status INTEGER NOT NULL,
    unread_floor TEXT
) STRICT;
CREATE INDEX rooms_preview_backfill ON rooms(preview_status) WHERE preview_status = 2;
CREATE INDEX rooms_successor ON rooms(successor) WHERE successor IS NOT NULL;
CREATE INDEX rooms_predecessor ON rooms(predecessor) WHERE predecessor IS NOT NULL;

CREATE TABLE room_heroes(
    room_id TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    user_id TEXT NOT NULL,
    name TEXT,
    avatar TEXT,
    PRIMARY KEY(room_id, ordinal)
) STRICT, WITHOUT ROWID;

CREATE TABLE room_state(
    room_id TEXT NOT NULL,
    type TEXT NOT NULL,
    state_key TEXT NOT NULL,
    event_id TEXT NOT NULL,
    raw BLOB NOT NULL,
    PRIMARY KEY(room_id, type, state_key)
) STRICT;

CREATE TABLE stripped_state(
    room_id TEXT NOT NULL,
    type TEXT NOT NULL,
    state_key TEXT NOT NULL,
    raw BLOB NOT NULL,
    PRIMARY KEY(room_id, type, state_key)
) STRICT;

CREATE TABLE members(
    room_id TEXT NOT NULL,
    user_id TEXT NOT NULL,
    membership TEXT NOT NULL,
    display_name TEXT,
    avatar TEXT,
    power INTEGER NOT NULL,
    PRIMARY KEY(room_id, user_id)
) STRICT, WITHOUT ROWID;

CREATE TABLE account_data(
    type TEXT PRIMARY KEY NOT NULL,
    raw BLOB NOT NULL
) STRICT;

CREATE TABLE room_account_data(
    room_id TEXT NOT NULL,
    type TEXT NOT NULL,
    raw BLOB NOT NULL,
    PRIMARY KEY(room_id, type)
) STRICT;

-- `thread` is '' for an unthreaded receipt, because a key can't hold NULL.
CREATE TABLE receipts(
    room_id TEXT NOT NULL,
    thread TEXT NOT NULL,
    receipt_type TEXT NOT NULL,
    user_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    ts INTEGER,
    PRIMARY KEY(room_id, thread, receipt_type, user_id)
) STRICT, WITHOUT ROWID;
CREATE INDEX receipts_event ON receipts(room_id, event_id);

-- Keyed by room as well: event IDs of old room versions are chosen by servers,
-- and an event in one room must not be able to replace one in another.
CREATE TABLE events(
    room_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    sender TEXT NOT NULL,
    ts INTEGER NOT NULL,
    type TEXT NOT NULL,
    raw BLOB NOT NULL,
    decrypted BLOB,
    utd_session_id TEXT,
    encryption_info BLOB,
    relates_to TEXT,
    rel_type TEXT,
    thread_root TEXT,
    push_actions BLOB,
    redacted INTEGER NOT NULL,
    PRIMARY KEY(room_id, event_id)
) STRICT;
CREATE INDEX events_utd ON events(room_id, utd_session_id) WHERE utd_session_id IS NOT NULL;
CREATE INDEX events_rel ON events(room_id, relates_to, rel_type) WHERE relates_to IS NOT NULL;
CREATE INDEX events_thread ON events(room_id, thread_root) WHERE thread_root IS NOT NULL;
CREATE INDEX events_decrypted_sender ON events(sender) WHERE encryption_info IS NOT NULL;

CREATE TABLE chunks(
    room_id TEXT NOT NULL,
    chunk_id INTEGER NOT NULL,
    prev INTEGER,
    next INTEGER,
    gap_token TEXT,
    PRIMARY KEY(room_id, chunk_id)
) STRICT, WITHOUT ROWID;
CREATE INDEX chunks_tail ON chunks(room_id) WHERE next IS NULL;

CREATE TABLE chunk_events(
    room_id TEXT NOT NULL,
    chunk_id INTEGER NOT NULL,
    position INTEGER NOT NULL,
    event_id TEXT NOT NULL,
    PRIMARY KEY(room_id, chunk_id, position)
) STRICT, WITHOUT ROWID;
CREATE INDEX chunk_events_event ON chunk_events(room_id, event_id);

CREATE TABLE send_queue(
    txn_id TEXT PRIMARY KEY NOT NULL,
    room_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    kind INTEGER NOT NULL,
    payload BLOB NOT NULL,
    stage INTEGER NOT NULL,
    error BLOB,
    queued_at INTEGER NOT NULL
) STRICT;
CREATE UNIQUE INDEX send_queue_order ON send_queue(room_id, seq);

CREATE TABLE send_dependencies(
    parent TEXT NOT NULL,
    child TEXT NOT NULL,
    kind INTEGER NOT NULL,
    PRIMARY KEY(parent, child)
) STRICT, WITHOUT ROWID;
CREATE INDEX send_dependencies_child ON send_dependencies(child);

-- `thread` is '' for the room's main composer, as in `receipts`.
CREATE TABLE drafts(
    room_id TEXT NOT NULL,
    thread TEXT NOT NULL,
    kind INTEGER NOT NULL,
    body BLOB NOT NULL,
    PRIMARY KEY(room_id, thread, kind)
) STRICT;
