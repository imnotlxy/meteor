use super::{
    AccountSearchIndex, HitPosition, IndexHit,
    index::{
        HistoryWalk, IndexChange, IndexProgress, InterruptedRead, MessageIndex, ReadPosition,
        RoomProgress,
    },
    open_account_index, query_groups,
};
use crate::client::{
    session::layout::AccountDir,
    testing::{
        homeserver::{
            ROOM_ID, Route, routed_client_with_event_cache_store, routed_client_with_room,
            synced_client, text_event,
        },
        scratch_dir,
    },
};
use matrix_sdk::{
    Client, Room,
    config::SyncSettings,
    deserialized_responses::TimelineEvent,
    linked_chunk::{ChunkIdentifier, LinkedChunkId, Position, Update},
    ruma::{RoomId, serde::Raw},
};
use matrix_sdk_base::event_cache::store::{EventCacheStore, MemoryStore};
use parking_lot::Mutex;
use serde_json::{Value, json};
use std::{collections::BTreeSet, path::Path, sync::Arc};

fn message_index(path: &Path) -> MessageIndex {
    match MessageIndex::open(path) {
        Ok(index) => index,
        Err(error) => panic!("the index should open: {error}"),
    }
}

fn upsert(event_id: &str, room_id: &str, timestamp: i64, text: &str) -> IndexChange {
    IndexChange::Upsert {
        event_id: event_id.to_owned(),
        room_id: room_id.to_owned(),
        timestamp,
        texts: vec![text.to_owned()],
        edits: Vec::new(),
    }
}

fn apply(index: &MessageIndex, changes: Vec<IndexChange>) {
    if let Err(error) = index.apply(changes) {
        panic!("the changes should apply: {error}");
    }
}

pub(super) fn hits(index: &MessageIndex, room_id: &str, query: &str) -> Vec<String> {
    match index.search(room_id, &query_groups(query), None, 50) {
        Ok(hits) => hits.into_iter().map(|hit| hit.event_id).collect(),
        Err(error) => panic!("the search should run: {error}"),
    }
}

#[test]
fn finds_messages_newest_first_in_their_own_room() {
    let dir = scratch_dir("search-index");
    let index = message_index(&dir);
    apply(
        &index,
        vec![
            upsert("$old", "!a", 10, "今天天气很好"),
            upsert("$new", "!a", 30, "天气不错 sunny"),
            upsert("$other", "!b", 20, "天气"),
        ],
    );
    assert_eq!(hits(&index, "!a", "天气"), ["$new", "$old"]);
    assert_eq!(hits(&index, "!a", "天气很好"), ["$old"]);
    assert_eq!(hits(&index, "!a", "sunny 天气"), ["$new"]);
    assert_eq!(hits(&index, "!b", "天气"), ["$other"]);
}

#[test]
fn a_phrase_does_not_span_two_texts_of_a_message() {
    let dir = scratch_dir("search-index");
    let index = message_index(&dir);
    apply(
        &index,
        vec![IndexChange::Upsert {
            event_id: "$file".to_owned(),
            room_id: "!a".to_owned(),
            timestamp: 1,
            texts: vec!["看看这个".to_owned(), "文件.pdf".to_owned()],
            edits: Vec::new(),
        }],
    );
    assert_eq!(hits(&index, "!a", "文件"), ["$file"]);
    assert!(hits(&index, "!a", "这个文件").is_empty());
}

#[test]
fn writing_a_message_again_replaces_it() {
    let dir = scratch_dir("search-index");
    let index = message_index(&dir);
    apply(&index, vec![upsert("$a", "!a", 1, "before")]);
    apply(&index, vec![upsert("$a", "!a", 1, "after")]);
    assert!(hits(&index, "!a", "before").is_empty());
    assert_eq!(hits(&index, "!a", "after"), ["$a"]);
}

#[test]
fn removing_a_message_takes_it_out() {
    let dir = scratch_dir("search-index");
    let index = message_index(&dir);
    apply(&index, vec![upsert("$a", "!a", 1, "gone soon")]);
    apply(
        &index,
        vec![IndexChange::Remove {
            event_id: "$a".to_owned(),
            room_id: "!a".to_owned(),
        }],
    );
    assert!(hits(&index, "!a", "gone").is_empty());
}

#[test]
fn removing_a_message_does_not_reach_into_another_room() {
    let dir = scratch_dir("search-index");
    let index = message_index(&dir);
    apply(&index, vec![upsert("$a", "!a", 1, "still here")]);
    apply(
        &index,
        vec![IndexChange::Remove {
            event_id: "$a".to_owned(),
            room_id: "!b".to_owned(),
        }],
    );
    assert_eq!(hits(&index, "!a", "here"), ["$a"]);
}

#[test]
fn pages_go_through_messages_of_the_same_time_without_gaps() -> Result<(), String> {
    let dir = scratch_dir("search-index");
    let index = message_index(&dir);
    let changes = (0..7)
        .map(|number| upsert(&format!("${number}"), "!a", 5 - number / 3, "word"))
        .collect();
    apply(&index, changes);

    let groups = query_groups("word");
    let mut position: Option<HitPosition> = None;
    let mut found = Vec::new();
    loop {
        let page = index
            .search("!a", &groups, position.as_ref(), 2)
            .map_err(|error| error.to_string())?;
        if page.is_empty() {
            break;
        }
        for IndexHit {
            event_id,
            timestamp,
        } in page
        {
            let position = position.get_or_insert_with(HitPosition::default);
            if position.timestamp != timestamp {
                position.timestamp = timestamp;
                position.seen_at_timestamp.clear();
            }
            position.seen_at_timestamp.push(event_id.clone());
            found.push(event_id);
        }
    }
    found.sort();
    assert_eq!(found, ["$0", "$1", "$2", "$3", "$4", "$5", "$6"]);
    Ok(())
}

#[test]
fn survives_being_closed_and_opened_again_with_its_progress() {
    let dir = scratch_dir("search-index");
    let progress = IndexProgress {
        rooms: [(
            "!a".to_owned(),
            RoomProgress {
                newest_read: Some(ReadPosition {
                    chunk: 4,
                    event_id: "$newest".to_owned(),
                }),
                undecrypted: ["$utd".to_owned()].into(),
                interrupted_read: Some(InterruptedRead {
                    newest: ReadPosition {
                        chunk: 9,
                        event_id: "$top".to_owned(),
                    },
                    reached: ReadPosition {
                        chunk: 6,
                        event_id: "$middle".to_owned(),
                    },
                }),
                oldest_indexed: Some(12),
                history_complete: true,
                history_walks: vec![HistoryWalk {
                    gap: "gap".to_owned(),
                    from: "further".to_owned(),
                }],
                walked_gaps: ["walked".to_owned()].into(),
            },
        )]
        .into(),
    };
    {
        let index = message_index(&dir);
        apply(&index, vec![upsert("$a", "!a", 1, "持久")]);
        if let Err(error) = index.write_progress(&progress) {
            panic!("the progress should save: {error}");
        }
    }
    let index = message_index(&dir);
    assert_eq!(hits(&index, "!a", "持久"), ["$a"]);
    assert_eq!(index.read_progress(), progress);
}

#[test]
fn files_that_do_not_read_as_an_index_start_it_over() {
    let dir = scratch_dir("search-index");
    let path = dir.join("index");
    {
        let index = message_index(&path);
        apply(&index, vec![upsert("$a", "!a", 1, "private")]);
    }
    for file in [".managed.json", "meta.json", "progress.json"] {
        if let Err(error) = std::fs::write(path.join(file), b"MSI1\x00\xff not json") {
            panic!("overwriting {file} failed: {error}");
        }
    }

    let reopened = account_search_index(&path);

    assert!(hits(&reopened.index, "!a", "private").is_empty());
    apply(&reopened.index, vec![upsert("$b", "!a", 2, "private")]);
    assert_eq!(hits(&reopened.index, "!a", "private"), ["$b"]);
}

#[test]
fn an_index_in_use_is_left_alone() {
    let dir = scratch_dir("search-index");
    let path = dir.join("index");
    let index = account_search_index(&path);
    apply(&index.index, vec![upsert("$a", "!a", 1, "precious")]);

    assert!(AccountSearchIndex::open(&path).is_err());

    assert_eq!(hits(&index.index, "!a", "precious"), ["$a"]);
    apply(&index.index, vec![upsert("$b", "!a", 2, "precious")]);
    assert_eq!(hits(&index.index, "!a", "precious"), ["$b", "$a"]);
}

pub(super) fn the_room(client: &Client) -> Room {
    let room_id = match RoomId::parse(ROOM_ID) {
        Ok(room_id) => room_id,
        Err(error) => panic!("invalid room id: {error:?}"),
    };
    match client.get_room(&room_id) {
        Some(room) => room,
        None => panic!("the synced room is missing"),
    }
}

pub(super) fn account_search_index(path: &Path) -> AccountSearchIndex {
    match AccountSearchIndex::open(path) {
        Ok(index) => index,
        Err(error) => panic!("the index should open: {error}"),
    }
}

async fn indexed(client: &Client, index: &AccountSearchIndex) -> Room {
    let room = the_room(client);
    if let Err(error) = index.catch_up(&room).await {
        panic!("indexing should work: {error}");
    }
    room
}

fn edit_of(target: &str, event_id: &str, body: &str, timestamp: u64) -> Value {
    let mut edit = text_event(event_id, &format!("* {body}"), timestamp);
    edit["content"]["m.new_content"] = json!({ "msgtype": "m.text", "body": body });
    edit["content"]["m.relates_to"] = json!({ "rel_type": "m.replace", "event_id": target });
    edit
}

fn redaction_of(target: &str, event_id: &str, timestamp: u64) -> Value {
    let mut redaction = text_event(event_id, "", timestamp);
    redaction["type"] = json!("m.room.redaction");
    redaction["content"] = json!({ "redacts": target });
    redaction["redacts"] = json!(target);
    redaction
}

/// A synced client and what its next sync is to bring.
async fn live_client(timeline: Vec<Value>) -> (Client, Arc<Mutex<Vec<Value>>>) {
    let later = Arc::new(Mutex::new(Vec::new()));
    let routed_later = later.clone();
    let (client, _requests) =
        routed_client_with_room(timeline, Vec::new(), Vec::new(), move |line| {
            if !line.contains("/sync") {
                return None;
            }
            let events = std::mem::take(&mut *routed_later.lock());
            (!events.is_empty()).then(|| {
                Route::ok(json!({
                    "next_batch": "later",
                    "rooms": { "join": { ROOM_ID: { "timeline": { "events": events } } } },
                }))
            })
        })
        .await;
    (client, later)
}

async fn sync_in(client: &Client, later: &Mutex<Vec<Value>>, events: Vec<Value>) {
    let mut updates = client.event_cache().subscribe_to_room_generic_updates();
    *later.lock() = events;
    if let Err(error) = client.sync_once(SyncSettings::new()).await {
        panic!("syncing failed: {error:?}");
    }
    if let Err(error) = updates.recv().await {
        panic!("the event cache should report the sync: {error}");
    }
}

/// A client whose event cache holds one chunk per entry of `chunks`, numbered
/// from 0 and oldest first, of which only the last is in memory.
async fn client_with_chunks(chunks: Vec<Vec<Value>>) -> Client {
    let Ok(room_id) = RoomId::parse(ROOM_ID) else {
        panic!("the test room's id is valid");
    };
    let mut updates = Vec::new();
    for (index, events) in chunks.into_iter().enumerate() {
        let new = ChunkIdentifier::new(index as u64);
        let previous = index
            .checked_sub(1)
            .map(|previous| ChunkIdentifier::new(previous as u64));
        updates.push(Update::NewItemsChunk {
            previous,
            new,
            next: None,
        });
        updates.push(Update::PushItems {
            at: Position::new(new, 0),
            items: events.iter().map(timeline_event).collect(),
        });
    }
    let store = MemoryStore::new();
    if let Err(error) = store
        .handle_linked_chunk_updates(LinkedChunkId::Room(&room_id), updates)
        .await
    {
        panic!("seeding the store failed: {error}");
    }
    let (client, _requests) =
        routed_client_with_event_cache_store(ROOM_ID, Arc::new(store), |_| None).await;
    client
}

fn timeline_event(event: &Value) -> TimelineEvent {
    match Raw::from_json_string(event.to_string()) {
        Ok(raw) => TimelineEvent::from_plaintext(raw),
        Err(error) => panic!("the test event should be JSON: {error}"),
    }
}

async fn read_up_to(index: &AccountSearchIndex, position: ReadPosition) {
    index.state.lock().await.progress.rooms.insert(
        ROOM_ID.to_owned(),
        RoomProgress {
            newest_read: Some(position),
            history_complete: true,
            ..RoomProgress::default()
        },
    );
}

#[cfg(unix)]
fn set_writable(dir: &Path, writable: bool) {
    use std::os::unix::fs::PermissionsExt;
    let mode = if writable { 0o700 } else { 0o500 };
    if let Err(error) = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(mode)) {
        panic!("changing the directory's mode failed: {error}");
    }
}

#[tokio::test(flavor = "current_thread")]
async fn indexes_the_messages_of_a_room_once_caught_up() {
    let client = synced_client(
        vec![
            text_event("$a", "今天天气很好", 1),
            text_event("$b", "the weather is fine", 2),
        ],
        || json!({}),
    )
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    indexed(&client, &index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "天气"), ["$a"]);
    assert_eq!(hits(&index.index, ROOM_ID, "WEATHER"), ["$b"]);
}

#[tokio::test(flavor = "current_thread")]
async fn notices_emotes_and_file_names_are_found() {
    let mut notice = text_event("$notice", "bot notice", 1);
    notice["content"]["msgtype"] = json!("m.notice");
    let mut emote = text_event("$emote", "waves hello", 2);
    emote["content"]["msgtype"] = json!("m.emote");
    let mut file = text_event("$file", "see the caption", 3);
    file["content"] = json!({
        "msgtype": "m.file",
        "body": "see the caption",
        "filename": "budget.xlsx",
        "url": "mxc://example.org/file",
    });
    let client = synced_client(vec![notice, emote, file], || json!({})).await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    indexed(&client, &index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "notice"), ["$notice"]);
    assert_eq!(hits(&index.index, ROOM_ID, "waves"), ["$emote"]);
    assert_eq!(hits(&index.index, ROOM_ID, "caption"), ["$file"]);
    assert_eq!(hits(&index.index, ROOM_ID, "budget"), ["$file"]);
}

#[tokio::test(flavor = "current_thread")]
async fn an_edit_replaces_the_text_of_its_message() {
    let client = synced_client(
        vec![
            text_event("$a", "first draft", 1),
            edit_of("$a", "$edit", "final wording", 2),
        ],
        || json!({}),
    )
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    indexed(&client, &index).await;
    assert!(hits(&index.index, ROOM_ID, "draft").is_empty());
    assert_eq!(hits(&index.index, ROOM_ID, "wording"), ["$a"]);
}

#[tokio::test(flavor = "current_thread")]
async fn an_edit_by_someone_else_changes_nothing() {
    let mut forged = edit_of("$a", "$edit", "forged wording", 2);
    forged["sender"] = json!("@mallory:localhost");
    let client = synced_client(vec![text_event("$a", "honest text", 1), forged], || {
        json!({})
    })
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    indexed(&client, &index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "honest"), ["$a"]);
    assert!(hits(&index.index, ROOM_ID, "forged").is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn a_redaction_takes_the_message_out() {
    let client = synced_client(
        vec![
            text_event("$a", "regrettable words", 1),
            text_event("$b", "regrettable but kept", 2),
            redaction_of("$a", "$redaction", 3),
        ],
        || json!({}),
    )
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    indexed(&client, &index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "regrettable"), ["$b"]);
}

#[tokio::test(flavor = "current_thread")]
async fn a_redaction_also_drops_what_was_indexed_earlier() {
    let client = synced_client(vec![redaction_of("$gone", "$redaction", 3)], || json!({})).await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    apply(
        &index.index,
        vec![upsert("$gone", ROOM_ID, 1, "regrettable")],
    );
    indexed(&client, &index).await;
    assert!(hits(&index.index, ROOM_ID, "regrettable").is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn redacting_the_newest_edit_brings_back_the_one_before() {
    let (client, later) = live_client(vec![
        text_event("$a", "original wording", 1),
        edit_of("$a", "$first", "earlier revision", 2),
        edit_of("$a", "$second", "latest revision", 3),
    ])
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    indexed(&client, &index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "latest"), ["$a"]);

    sync_in(&client, &later, vec![redaction_of("$second", "$r", 4)]).await;
    indexed(&client, &index).await;

    assert!(hits(&index.index, ROOM_ID, "latest").is_empty());
    assert_eq!(hits(&index.index, ROOM_ID, "earlier"), ["$a"]);
}

#[tokio::test(flavor = "current_thread")]
async fn redacting_the_only_edit_brings_back_the_original() {
    let (client, later) = live_client(vec![
        text_event("$a", "original wording", 1),
        edit_of("$a", "$edit", "edited wording", 2),
    ])
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    indexed(&client, &index).await;

    sync_in(&client, &later, vec![redaction_of("$edit", "$r", 3)]).await;
    indexed(&client, &index).await;

    assert!(hits(&index.index, ROOM_ID, "edited").is_empty());
    assert_eq!(hits(&index.index, ROOM_ID, "original"), ["$a"]);
}

#[tokio::test(flavor = "current_thread")]
async fn a_redaction_finds_the_message_of_its_edit_in_a_later_session() {
    let client = client_with_chunks(vec![
        vec![text_event("$a", "original wording", 1)],
        vec![text_event("$between", "something else", 2)],
        vec![redaction_of("$edit", "$r", 4)],
    ])
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    apply(
        &index.index,
        vec![IndexChange::Upsert {
            event_id: "$a".to_owned(),
            room_id: ROOM_ID.to_owned(),
            timestamp: 1,
            texts: vec!["edited wording".to_owned()],
            edits: vec!["$edit".to_owned()],
        }],
    );
    read_up_to(
        &index,
        ReadPosition {
            chunk: 1,
            event_id: "$between".to_owned(),
        },
    )
    .await;

    indexed(&client, &index).await;

    assert!(hits(&index.index, ROOM_ID, "edited").is_empty());
    assert_eq!(hits(&index.index, ROOM_ID, "original"), ["$a"]);
}

#[tokio::test(flavor = "current_thread")]
async fn a_cancelled_catch_up_leaves_new_messages_to_the_next_one() {
    let (client, later) = live_client(vec![text_event("$a", "settled", 1)]).await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    let room = indexed(&client, &index).await;
    sync_in(
        &client,
        &later,
        vec![text_event("$b", "freshly arrived", 2)],
    )
    .await;

    let commit_held = index.commit_turn.clone().lock_owned().await;
    {
        let mut catching_up = std::pin::pin!(index.catch_up(&room));
        // One more reference is the catch-up reaching for the commit.
        while Arc::strong_count(&index.commit_turn) < 3 {
            tokio::select! {
                biased;
                result = &mut catching_up => panic!("it cannot commit yet: {result:?}"),
                () = tokio::task::yield_now() => {}
            }
        }
    }
    drop(commit_held);
    assert!(hits(&index.index, ROOM_ID, "freshly").is_empty());

    indexed(&client, &index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "freshly"), ["$b"]);
}

#[cfg(unix)]
#[tokio::test(flavor = "current_thread")]
async fn a_failed_commit_leaves_new_messages_to_the_next_catch_up() {
    let (client, later) = live_client(vec![text_event("$a", "settled", 1)]).await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    let room = indexed(&client, &index).await;
    sync_in(
        &client,
        &later,
        vec![text_event("$b", "freshly arrived", 2)],
    )
    .await;

    set_writable(&dir, false);
    let failed = index.catch_up(&room).await;
    set_writable(&dir, true);
    assert!(failed.is_err());

    indexed(&client, &index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "freshly"), ["$b"]);
}

#[cfg(unix)]
#[tokio::test(flavor = "current_thread")]
async fn a_failed_commit_keeps_the_events_waiting_for_their_keys() {
    let client = synced_client(vec![text_event("$a", "readable by now", 1)], || json!({})).await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    let room = indexed(&client, &index).await;
    let waiting = |index: &AccountSearchIndex| {
        let progress = index
            .state
            .try_lock()
            .ok()
            .and_then(|state| state.progress.rooms.get(ROOM_ID).cloned());
        progress.map(|progress| progress.undecrypted)
    };
    if let Some(progress) = index.state.lock().await.progress.rooms.get_mut(ROOM_ID) {
        progress.undecrypted = ["$a".to_owned()].into();
    }
    index.forget_store_reads().await;

    set_writable(&dir, false);
    let failed = index.catch_up(&room).await;
    set_writable(&dir, true);
    assert!(failed.is_err());
    assert_eq!(waiting(&index), Some(["$a".to_owned()].into()));

    indexed(&client, &index).await;
    assert_eq!(waiting(&index), Some(BTreeSet::new()));
}

#[tokio::test(flavor = "current_thread")]
async fn a_reused_chunk_number_does_not_end_the_reading() {
    let client = client_with_chunks(vec![
        vec![text_event("$oldest", "rebuilt cache", 1)],
        vec![text_event("$middle", "same number", 2)],
        vec![text_event("$newest", "latest", 3)],
    ])
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    read_up_to(
        &index,
        ReadPosition {
            chunk: 1,
            event_id: "$from-the-lost-cache".to_owned(),
        },
    )
    .await;

    indexed(&client, &index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "rebuilt"), ["$oldest"]);
}

#[tokio::test(flavor = "current_thread")]
async fn reading_ends_at_the_event_read_last_time() {
    let client = client_with_chunks(vec![
        vec![text_event("$oldest", "read long ago", 1)],
        vec![text_event("$middle", "read last time", 2)],
        vec![text_event("$newest", "latest", 3)],
    ])
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    read_up_to(
        &index,
        ReadPosition {
            chunk: 1,
            event_id: "$middle".to_owned(),
        },
    )
    .await;

    indexed(&client, &index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "last"), ["$middle"]);
    assert!(hits(&index.index, ROOM_ID, "ago").is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn a_room_whose_gaps_are_not_known_yet_is_read_in_full() {
    let client = client_with_chunks(vec![
        vec![text_event("$oldest", "read long ago", 1)],
        vec![text_event("$middle", "read last time", 2)],
    ])
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    index.state.lock().await.progress.rooms.insert(
        ROOM_ID.to_owned(),
        RoomProgress {
            newest_read: Some(ReadPosition {
                chunk: 1,
                event_id: "$middle".to_owned(),
            }),
            ..RoomProgress::default()
        },
    );

    indexed(&client, &index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "ago"), ["$oldest"]);
}

#[tokio::test(flavor = "current_thread")]
async fn a_reply_in_a_thread_is_found_by_its_own_words_only() {
    let mut reply = text_event(
        "$reply",
        "> <@carol:localhost> quoted remark\n\nmy answer",
        2,
    );
    reply["content"]["m.relates_to"] = json!({
        "rel_type": "m.thread",
        "event_id": "$root",
        "is_falling_back": false,
        "m.in_reply_to": { "event_id": "$root" },
    });
    let client = synced_client(
        vec![text_event("$root", "the root", 1), reply],
        || json!({}),
    )
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    indexed(&client, &index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "answer"), ["$reply"]);
    assert!(hits(&index.index, ROOM_ID, "remark").is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn remembers_events_it_could_not_read_and_how_far_it_read() {
    let encrypted = json!({
        "type": "m.room.encrypted",
        "sender": "@friend:localhost",
        "event_id": "$utd",
        "origin_server_ts": 2,
        "content": {
            "algorithm": "m.megolm.v1.aes-sha2",
            "ciphertext": "AwgAEg",
            "sender_key": "abc",
            "device_id": "FRIEND",
            "session_id": "session",
        },
    });
    let client = synced_client(vec![text_event("$a", "readable", 1), encrypted], || {
        json!({})
    })
    .await;
    let dir = scratch_dir("search-index");
    {
        let index = account_search_index(&dir);
        indexed(&client, &index).await;
        assert_eq!(hits(&index.index, ROOM_ID, "readable"), ["$a"]);
    }
    let index = account_search_index(&dir);
    let state = index.state.lock().await;
    let Some(progress) = state.progress.rooms.get(ROOM_ID) else {
        panic!("the room's progress should be saved");
    };
    assert!(progress.newest_read.is_some());
    assert_eq!(progress.undecrypted, ["$utd".to_owned()].into());
}

#[tokio::test(flavor = "current_thread")]
async fn each_account_keeps_its_own_index() {
    let first = synced_client(vec![text_event("$a", "mine", 1)], || json!({})).await;
    let first_dir = scratch_dir("search-index-first");
    let second_dir = scratch_dir("search-index-second");
    let first_account = AccountDir::at(first_dir.to_path_buf());
    let second_account = AccountDir::at(second_dir.to_path_buf());

    let (Some(first_index), Some(second_index)) = (
        open_account_index(&first_account).await,
        open_account_index(&second_account).await,
    ) else {
        panic!("both indexes should open");
    };
    indexed(&first, &first_index).await;
    assert_eq!(hits(&first_index.index, ROOM_ID, "mine"), ["$a"]);
    assert!(hits(&second_index.index, ROOM_ID, "mine").is_empty());

    let index = Arc::into_inner(first_index).map(|index| index.index);
    drop(index);
    let Some(reopened) = open_account_index(&first_account).await else {
        panic!("the index should open again");
    };
    assert_eq!(hits(&reopened.index, ROOM_ID, "mine"), ["$a"]);
}

/// Five chunks of one message each, of which an earlier session read from
/// `$4` down to `$2` before it got interrupted.
async fn interrupted_read_of_five_chunks(index: &AccountSearchIndex) -> Client {
    let client = client_with_chunks(
        (0..5)
            .map(|number| {
                vec![text_event(
                    &format!("${number}"),
                    &format!("word{number}"),
                    1,
                )]
            })
            .collect(),
    )
    .await;
    index.state.lock().await.progress.rooms.insert(
        ROOM_ID.to_owned(),
        RoomProgress {
            interrupted_read: Some(InterruptedRead {
                newest: ReadPosition {
                    chunk: 4,
                    event_id: "$4".to_owned(),
                },
                reached: ReadPosition {
                    chunk: 2,
                    event_id: "$2".to_owned(),
                },
            }),
            ..RoomProgress::default()
        },
    );
    client
}

#[tokio::test(flavor = "current_thread")]
async fn an_interrupted_read_of_the_store_goes_on_where_it_stopped() {
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    let client = interrupted_read_of_five_chunks(&index).await;
    indexed(&client, &index).await;

    assert!(hits(&index.index, ROOM_ID, "word3").is_empty());
    assert!(hits(&index.index, ROOM_ID, "word2").is_empty());
    assert_eq!(hits(&index.index, ROOM_ID, "word1"), ["$1"]);
    assert_eq!(hits(&index.index, ROOM_ID, "word0"), ["$0"]);
    let state = index.state.lock().await;
    let progress = state.progress.rooms.get(ROOM_ID);
    assert_eq!(
        progress.and_then(|progress| progress.newest_read.clone()),
        Some(ReadPosition {
            chunk: 4,
            event_id: "$4".to_owned(),
        })
    );
    assert_eq!(
        progress.and_then(|progress| progress.interrupted_read.clone()),
        None
    );
}

#[tokio::test(flavor = "current_thread")]
async fn a_read_of_the_store_records_how_far_it_got_as_it_goes() {
    let client = client_with_chunks(
        (0..3)
            .map(|number| {
                vec![text_event(
                    &format!("${number}"),
                    &format!("word{number}"),
                    1,
                )]
            })
            .collect(),
    )
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    let room = the_room(&client);

    {
        let mut catching_up = std::pin::pin!(index.catch_up(&room));
        while !index.index.read_progress().rooms.contains_key(ROOM_ID) {
            tokio::select! {
                biased;
                result = &mut catching_up => panic!("the read should be stopped: {result:?}"),
                () = tokio::task::yield_now() => {}
            }
        }
    }

    let saved = index.index.read_progress();
    let read = saved
        .rooms
        .get(ROOM_ID)
        .and_then(|progress| progress.interrupted_read.clone());
    assert_eq!(
        read.map(|read| (read.newest.event_id, read.reached.event_id)),
        Some(("$2".to_owned(), "$2".to_owned()))
    );
}

#[tokio::test(flavor = "current_thread")]
async fn an_interrupted_read_that_no_longer_holds_reads_everything() {
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    let client = interrupted_read_of_five_chunks(&index).await;
    if let Some(progress) = index.state.lock().await.progress.rooms.get_mut(ROOM_ID)
        && let Some(read) = &mut progress.interrupted_read
    {
        read.reached.event_id = "$elsewhere".to_owned();
    }
    indexed(&client, &index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "word3"), ["$3"]);
    assert_eq!(hits(&index.index, ROOM_ID, "word2"), ["$2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "word0"), ["$0"]);
}

#[tokio::test(flavor = "current_thread")]
async fn messages_in_the_index_are_not_written_again() {
    let client = synced_client(
        vec![
            text_event("$a", "indexed", 1),
            edit_of("$a", "$edit", "indexed and edited", 2),
        ],
        || json!({}),
    )
    .await;
    let dir = scratch_dir("search-index");
    let index = account_search_index(&dir);
    let room = indexed(&client, &index).await;

    let events = [
        timeline_event(&text_event("$a", "indexed", 1)),
        timeline_event(&edit_of("$a", "$edit", "indexed and edited", 2)),
        timeline_event(&text_event("$new", "not yet", 3)),
    ];
    let left = match index.without_indexed_messages(&room, &events).await {
        Ok(left) => left,
        Err(error) => panic!("the index should answer: {error}"),
    };
    let left: Vec<_> = left
        .iter()
        .filter_map(TimelineEvent::event_id)
        .map(|id| id.to_string())
        .collect();
    assert_eq!(left, ["$edit", "$new"]);
}
