//! The [`RefreshLock`] of every platform where a process either runs or dies.
//!
//! iOS has a third state, suspended, in which a process keeps its file locks:
//! a notification extension would wait for the suspended app for good, and
//! holding the lock there gets the app killed. So this doesn't exist on iOS,
//! and building for it takes a lock that lets a suspended holder lose it.

use crate::{
    refresh::{Acquiring, RefreshLease, RefreshLock},
    session::lock_file,
};
use std::{
    io,
    path::{Path, PathBuf},
};

const REFRESH_LOCK_FILE: &str = "meteor_session.refresh.lock";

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
