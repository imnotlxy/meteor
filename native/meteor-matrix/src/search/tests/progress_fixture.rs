//! Indexes written by the version on the Matrix SDK, made by running it against
//! a homeserver: a backfill stopped half way through a room, and the progress
//! of one that finished. They keep working as they are.

use super::super::BackfillTurns;
use super::super::index::IndexProgress;
use super::{FakeSource, account_search_index, hits, message};
use crate::testing::scratch_dir;
use meteor_dto::{AccountId, SyncState};
use ruma::{OwnedRoomId, RoomId};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio::sync::watch;

const ROOM: &str = "!s_PRJMdCaFItQdI5KEdETZaoQR7OCpZBJAjXeW7gLDY";
const NEXT_PAGE: &str = "16399";
const WALKED_GAP: &str = "16899";

fn fixtures() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("src/search/tests/fixtures")
}

fn the_room() -> OwnedRoomId {
    match RoomId::parse(ROOM) {
        Ok(room) => room,
        Err(error) => panic!("{ROOM} should be a room ID: {error}"),
    }
}

fn copy_of_the_index(to: &Path) {
    let files = match std::fs::read_dir(fixtures().join("index-of-main")) {
        Ok(files) => files,
        Err(error) => panic!("the fixture should be there: {error}"),
    };
    if let Err(error) = std::fs::create_dir_all(to) {
        panic!("creating the index directory failed: {error}");
    }
    for file in files.flatten() {
        if let Err(error) = std::fs::copy(file.path(), to.join(file.file_name())) {
            panic!("copying {:?} failed: {error}", file.path());
        }
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_index_of_the_previous_version_finds_what_it_held_and_finishes_its_walk() {
    let source = std::sync::Arc::new(FakeSource::default());
    source.add_room(&the_room(), WALKED_GAP);
    source.add_pages(vec![(
        NEXT_PAGE,
        message("$older", "the page it had yet to fetch", 1),
        None,
    )]);
    let dir = scratch_dir("search-index-fixture");
    let path = dir.join("index");
    copy_of_the_index(&path);
    let (index, _) = account_search_index(&path, &source);

    let saved = index.index.read_progress();
    let progress = saved.rooms.get(ROOM);
    let walks = progress.map(|progress| progress.history_walks.clone());
    assert_eq!(walks.map(|walks| walks.len()), Some(1));
    let held = hits(&index.index, ROOM, "unique200");
    assert_eq!(held.len(), 1);

    let (sync, sync_states) = watch::channel(SyncState::Idle);
    let (_reachable, signs_of_life) = watch::channel(0);
    let running = index.clone();
    let seat = Arc::<BackfillTurns>::default().seat(AccountId::new("own"));
    let task = tokio::spawn(async move {
        let backfill = super::super::backfill::run_backfill;
        backfill(&running, sync_states, signs_of_life, &seat, |_, _| {}).await;
    });
    while !index
        .index
        .read_progress()
        .rooms
        .get(ROOM)
        .is_some_and(|progress| progress.history_complete)
    {
        tokio::task::yield_now().await;
    }
    task.abort();
    drop(sync);

    assert_eq!(source.fetched(), [NEXT_PAGE]);
    assert_eq!(hits(&index.index, ROOM, "fetch"), ["$older"]);
    assert_eq!(hits(&index.index, ROOM, "unique200"), held);
}

#[test]
fn the_progress_of_a_finished_room_still_reads() {
    let path = fixtures().join("progress-of-a-finished-room.json");
    let saved = match std::fs::read(path) {
        Ok(saved) => saved,
        Err(error) => panic!("the fixture should be there: {error}"),
    };
    let progress: IndexProgress = match serde_json::from_slice(&saved) {
        Ok(progress) => progress,
        Err(error) => panic!("the progress should read: {error}"),
    };
    assert!(progress.rooms.values().any(|room| room.history_complete));
}
