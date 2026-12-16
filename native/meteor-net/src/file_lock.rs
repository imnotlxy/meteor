//! The [`RefreshLock`] for processes that either run or die.
//!
//! A suspended process keeps its file locks, and whoever waits for one of
//! them waits for as long as it stays suspended. A process the system may
//! suspend takes a lock that lets a suspended holder lose it instead.

use crate::{
    refresh::{Acquiring, RefreshLease, RefreshLock},
    session::{REFRESH_LOCK_FILE, lock_file},
};
use std::{
    io,
    path::{Path, PathBuf},
};

/// A lock on a file next to the session, which the kernel releases along with
/// a process that dies. Waiting takes no polling and no timeout.
#[derive(Debug)]
pub struct FileRefreshLock {
    dir: PathBuf,
}

impl FileRefreshLock {
    pub fn at(dir: &Path) -> Self {
        Self {
            dir: dir.to_path_buf(),
        }
    }
}

impl RefreshLock for FileRefreshLock {
    fn acquire(&self) -> Acquiring<'_> {
        Box::pin(async move {
            let dir = self.dir.clone();
            let file = tokio::task::spawn_blocking(move || lock_file(&dir, REFRESH_LOCK_FILE))
                .await
                .map_err(io::Error::other)??;
            Ok(Box::new(file) as RefreshLease)
        })
    }
}
