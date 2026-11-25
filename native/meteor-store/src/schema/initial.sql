CREATE TABLE meta(
    key TEXT PRIMARY KEY NOT NULL,
    value BLOB NOT NULL
) STRICT, WITHOUT ROWID;

-- `encryption` is 0 for not encrypted, 1 for encrypted and 2 for not known
-- yet. What arrives while the user's own member event is unknown never
-- notifies.
CREATE TABLE rooms(
    room_id TEXT PRIMARY KEY NOT NULL,
    membership TEXT NOT NULL,
    name TEXT,
    avatar TEXT,
    encryption INTEGER NOT NULL,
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
    unread_floor TEXT,
    notifies_after TEXT,
    own_member_known INTEGER NOT NULL DEFAULT 1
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
    -- What an encrypted event turned out to be once decrypted.
    clear_type TEXT GENERATED ALWAYS AS (
        CASE WHEN json_valid(CAST(decrypted AS TEXT))
            THEN json_extract(CAST(decrypted AS TEXT), '$.type') END
    ) VIRTUAL,
    PRIMARY KEY(room_id, event_id)
) STRICT;
CREATE INDEX events_utd ON events(room_id, utd_session_id) WHERE utd_session_id IS NOT NULL;
CREATE INDEX events_rel ON events(room_id, relates_to, rel_type) WHERE relates_to IS NOT NULL;
CREATE INDEX events_thread ON events(room_id, thread_root) WHERE thread_root IS NOT NULL;
CREATE INDEX events_decrypted_sender ON events(sender) WHERE encryption_info IS NOT NULL;
-- A search of every room at once goes through the messages the server could
-- read, newest first, whichever room they are in.
CREATE INDEX events_messages_by_time ON events(ts, event_id) WHERE type = 'm.room.message';
-- Who the user was in touch with lately reads the messages sent last, which
-- backfilled history inserts long after.
CREATE INDEX events_contact_by_time ON events(ts)
    WHERE type IN ('m.room.message', 'm.room.encrypted', 'm.sticker');
-- The events of calls of a room, which the call log is drawn from: the
-- memberships of calls, their notifications and declines, whose types
-- `meteor_timeline::calls::is_call_type` lists.
CREATE INDEX events_calls ON events(room_id, ts) WHERE
    type IN ('org.matrix.msc4143.rtc.member', 'm.rtc.member',
        'org.matrix.msc3401.call.member', 'org.matrix.msc4075.rtc.notification',
        'm.rtc.invite', 'org.matrix.msc4310.rtc.decline', 'm.rtc.decline')
    OR clear_type IN ('org.matrix.msc4143.rtc.member', 'm.rtc.member',
        'org.matrix.msc3401.call.member', 'org.matrix.msc4075.rtc.notification',
        'm.rtc.invite', 'org.matrix.msc4310.rtc.decline', 'm.rtc.decline');

CREATE TABLE chunks(
    room_id TEXT NOT NULL,
    chunk_id INTEGER NOT NULL,
    prev INTEGER,
    next INTEGER,
    gap_token TEXT,
    PRIMARY KEY(room_id, chunk_id)
) STRICT, WITHOUT ROWID;
CREATE INDEX chunks_tail ON chunks(room_id) WHERE next IS NULL;
-- Finds the gap a page of history fetched from a token goes behind, without
-- reading every chunk of the room.
CREATE INDEX chunks_gap ON chunks(room_id, gap_token) WHERE gap_token IS NOT NULL;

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

-- What the user read and the server has yet to hear of. A read may also move
-- the room's `m.fully_read` marker. A notification's button does: it names an
-- event that sync may not have brought yet, which can be in a thread, and
-- `/read_markers` takes any event.
CREATE TABLE pending_reads(
    room_id TEXT PRIMARY KEY NOT NULL,
    event_id TEXT,
    receipt_type TEXT NOT NULL,
    clears_mark INTEGER NOT NULL,
    echo_before TEXT,
    sets_fully_read INTEGER NOT NULL DEFAULT 0
) STRICT, WITHOUT ROWID;

-- How far the room's open timeline got and the server has yet to hear of.
CREATE TABLE pending_read_progress(
    room_id TEXT PRIMARY KEY NOT NULL,
    fully_read TEXT,
    read TEXT,
    settles_at TEXT
) STRICT, WITHOUT ROWID;

-- What the server last said of a thread's size, which replies stored later
-- are told apart from. The count leaves out the replies redacted before the
-- server answered. Which those are is only certain for the redactions the
-- store held before it asked, so `redacted` counts those, and a count that
-- came along with an event, where that is not known, has none. A count of
-- replies the server listed goes by which it listed instead.
CREATE TABLE thread_counts(
    room_id TEXT NOT NULL,
    thread_root TEXT NOT NULL,
    replies INTEGER NOT NULL,
    until INTEGER,
    redacted INTEGER,
    PRIMARY KEY(room_id, thread_root)
) STRICT, WITHOUT ROWID;
CREATE TABLE thread_count_replies(
    room_id TEXT NOT NULL,
    thread_root TEXT NOT NULL,
    event_id TEXT NOT NULL,
    position INTEGER NOT NULL,
    PRIMARY KEY(room_id, thread_root, event_id)
) STRICT, WITHOUT ROWID;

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

-- The calls of every room, one row per call, drawn from the room's stored
-- events of calls the way its timeline draws them. `hidden` and `seen` are
-- the user's on this device alone and outlive the row being drawn again.
-- `participants` and `decliners` are JSON arrays of user IDs.
CREATE TABLE call_log(
    room_id TEXT NOT NULL,
    anchor TEXT NOT NULL,
    started_at INTEGER NOT NULL,
    ended_at INTEGER,
    started_by TEXT NOT NULL,
    intent INTEGER,
    outcome INTEGER NOT NULL,
    is_open INTEGER NOT NULL,
    participants TEXT NOT NULL,
    decliners TEXT NOT NULL,
    hidden INTEGER NOT NULL,
    seen INTEGER NOT NULL,
    PRIMARY KEY(room_id, anchor)
) STRICT, WITHOUT ROWID;
CREATE INDEX call_log_by_time ON call_log(started_at, room_id, anchor);

-- The memberships of calls that came as state, by event: the room's state
-- keeps only the latest of each key, and a sync that skips events brings
-- some of them only as that, yet the call log is drawn from every one.
CREATE TABLE call_state_events(
    room_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    raw BLOB NOT NULL,
    PRIMARY KEY(room_id, event_id)
) STRICT, WITHOUT ROWID;

-- What the homeserver said about a web page a message links to, by its URL,
-- with when it said so. `open_graph` is the answer's JSON, and NULL where the
-- server could not preview the page.
CREATE TABLE link_previews(
    url TEXT PRIMARY KEY NOT NULL,
    fetched_at INTEGER NOT NULL,
    open_graph TEXT
) STRICT, WITHOUT ROWID;
CREATE INDEX link_previews_by_age ON link_previews(fetched_at);
