//! The index against the end of its account: nothing of it may outlast the
//! account, whose folder goes right after.

use super::{FakeSource, account_search_index};
use crate::accounts::AccountTasks;
use crate::crypto::pause;
use crate::search::{
    IndexSource, OPENING_THE_INDEX, OpenedIndex, close_opened, index::IndexProgress,
    index::MessageIndex, indexer::AccountSearchIndex, open_for_account,
};
use crate::testing::scratch_dir;
use futures_util::FutureExt;
use std::{path::Path, sync::Arc};

async fn opening(tasks: AccountTasks, path: &Path, opened: OpenedIndex) -> bool {
    let source: Arc<dyn IndexSource> = FakeSource::with_chunks(Vec::new());
    open_for_account(&tasks, path.to_owned(), source, Arc::default(), opened)
        .await
        .is_some_and(|result| result.is_ok())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_end_of_the_account_waits_for_an_opening_nobody_waits_for_any_more() {
    let dir = scratch_dir("search-index");
    let path = dir.join("index");
    let opened = OpenedIndex::default();
    let tasks = AccountTasks::new();
    let pause = pause::arm(OPENING_THE_INDEX);
    let waiting = tokio::spawn({
        let (tasks, path, opened) = (tasks.clone(), path.clone(), opened.clone());
        async move { opening(tasks, &path, opened).await }
    });
    pause.until_arrived().await;
    waiting.abort();
    assert!(waiting.await.is_err());

    let mut ending = Box::pin(tasks.end());
    assert!((&mut ending).now_or_never().is_none());
    pause.release();
    ending.await;

    close_opened(&opened).await;
    let reopened = MessageIndex::open(&path);
    assert!(
        reopened.is_ok(),
        "the opening should have let go of the index"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn closing_reaches_an_index_someone_still_holds() {
    let dir = scratch_dir("search-index");
    let path = dir.join("index");
    let opened = OpenedIndex::default();
    let source: Arc<dyn IndexSource> = FakeSource::with_chunks(Vec::new());
    let held = open_for_account(
        &AccountTasks::new(),
        path.clone(),
        source,
        Arc::default(),
        opened.clone(),
    )
    .await;

    close_opened(&opened).await;

    assert!(MessageIndex::open(&path).is_ok());
    drop(held);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_ended_account_opens_no_index() {
    let dir = scratch_dir("search-index");
    let path = dir.join("index");
    let tasks = AccountTasks::new();
    tasks.end().await;

    assert!(!opening(tasks, &path, OpenedIndex::default()).await);
    assert!(!path.exists());
}

#[test]
fn an_index_does_not_bring_back_the_folder_of_an_account_that_is_gone() {
    let dir = scratch_dir("search-index");
    let account = dir.join("account");
    let path = account.join("search-index");
    let source: Arc<dyn IndexSource> = FakeSource::with_chunks(Vec::new());

    assert!(AccountSearchIndex::open(&path, source, Arc::default()).is_err());
    assert!(!account.exists());
}

#[test]
fn a_closed_index_writes_no_progress() {
    let dir = scratch_dir("search-index");
    let path = dir.join("index");
    let source = FakeSource::with_chunks(Vec::new());
    let (index, _) = account_search_index(&path, &source);
    index.index.close();

    let written = index.index.write_progress(&IndexProgress::default());

    assert!(written.is_ok());
    assert!(!path.join("progress.json").exists());
}

#[test]
fn the_index_merges_on_one_thread() {
    let dir = scratch_dir("search-index");

    let shape = match MessageIndex::open(&dir.join("index")) {
        Ok(index) => index.writer_shape(),
        Err(error) => panic!("the index should open: {error}"),
    };

    assert_eq!(shape.merge_threads, 1);
    assert_eq!(shape.indexing_threads, 1);
}
