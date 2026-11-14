//! What the workload behind the fixture can't leave behind, written into a copy
//! of it the way the SDK would have: stores that won't open or that a later
//! SDK wrote, requests acting on local echoes, and read markers out of reach.

use super::{
    CRYPTO_STORE, EVENT_CACHE_STORE, ImportError, LegacyError, MEDIA_STORE, POSITION_FILE,
    STATE_STORE, check_old_stores, is_pending,
    tests::{Fixture, database, import, lease_of, must, pending, try_import},
};
use crate::accounts::layout::AccountDir;
use crate::rooms::{account::AccountView, event_log, push::RoomPush, unread};
use matrix_sdk_base::store::{
    DependentQueuedRequestKind, SentRequestKey, SerializableEventContent,
};
use meteor_crypto_store::OlmStore;
use meteor_store::{MetaKey, ReadTx, RoomRow, SendKind, SendRow, Store, SyncConnection};
use ruma::{
    OwnedEventId, OwnedRoomId, OwnedUserId,
    events::StateEventType,
    events::{AnyMessageLikeEventContent, room::message::RoomMessageEventContent},
    owned_event_id,
    serde::Raw,
};
use rusqlite::{Connection, params};
use serde_json::{Value, json};
use std::fs;

const QUEUED_TEXT: &str = "Queued text";

fn sdk_store(dir: &AccountDir, file: &str) -> Connection {
    must(Connection::open(dir.store().join(file)))
}

fn set_version(dir: &AccountDir, file: &str, version: u8) {
    let changed = sdk_store(dir, file).execute(
        "UPDATE kv SET value = ?1 WHERE key = 'version'",
        [vec![version]],
    );
    assert_eq!(must(changed), 1);
}

fn own_files(dir: &AccountDir) -> Vec<(String, Vec<u8>)> {
    [STATE_STORE, EVENT_CACHE_STORE, MEDIA_STORE, CRYPTO_STORE]
        .into_iter()
        .map(|file| (file.to_owned(), must(fs::read(dir.store().join(file)))))
        .collect()
}

fn assert_untouched(dir: &AccountDir, before: &[(String, Vec<u8>)]) {
    assert_eq!(own_files(dir), before);
    assert!(pending(dir));
    assert!(!database(dir).exists());
    assert!(!staged(dir).exists());
}

fn staged(dir: &AccountDir) -> std::path::PathBuf {
    super::staging_path(&database(dir))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_store_that_exists_but_fails_to_open_stops_the_import() {
    let fixture = Fixture::copied("import-unreadable");
    let (user_id, dir) = fixture.first_account();
    let media = dir.store().join(MEDIA_STORE);
    must(fs::remove_file(&media));
    must(fs::create_dir(&media));

    let imported = try_import(&lease_of(&dir), &dir, &user_id).await;

    assert!(
        matches!(imported, Err(ImportError::Legacy(LegacyError::Sqlite(_)))),
        "{imported:?}"
    );
    assert!(pending(&dir));
    assert!(!database(&dir).exists());
    assert!(dir.store().join(EVENT_CACHE_STORE).exists());
}

/// Windows reports a file in the middle of a path as nothing being there.
#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped")]
async fn failing_to_look_is_no_answer_to_whether_an_import_is_due() {
    let fixture = Fixture::copied("import-no-look");
    let (user_id, dir) = fixture.first_account();
    let lease = lease_of(&dir);
    let stores = dir.store();
    let aside = stores.with_extension("aside");
    must(fs::rename(&stores, &aside));
    must(fs::write(&stores, b"not a directory"));

    assert!(is_pending(&dir).is_err());
    let imported = try_import(&lease, &dir, &user_id).await;

    assert!(matches!(imported, Err(ImportError::Io(_))), "{imported:?}");
    must(fs::remove_file(&stores));
    must(fs::rename(&aside, &stores));
    assert!(pending(&dir));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_damaged_store_is_lost_and_the_rest_comes_over() {
    let fixture = Fixture::copied("import-damaged-cache");
    let (user_id, dir) = fixture.first_account();
    let cache = dir.store().join(EVENT_CACHE_STORE);
    must(fs::write(&cache, vec![0x5a; 8192]));
    for suffix in ["-wal", "-shm"] {
        let mut name = cache.clone().into_os_string();
        name.push(suffix);
        let _ = fs::remove_file(name);
    }

    import(&dir, &user_id).await;

    assert!(!pending(&dir));
    let store = must(Store::open(database(&dir)).await);
    assert!(!must(store.read(|tx| tx.rooms()).await).is_empty());
    must(store.close().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_store_that_never_got_a_schema_holds_nothing() {
    let fixture = Fixture::copied("import-empty-store");
    let (user_id, dir) = fixture.first_account();
    must(fs::write(dir.store().join(MEDIA_STORE), b""));

    import(&dir, &user_id).await;

    assert!(!pending(&dir));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_schema_no_build_wrote_stays_as_it_is_and_the_other_accounts_go_on() {
    for (name, file, version) in [
        ("import-state-version", STATE_STORE, 16),
        ("import-cache-version", EVENT_CACHE_STORE, 15),
        ("import-media-version", MEDIA_STORE, 3),
        ("import-old-state", STATE_STORE, 14),
    ] {
        let fixture = Fixture::copied(name);
        let accounts = fixture.accounts();
        let (user_id, dir) = fixture.first_account();
        set_version(&dir, file, version);
        let before = own_files(&dir);

        let imported = try_import(&lease_of(&dir), &dir, &user_id).await;

        assert!(
            matches!(
                &imported,
                Err(ImportError::Legacy(LegacyError::UnknownVersion { store, found }))
                    if *store == file && *found == version
            ),
            "{imported:?}"
        );
        assert_untouched(&dir, &before);
        for (other_user, other_dir) in &accounts {
            if *other_user != user_id {
                import(other_dir, other_user).await;
                assert!(!pending(other_dir));
            }
        }
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_crypto_store_no_build_wrote_is_refused_before_anything_upgrades_it() {
    let fixture = Fixture::copied("import-crypto-version");
    let (user_id, dir) = fixture.first_account();
    set_version(&dir, CRYPTO_STORE, 20);
    let before = own_files(&dir);

    let checked = check_old_stores(&lease_of(&dir), &dir, &user_id).await;

    assert!(
        matches!(
            &checked,
            Err(ImportError::Legacy(LegacyError::UnknownVersion { store, found: 20 }))
                if *store == CRYPTO_STORE
        ),
        "{checked:?}"
    );
    assert_untouched(&dir, &before);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_rooms_connection_goes_on_where_the_sdk_left_off() {
    let fixture = Fixture::copied("import-position");
    let (user_id, dir) = fixture.first_account();
    let key = format!("sliding_sync_store::room-list::{user_id}::instance");
    let stored: Vec<u8> = must(sdk_store(&dir, CRYPTO_STORE).query_row(
        "SELECT value FROM kv WHERE key = ?1",
        [key],
        |row| row.get(0),
    ));
    let stored: Value = must(serde_json::from_slice(&stored));

    import(&dir, &user_id).await;

    let store = must(Store::open(database(&dir)).await);
    let pos = must(store.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await);
    assert_eq!(pos.as_deref(), stored["pos"].as_str());
    assert!(pos.is_some());
    let e2ee = must(store.read(|tx| tx.sync_pos(SyncConnection::E2ee)).await);
    assert_eq!(e2ee, None);
    must(store.close().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_position_outlives_the_upgrade_of_the_crypto_store() {
    let fixture = Fixture::copied("import-position-upgrade");
    let (user_id, dir) = fixture.first_account();
    let key = format!("sliding_sync_store::room-list::{user_id}::instance");
    let position_in_store = || -> Option<Vec<u8>> {
        let read = sdk_store(&dir, CRYPTO_STORE).query_row(
            "SELECT value FROM kv WHERE key = ?1",
            [&key],
            |row| row.get(0),
        );
        read.ok()
    };
    let Some(stored) = position_in_store() else {
        panic!("the fixture has no position");
    };
    let stored: Value = must(serde_json::from_slice(&stored));

    must(check_old_stores(&lease_of(&dir), &dir, &user_id).await);
    drop(must(OlmStore::open(dir.store(), "main").await));
    assert_eq!(position_in_store(), None, "the upgrade no longer drops it");
    import(&dir, &user_id).await;

    let store = must(Store::open(database(&dir)).await);
    let pos = must(store.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await);
    assert_eq!(pos.as_deref(), stored["pos"].as_str());
    must(store.close().await);
    assert!(!dir.store().join(POSITION_FILE).exists());
}

/// The server won't tell a connection going on what it told the old one.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lost_state_store_leaves_the_position_behind() {
    let fixture = Fixture::copied("import-position-lost");
    let (user_id, dir) = fixture.first_account();
    let state = dir.store().join(STATE_STORE);
    for suffix in ["-wal", "-shm"] {
        let mut name = state.clone().into_os_string();
        name.push(suffix);
        let _ = fs::remove_file(name);
    }
    must(fs::write(&state, vec![0x5a; 8192]));

    import(&dir, &user_id).await;

    let store = must(Store::open(database(&dir)).await);
    let pos = must(store.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await);
    assert_eq!(pos, None);
    assert!(must(store.read(|tx| tx.meta(MetaKey::LegacyImported)).await).is_some());
    must(store.close().await);
}

/// What a room's queue looks like in the fixture: a text and an attachment.
struct QueuedRoom {
    id: Vec<u8>,
    text: String,
    attachment: String,
}

fn queued_room(dir: &AccountDir) -> QueuedRoom {
    let state = sdk_store(dir, STATE_STORE);
    let (id, text): (Vec<u8>, String) = must(state.query_row(
        "SELECT room_id, transaction_id FROM send_queue_events
         WHERE CAST(content AS TEXT) LIKE ?1",
        [format!("%{QUEUED_TEXT}%")],
        |row| Ok((row.get(0)?, row.get(1)?)),
    ));
    let attachment: String = must(state.query_row(
        "SELECT own_transaction_id FROM dependent_send_queue_events
         WHERE CAST(content AS TEXT) LIKE '%FinishUpload%'",
        [],
        |row| row.get(0),
    ));
    QueuedRoom {
        id,
        text,
        attachment,
    }
}

fn add_dependent(
    dir: &AccountDir,
    room: &QueuedRoom,
    parent: &str,
    own: &str,
    parent_key: Option<Vec<u8>>,
    kind: &DependentQueuedRequestKind,
) {
    let content = must(serde_json::to_vec(kind));
    let added = sdk_store(dir, STATE_STORE).execute(
        "INSERT INTO dependent_send_queue_events
            (room_id, parent_transaction_id, own_transaction_id, parent_key, content, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5, 1000)",
        params![room.id, parent, own, parent_key, content],
    );
    must(added);
}

fn edit_to(body: &str) -> DependentQueuedRequestKind {
    let content =
        AnyMessageLikeEventContent::RoomMessage(RoomMessageEventContent::text_plain(body));
    DependentQueuedRequestKind::EditEvent {
        new_content: must(SerializableEventContent::new(&content)),
    }
}

fn reaction() -> DependentQueuedRequestKind {
    DependentQueuedRequestKind::ReactEvent {
        key: "+1".to_owned(),
    }
}

fn sent_as(event_id: OwnedEventId) -> Vec<u8> {
    let content =
        AnyMessageLikeEventContent::RoomMessage(RoomMessageEventContent::text_plain("sent"));
    let key = SentRequestKey::Event {
        event_id,
        event: must(Raw::new(&content)).cast_unchecked(),
        event_type: "m.room.message".to_owned(),
    };
    must(serde_json::to_vec(&key))
}

async fn imported_sends(dir: &AccountDir, user_id: &OwnedUserId) -> Vec<SendRow> {
    import(dir, user_id).await;
    let store = must(Store::open(database(dir)).await);
    let rows = must(store.read(|tx| tx.all_sends()).await);
    must(store.close().await);
    rows
}

fn payload(row: &SendRow) -> String {
    String::from_utf8_lossy(&row.payload).into_owned()
}

fn outbox_entries(dir: &AccountDir) -> usize {
    let outbox = dir.native().join("media").join("outbox");
    fs::read_dir(outbox).map_or(0, Iterator::count)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_of_an_unsent_message_goes_out_in_its_place() {
    let fixture = Fixture::copied("import-offline-edit");
    let (user_id, dir) = fixture.first_account();
    let room = queued_room(&dir);
    add_dependent(
        &dir,
        &room,
        &room.text,
        "edit-1",
        None,
        &edit_to("first try"),
    );
    add_dependent(
        &dir,
        &room,
        &room.text,
        "edit-2",
        None,
        &edit_to("second try"),
    );

    let rows = imported_sends(&dir, &user_id).await;

    let text = rows.iter().find(|row| row.txn_id.as_str() == room.text);
    let Some(text) = text else {
        panic!("the message lost its transaction ID: {rows:?}");
    };
    assert!(payload(text).contains("second try"), "{}", payload(text));
    assert!(!payload(text).contains(QUEUED_TEXT));
    assert!(!rows.iter().any(|row| row.kind == SendKind::Edit));
    assert!(!rows.iter().any(|row| payload(row).contains(QUEUED_TEXT)));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_of_an_unsent_message_keeps_it_and_what_waits_for_it_from_going() {
    let fixture = Fixture::copied("import-offline-redaction");
    let (user_id, dir) = fixture.first_account();
    let room = queued_room(&dir);
    add_dependent(&dir, &room, &room.text, "react", None, &reaction());
    add_dependent(&dir, &room, &room.text, "edit", None, &edit_to("edited"));
    let redaction = DependentQueuedRequestKind::RedactEvent;
    add_dependent(&dir, &room, &room.text, "redact", None, &redaction);
    add_dependent(&dir, &room, &room.text, "too-late", None, &reaction());

    let rows = imported_sends(&dir, &user_id).await;

    assert!(!rows.iter().any(|row| row.txn_id.as_str() == room.text));
    for kind in [SendKind::Redaction, SendKind::Reaction, SendKind::Edit] {
        assert!(!rows.iter().any(|row| row.kind == kind), "{rows:?}");
    }
    assert!(rows.iter().any(|row| row.kind == SendKind::Upload));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_of_an_unsent_attachment_takes_its_upload_along() {
    let fixture = Fixture::copied("import-offline-file-redaction");
    let (user_id, dir) = fixture.first_account();
    let room = queued_room(&dir);
    let redaction = DependentQueuedRequestKind::RedactEvent;
    add_dependent(&dir, &room, &room.attachment, "redact", None, &redaction);

    let rows = imported_sends(&dir, &user_id).await;

    assert!(
        !rows.iter().any(|row| row.kind == SendKind::Upload),
        "{rows:?}"
    );
    assert!(
        !rows
            .iter()
            .any(|row| row.txn_id.as_str() == room.attachment)
    );
    assert!(rows.iter().any(|row| row.txn_id.as_str() == room.text));
    assert_eq!(outbox_entries(&dir), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_or_a_redaction_of_what_went_out_still_goes_to_the_server() {
    let fixture = Fixture::copied("import-acting-on-sent");
    let (user_id, dir) = fixture.first_account();
    let room = queued_room(&dir);
    let edited = sent_as(owned_event_id!("$edited:localhost"));
    add_dependent(
        &dir,
        &room,
        "gone-1",
        "edit",
        Some(edited),
        &edit_to("changed"),
    );
    let redacted = sent_as(owned_event_id!("$redacted:localhost"));
    let redaction = DependentQueuedRequestKind::RedactEvent;
    add_dependent(&dir, &room, "gone-2", "redact", Some(redacted), &redaction);

    let rows = imported_sends(&dir, &user_id).await;

    let of = |txn: &str| rows.iter().find(|row| row.txn_id.as_str() == txn);
    let edit = of("edit").map(|row| (row.kind, payload(row)));
    assert!(matches!(&edit, Some((SendKind::Edit, text)) if text.contains("$edited:localhost")));
    let redaction = of("redact").map(|row| (row.kind, payload(row)));
    assert!(
        matches!(&redaction, Some((SendKind::Redaction, text)) if text.contains("$redacted:localhost"))
    );
}

/// Someone who has sent nothing: reads end only on what the marker names.
fn a_reader() -> OwnedUserId {
    must("@reader:localhost".try_into())
}

fn room_with_events(dir: &AccountDir) -> OwnedRoomId {
    let cache = sdk_store(dir, EVENT_CACHE_STORE);
    let id: Vec<u8> = must(cache.query_row(
        "SELECT linked_chunk_id FROM event_chunks GROUP BY linked_chunk_id
         ORDER BY COUNT(*) DESC LIMIT 1",
        [],
        |row| row.get(0),
    ));
    must(String::from_utf8_lossy(&id).as_ref().try_into())
}

fn set_read_receipts(dir: &AccountDir, room_id: &OwnedRoomId, receipts: Value) {
    let state = sdk_store(dir, STATE_STORE);
    let rows: Vec<(Vec<u8>, Vec<u8>)> = {
        let mut statement = must(state.prepare("SELECT room_id, data FROM room_info"));
        let rows = must(statement.query_map([], |row| Ok((row.get(0)?, row.get(1)?))));
        rows.map(must).collect()
    };
    for (key, data) in rows {
        let mut info: Value = must(serde_json::from_slice(&data));
        if info["room_id"] == room_id.as_str() {
            info["read_receipts"] = receipts.clone();
            let data = must(serde_json::to_vec(&info));
            must(state.execute(
                "UPDATE room_info SET data = ?1 WHERE room_id = ?2",
                params![data, key],
            ));
        }
    }
}

/// Puts a gap in the room's newest chunk, in front of its newest event, and
/// returns the message before the room's last one. The fixture's room ends in
/// that last message and two membership changes.
fn split_newest_off(dir: &AccountDir, room_id: &OwnedRoomId) -> String {
    let cache = sdk_store(dir, EVENT_CACHE_STORE);
    let key = room_id.as_bytes();
    let (tail, highest): (i64, i64) = must(cache.query_row(
        "SELECT (SELECT id FROM linked_chunks WHERE linked_chunk_id = ?1 AND next IS NULL),
                (SELECT MAX(id) FROM linked_chunks WHERE linked_chunk_id = ?1)",
        [key],
        |row| Ok((row.get(0)?, row.get(1)?)),
    ));
    let newest: Vec<(i64, String)> = {
        let mut statement = must(cache.prepare(
            "SELECT position, event_id FROM event_chunks
             WHERE linked_chunk_id = ?1 AND chunk_id = ?2 ORDER BY position DESC LIMIT 4",
        ));
        let rows =
            must(statement.query_map(params![key, tail], |row| Ok((row.get(0)?, row.get(1)?))));
        rows.map(must).collect()
    };
    let (gap, moved) = (highest + 1, highest + 2);
    must(cache.execute_batch("PRAGMA foreign_keys = OFF"));
    must(cache.execute(
        "INSERT INTO linked_chunks VALUES (?1, ?2, ?3, ?4, 'G'), (?1, ?4, ?2, NULL, 'E')",
        params![key, gap, tail, moved],
    ));
    must(cache.execute(
        "UPDATE linked_chunks SET next = ?1 WHERE linked_chunk_id = ?2 AND id = ?3",
        params![gap, key, tail],
    ));
    must(cache.execute(
        "INSERT INTO gap_chunks VALUES (?1, ?2, ?3)",
        params![key, gap, must(serde_json::to_vec("a-token"))],
    ));
    must(cache.execute(
        "UPDATE event_chunks SET chunk_id = ?1, position = 0
         WHERE linked_chunk_id = ?2 AND chunk_id = ?3 AND position = ?4",
        params![moved, key, tail, newest[0].0],
    ));
    newest[3].1.clone()
}

struct Counts {
    notifications: u64,
    highlights: u64,
    messages: u64,
}

fn counts_of(room: &RoomRow) -> (u64, u64, u64) {
    (
        room.notification_count,
        room.highlight_count,
        room.unread_messages,
    )
}

fn recounted(tx: &ReadTx<'_>, room_id: &OwnedRoomId, user_id: &OwnedUserId) -> (u64, u64, u64) {
    let recount = || -> Result<(u64, u64, u64), meteor_store::StoreError> {
        let Some(mut room) = tx.room(room_id)? else {
            panic!("the room is gone");
        };
        let account = AccountView::read(tx, user_id)?;
        let push = RoomPush::of(tx, &room, &account)?;
        unread::recount(tx, &room, &push, &account)?.store_in(&mut room);
        Ok(counts_of(&room))
    };
    must(recount())
}

fn receipts(counts: &Counts, read: &str) -> Value {
    json!({
        "num_unread": counts.messages,
        "num_notifications": counts.notifications,
        "num_mentions": counts.highlights,
        "latest_active": { "event_id": read },
        "pending": [],
    })
}

fn message(id: &str, body: &str) -> Raw<ruma::events::AnySyncTimelineEvent> {
    let event = json!({
        "type": "m.room.message",
        "event_id": id,
        "sender": "@someone:localhost",
        "origin_server_ts": 4_000_000_000_000_u64,
        "content": { "msgtype": "m.text", "body": body },
    });
    must(Raw::from_json_string(event.to_string()))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_marker_beyond_the_stored_events_keeps_the_counts_of_the_sdk() {
    let fixture = Fixture::copied("import-marker-out-of-reach");
    let (_, dir) = fixture.first_account();
    let reader = a_reader();
    let room_id = room_with_events(&dir);
    let counts = Counts {
        notifications: 7,
        highlights: 2,
        messages: 30,
    };
    set_read_receipts(&dir, &room_id, receipts(&counts, "$out-of-reach:localhost"));

    import(&dir, &reader).await;

    let store = must(Store::open(database(&dir)).await);
    let (read_room, read_user) = (room_id.clone(), reader.clone());
    let (stored, again) = must(
        store
            .read(move |tx| {
                let stored = tx.room(&read_room)?.as_ref().map(counts_of);
                Ok((stored, recounted(tx, &read_room, &read_user)))
            })
            .await,
    );
    assert_eq!(stored, Some((7, 2, 30)));
    assert_eq!(again, (7, 2, 30), "a recount took the counts away");

    let (write_room, fresh) = (room_id.clone(), message("$new:localhost", "new"));
    let own_user = reader.clone();
    must(
        store
            .write_replayable(move |tx| {
                event_log::append_live(tx, &write_room, &[fresh], None, false, &own_user).map(drop)
            })
            .await,
    );
    let (read_room, read_user) = (room_id.clone(), reader.clone());
    let on_top = must(
        store
            .read(move |tx| Ok(recounted(tx, &read_room, &read_user)))
            .await,
    );
    assert_eq!(on_top.2, 31, "a new message goes on top of the baseline");

    let write_room = room_id.clone();
    must(
        store
            .write_replayable(move |tx| {
                let Some(mut room) = tx.room(&write_room)? else {
                    return Ok(());
                };
                room.read_up_to = Some(owned_event_id!("$new:localhost"));
                tx.put_room(&room)
            })
            .await,
    );
    let (read_room, read_user) = (room_id.clone(), reader.clone());
    let read = must(
        store
            .read(move |tx| Ok(recounted(tx, &read_room, &read_user)))
            .await,
    );
    assert_eq!(
        read,
        (0, 0, 0),
        "reading it all leaves nothing of the baseline"
    );
    must(store.close().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_the_sdk_stored_of_the_user_tells_if_the_rules_can_judge() {
    let fixture = Fixture::copied("import-own-member");
    let (user_id, dir) = fixture.first_account();
    import(&dir, &user_id).await;

    let store = must(Store::open(database(&dir)).await);
    let rooms = must(
        store
            .read(move |tx| {
                let mut rooms = Vec::new();
                for room in tx.rooms()? {
                    let own_state = tx.state_event(
                        &room.room_id,
                        &StateEventType::RoomMember,
                        user_id.as_str(),
                    )?;
                    rooms.push((room.own_member_known, own_state.is_some()));
                }
                Ok(rooms)
            })
            .await,
    );
    must(store.close().await);
    assert!(rooms.iter().any(|(known, _)| *known), "{rooms:?}");
    assert!(
        rooms.iter().all(|(known, stored)| known == stored),
        "{rooms:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_counts_of_the_sdk_go_when_the_marker_they_belong_to_moves() {
    let fixture = Fixture::copied("import-marker-moved");
    let (_, dir) = fixture.first_account();
    let reader = a_reader();
    let room_id = room_with_events(&dir);
    let counts = Counts {
        notifications: 1000,
        highlights: 1000,
        messages: 1000,
    };
    set_read_receipts(&dir, &room_id, receipts(&counts, "$out-of-reach:localhost"));

    import(&dir, &reader).await;

    let store = must(Store::open(database(&dir)).await);
    let write_room = room_id.clone();
    must(
        store
            .write_replayable(move |tx| {
                let Some(mut room) = tx.room(&write_room)? else {
                    return Ok(());
                };
                room.read_up_to = Some(owned_event_id!("$also-out-of-reach:localhost"));
                tx.put_room(&room)
            })
            .await,
    );
    let (read_room, read_user) = (room_id.clone(), reader.clone());
    let moved = must(
        store
            .read(move |tx| Ok(recounted(tx, &read_room, &read_user)))
            .await,
    );
    assert!(moved.2 < 1000, "{moved:?}");
    must(store.close().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_marker_no_event_leads_to_shows_no_unread_the_sdk_did_not_have() {
    let fixture = Fixture::copied("import-nothing-unread");
    let (_, dir) = fixture.first_account();
    let reader = a_reader();
    let room_id = room_with_events(&dir);
    let counts = Counts {
        notifications: 0,
        highlights: 0,
        messages: 0,
    };
    set_read_receipts(&dir, &room_id, receipts(&counts, "$out-of-reach:localhost"));

    import(&dir, &reader).await;

    let store = must(Store::open(database(&dir)).await);
    let read_room = room_id.clone();
    let room = must(store.read(move |tx| tx.room(&read_room)).await);
    assert_eq!(room.as_ref().map(counts_of), Some((0, 0, 0)));
    must(store.close().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_on_the_way_to_the_marker_keeps_the_counts_until_it_closes() {
    let fixture = Fixture::copied("import-gap-to-marker");
    let (_, dir) = fixture.first_account();
    let reader = a_reader();
    let room_id = room_with_events(&dir);
    let second_to_last_message = split_newest_off(&dir, &room_id);
    let counts = Counts {
        notifications: 5,
        highlights: 1,
        messages: 9,
    };
    set_read_receipts(&dir, &room_id, receipts(&counts, &second_to_last_message));

    import(&dir, &reader).await;

    let store = must(Store::open(database(&dir)).await);
    let (read_room, read_user) = (room_id.clone(), reader.clone());
    let again = must(
        store
            .read(move |tx| Ok(recounted(tx, &read_room, &read_user)))
            .await,
    );
    assert_eq!(again, (5, 1, 9));

    let (write_room, own_user) = (room_id.clone(), reader.clone());
    must(
        store
            .write_replayable(move |tx| {
                let chunks = tx.chunks(&write_room)?;
                let Some(gap) = chunks
                    .iter()
                    .find(|row| row.gap_token.as_deref() == Some("a-token"))
                else {
                    panic!("the gap did not come over");
                };
                event_log::fill_gap(tx, gap, &[], None, &own_user).map(drop)
            })
            .await,
    );
    let (read_room, read_user) = (room_id.clone(), reader.clone());
    let connected = must(
        store
            .read(move |tx| Ok(recounted(tx, &read_room, &read_user)))
            .await,
    );
    assert_eq!(connected.2, 1, "connected, only the last message is unread");
    must(store.close().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_import_numbers_its_chunks_below_zero_and_keeps_their_order() {
    let fixture = Fixture::copied("import-chunk-numbers");
    let (user_id, dir) = fixture.first_account();
    import(&dir, &user_id).await;
    let store = must(Store::open(database(&dir)).await);
    let all_below_zero = must(
        store
            .read(|tx| {
                let mut below_zero = true;
                for room in tx.rooms()? {
                    below_zero &= tx.chunks(&room.room_id)?.iter().all(|row| row.chunk_id < 0);
                }
                Ok(below_zero)
            })
            .await,
    );
    assert!(all_below_zero);
    must(store.close().await);
}
