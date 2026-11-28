//! The databases a test has open, for it to see that what it drove closed a
//! store rather than leaving it to close by itself some time later, which on
//! Windows keeps its files from being deleted until then. The stores record
//! themselves here in the scope of whoever opened them.

use super::scope;
use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};

/// A store dropped without being closed stays in here.
#[derive(Default)]
pub struct OpenStores(Mutex<Vec<PathBuf>>);

impl OpenStores {
    /// Those of the test this thread is in.
    pub fn of_this_scope() -> Arc<Self> {
        scope::part()
    }

    pub fn opened(&self, database: &Path) {
        self.paths().push(database.to_owned());
    }

    pub fn closed(&self, database: &Path) {
        let mut paths = self.paths();
        if let Some(index) = paths.iter().position(|path| path == database) {
            paths.swap_remove(index);
        }
    }

    pub fn under(&self, dir: &Path) -> Vec<PathBuf> {
        let paths = self.paths();
        paths
            .iter()
            .filter(|path| path.starts_with(dir))
            .cloned()
            .collect()
    }

    fn paths(&self) -> MutexGuard<'_, Vec<PathBuf>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}
