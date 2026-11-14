//! The index files, and how a room gets into them.

use super::super::analyzer::query_groups;
use super::super::index::{
    HistoryWalk, HitPosition, IndexChange, IndexHit, IndexProgress, InterruptedRead, MessageIndex,
    ReadPosition, RoomProgress,
};
use super::super::indexer::{AccountSearchIndex, note_decrypted_events};
use super::super::source::{EventEffect, IndexSource, SourceEvent};
use super::{
    FakeSource, ROOM_ID, account_search_index, event_id, hits, indexed, message, other_room,
    redaction_of, room, undecrypted,
};
use crate::crypto::DecryptedEvents;
use crate::testing::scratch_dir;
use std::{
    collections::BTreeSet,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::sync::broadcast;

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
                    crossed_bridged_gap: false,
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
fn saving_progress_holds_up_against_reads_of_it() {
    let dir = scratch_dir("search-index");
    let index = message_index(&dir);
    let saved_all = AtomicBool::new(false);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            while !saved_all.load(Ordering::Relaxed) {
                index.read_progress();
            }
        });
        for _ in 0..500 {
            if let Err(error) = index.write_progress(&IndexProgress::default()) {
                saved_all.store(true, Ordering::Relaxed);
                panic!("the progress should save: {error}");
            }
        }
        saved_all.store(true, Ordering::Relaxed);
    });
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

    let source = FakeSource::with_chunks(Vec::new());
    let (reopened, _) = account_search_index(&path, &source);

    assert!(hits(&reopened.index, "!a", "private").is_empty());
    apply(&reopened.index, vec![upsert("$b", "!a", 2, "private")]);
    assert_eq!(hits(&reopened.index, "!a", "private"), ["$b"]);
}

#[test]
fn an_index_in_use_is_left_alone() {
    let dir = scratch_dir("search-index");
    let path = dir.join("index");
    let source = FakeSource::with_chunks(Vec::new());
    let (index, _) = account_search_index(&path, &source);
    apply(&index.index, vec![upsert("$a", "!a", 1, "precious")]);

    let second_opening: Arc<dyn IndexSource> = source;
    assert!(AccountSearchIndex::open(&path, second_opening, Arc::default()).is_err());

    assert_eq!(hits(&index.index, "!a", "precious"), ["$a"]);
    apply(&index.index, vec![upsert("$b", "!a", 2, "precious")]);
    assert_eq!(hits(&index.index, "!a", "precious"), ["$b", "$a"]);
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

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_redaction_also_drops_what_was_indexed_earlier() {
    let source = FakeSource::with_chunks(vec![vec![redaction_of("$gone", "$redaction")]]);
    let dir = scratch_dir("search-index");
    let (index, _) = account_search_index(&dir, &source);
    apply(
        &index.index,
        vec![upsert("$gone", ROOM_ID, 1, "regrettable")],
    );
    indexed(&index).await;
    assert!(hits(&index.index, ROOM_ID, "regrettable").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_redaction_finds_the_message_of_its_edit_in_a_later_session() {
    let source = FakeSource::with_chunks(vec![
        vec![message("$a", "original wording", 1)],
        vec![message("$between", "something else", 2)],
        vec![redaction_of("$edit", "$r")],
    ]);
    let dir = scratch_dir("search-index");
    let (index, _) = account_search_index(&dir, &source);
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

    indexed(&index).await;

    assert!(hits(&index.index, ROOM_ID, "edited").is_empty());
    assert_eq!(hits(&index.index, ROOM_ID, "original"), ["$a"]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_cancelled_catch_up_leaves_new_messages_to_the_next_one() {
    let source = FakeSource::with_chunks(vec![vec![message("$a", "settled", 1)]]);
    let dir = scratch_dir("search-index");
    let (index, inbox) = account_search_index(&dir, &source);
    indexed(&index).await;
    source.deliver(vec![message("$b", "freshly arrived", 2)]);
    inbox.note_events(room(), [event_id("$b")]);

    let commit_held = index.commit_turn.clone().lock_owned().await;
    {
        let mut catching_up = std::pin::pin!(index.catch_up(room()));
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

    indexed(&index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "freshly"), ["$b"]);
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_failed_commit_leaves_new_messages_to_the_next_catch_up() {
    let source = FakeSource::with_chunks(vec![vec![message("$a", "settled", 1)]]);
    let dir = scratch_dir("search-index");
    let (index, inbox) = account_search_index(&dir, &source);
    indexed(&index).await;
    source.deliver(vec![message("$b", "freshly arrived", 2)]);
    inbox.note_events(room(), [event_id("$b")]);

    set_writable(&dir, false);
    let failed = index.catch_up(room()).await;
    set_writable(&dir, true);
    assert!(failed.is_err());

    indexed(&index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "freshly"), ["$b"]);
}

#[cfg(unix)]
#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_failed_commit_keeps_the_events_waiting_for_their_keys() {
    let source = FakeSource::with_chunks(vec![vec![message("$a", "readable by now", 1)]]);
    let dir = scratch_dir("search-index");
    let (index, _) = account_search_index(&dir, &source);
    indexed(&index).await;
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
    let failed = index.catch_up(room()).await;
    set_writable(&dir, true);
    assert!(failed.is_err());
    assert_eq!(waiting(&index), Some(["$a".to_owned()].into()));

    indexed(&index).await;
    assert_eq!(waiting(&index), Some(BTreeSet::new()));
}

fn three_chunks() -> std::sync::Arc<FakeSource> {
    FakeSource::with_chunks(vec![
        vec![message("$oldest", "read long ago", 1)],
        vec![message("$middle", "read last time", 2)],
        vec![message("$newest", "latest", 3)],
    ])
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_reused_chunk_number_does_not_end_the_reading() {
    let source = three_chunks();
    let dir = scratch_dir("search-index");
    let (index, _) = account_search_index(&dir, &source);
    read_up_to(
        &index,
        ReadPosition {
            chunk: 1,
            event_id: "$from-the-lost-store".to_owned(),
        },
    )
    .await;

    indexed(&index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "ago"), ["$oldest"]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn reading_ends_at_the_event_read_last_time() {
    let source = three_chunks();
    let dir = scratch_dir("search-index");
    let (index, _) = account_search_index(&dir, &source);
    read_up_to(
        &index,
        ReadPosition {
            chunk: 1,
            event_id: "$middle".to_owned(),
        },
    )
    .await;

    indexed(&index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "last"), ["$middle"]);
    assert!(hits(&index.index, ROOM_ID, "ago").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_room_whose_gaps_are_not_known_yet_is_read_in_full() {
    let source = FakeSource::with_chunks(vec![
        vec![message("$oldest", "read long ago", 1)],
        vec![message("$middle", "read last time", 2)],
    ]);
    let dir = scratch_dir("search-index");
    let (index, _) = account_search_index(&dir, &source);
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

    indexed(&index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "ago"), ["$oldest"]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn remembers_events_it_could_not_read_and_how_far_it_read() {
    let source = FakeSource::with_chunks(vec![vec![
        message("$a", "readable", 1),
        undecrypted("$utd"),
    ]]);
    let dir = scratch_dir("search-index");
    {
        let (index, _) = account_search_index(&dir, &source);
        indexed(&index).await;
        assert_eq!(hits(&index.index, ROOM_ID, "readable"), ["$a"]);
        index.index.close();
    }
    let (index, _) = account_search_index(&dir, &source);
    let state = index.state.lock().await;
    let Some(progress) = state.progress.rooms.get(ROOM_ID) else {
        panic!("the room's progress should be saved");
    };
    assert!(progress.newest_read.is_some());
    assert_eq!(progress.undecrypted, ["$utd".to_owned()].into());
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_key_that_arrived_between_sessions_is_taken_up_by_the_next_one() {
    let source = FakeSource::with_chunks(vec![vec![undecrypted("$utd")]]);
    let dir = scratch_dir("search-index");
    {
        let (index, _) = account_search_index(&dir, &source);
        indexed(&index).await;
        index.index.close();
    }
    source.replace(message("$utd", "readable at last", 1));

    let (index, _) = account_search_index(&dir, &source);
    indexed(&index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "readable"), ["$utd"]);
    let state = index.state.lock().await;
    let progress = state.progress.rooms.get(ROOM_ID);
    assert!(progress.is_some_and(|progress| progress.undecrypted.is_empty()));
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn falling_behind_on_what_got_decrypted_looks_at_all_undecrypted_events_again() {
    let source = FakeSource::with_chunks(vec![vec![undecrypted("$utd")]]);
    let dir = scratch_dir("search-index");
    let (index, inbox) = account_search_index(&dir, &source);
    indexed(&index).await;
    source.replace(message("$utd", "readable at last", 1));
    let (sender, receiver) = broadcast::channel(1);
    for _ in 0..2 {
        let told = sender.send(DecryptedEvents {
            room_id: other_room().to_owned(),
            event_ids: Vec::new(),
        });
        assert!(told.is_ok());
    }
    drop(sender);

    note_decrypted_events(&index, &inbox, receiver).await;
    indexed(&index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "readable"), ["$utd"]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_gap_a_sync_left_makes_the_store_be_read_again() {
    let source = FakeSource::with_chunks(vec![vec![message("$a", "settled", 1)]]);
    let dir = scratch_dir("search-index");
    let (index, inbox) = account_search_index(&dir, &source);
    indexed(&index).await;

    source.deliver(vec![message("$unnoted", "came with the gap", 2)]);
    indexed(&index).await;
    assert!(hits(&index.index, ROOM_ID, "gap").is_empty());

    inbox.note_gap(room());
    indexed(&index).await;
    assert_eq!(hits(&index.index, ROOM_ID, "gap"), ["$unnoted"]);
}

/// Five chunks of one message each, of which an earlier session read from
/// `$4` down to `$2` before it got interrupted.
async fn interrupted_read_of_five_chunks(index: &AccountSearchIndex) {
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
                crossed_bridged_gap: false,
            }),
            ..RoomProgress::default()
        },
    );
}

fn numbered_chunks(count: usize) -> Arc<FakeSource> {
    FakeSource::with_chunks(
        (0..count)
            .map(|number| vec![message(&format!("${number}"), &format!("word{number}"), 1)])
            .collect(),
    )
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn an_interrupted_read_of_the_store_goes_on_where_it_stopped() {
    let dir = scratch_dir("search-index");
    let source = numbered_chunks(5);
    let (index, _) = account_search_index(&dir, &source);
    interrupted_read_of_five_chunks(&index).await;
    indexed(&index).await;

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

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn a_read_of_the_store_records_how_far_it_got_as_it_goes() {
    let source = numbered_chunks(3);
    let dir = scratch_dir("search-index");
    let (index, _) = account_search_index(&dir, &source);

    {
        let mut catching_up = std::pin::pin!(index.catch_up(room()));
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

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn an_interrupted_read_that_no_longer_holds_reads_everything() {
    let dir = scratch_dir("search-index");
    let source = numbered_chunks(5);
    let (index, _) = account_search_index(&dir, &source);
    interrupted_read_of_five_chunks(&index).await;
    if let Some(progress) = index.state.lock().await.progress.rooms.get_mut(ROOM_ID)
        && let Some(read) = &mut progress.interrupted_read
    {
        read.reached.event_id = "$elsewhere".to_owned();
    }
    indexed(&index).await;

    assert_eq!(hits(&index.index, ROOM_ID, "word3"), ["$3"]);
    assert_eq!(hits(&index.index, ROOM_ID, "word2"), ["$2"]);
    assert_eq!(hits(&index.index, ROOM_ID, "word0"), ["$0"]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn messages_in_the_index_are_not_written_again() {
    let source = FakeSource::with_chunks(vec![vec![message("$a", "indexed", 1)]]);
    let dir = scratch_dir("search-index");
    let (index, _) = account_search_index(&dir, &source);
    indexed(&index).await;

    let of = |id: &str, effect| SourceEvent {
        event_id: event_id(id),
        effect,
    };
    let events = vec![
        of("$a", EventEffect::Message),
        of("$edit", EventEffect::Replaces(event_id("$a"))),
        of("$new", EventEffect::Message),
    ];
    let left: Vec<SourceEvent> = match index.without_indexed_messages(room(), events).await {
        Ok(left) => left,
        Err(error) => panic!("the index should answer: {error}"),
    };
    let left: Vec<_> = left.iter().map(|event| event.event_id.as_str()).collect();
    assert_eq!(left, ["$edit", "$new"]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "current_thread")]
async fn each_account_keeps_its_own_index() {
    let first = FakeSource::with_chunks(vec![vec![message("$a", "mine", 1)]]);
    let second = FakeSource::with_chunks(Vec::new());
    let first_dir = scratch_dir("search-index-first");
    let second_dir = scratch_dir("search-index-second");
    let (first_index, _) = account_search_index(&first_dir, &first);
    let (second_index, _) = account_search_index(&second_dir, &second);

    indexed(&first_index).await;
    assert_eq!(hits(&first_index.index, ROOM_ID, "mine"), ["$a"]);
    assert!(hits(&second_index.index, ROOM_ID, "mine").is_empty());

    first_index.index.close();
    drop(first_index);
    let (reopened, _) = account_search_index(&first_dir, &first);
    assert_eq!(hits(&reopened.index, ROOM_ID, "mine"), ["$a"]);
}
