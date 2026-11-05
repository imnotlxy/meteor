//! Test infrastructure shared by the tests of every group.

#[cfg(test)]
pub(super) mod homeserver;
#[cfg(test)]
pub(super) mod slow_event_store;

#[cfg(test)]
pub(super) use scratch::{ScratchDir, scratch_dir};

#[cfg(test)]
mod scratch {
    use std::{ops::Deref, path::Path};

    use tempfile::TempDir;

    /// A directory only one test uses, removed on drop and so also when the
    /// test panics. Dereferences to its path.
    pub(in crate::client) struct ScratchDir(TempDir);

    impl Deref for ScratchDir {
        type Target = Path;

        fn deref(&self) -> &Path {
            self.0.path()
        }
    }

    impl AsRef<Path> for ScratchDir {
        fn as_ref(&self) -> &Path {
            self
        }
    }

    /// Creates a [`ScratchDir`] whose name starts with `meteor-{name}-`, so a
    /// directory outliving its test shows which test left it.
    pub(in crate::client) fn scratch_dir(name: &str) -> ScratchDir {
        match tempfile::Builder::new()
            .prefix(&format!("meteor-{name}-"))
            .tempdir()
        {
            Ok(dir) => ScratchDir(dir),
            Err(error) => panic!("creating the scratch directory {name} failed: {error:?}"),
        }
    }
}
