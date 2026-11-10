//! Temporary directories for tests that do not outlive the next run, even
//! when the test owning one is killed.
//!
//! Nextest kills a test past its time limit with SIGKILL, so no destructor
//! runs. Each directory therefore has a sibling `.lock` file its owner keeps
//! locked: the kernel releases the lock however the owner dies, so a lock
//! anyone can take marks a directory nobody owns, with no process ids or
//! timeouts to get wrong.
//!
//! `meteor_gstreamer` compiles this same file into its tests, which is why it
//! depends on nothing else in this crate.

use std::{
    fs::{self, File, TryLockError},
    io,
    ops::Deref,
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
};

use tempfile::NamedTempFile;

const NAME_PREFIX: &str = "meteor-scratch-";
const LOCK_SUFFIX: &str = ".lock";

/// A directory only one test uses, removed on drop and so also when the
/// test panics, or by a later [`scratch_dir`] when the test is killed.
/// Dereferences to its path.
pub struct ScratchDir {
    path: PathBuf,
    lock_path: PathBuf,
    _lock: File,
}

impl Deref for ScratchDir {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.path
    }
}

impl AsRef<Path> for ScratchDir {
    fn as_ref(&self) -> &Path {
        self
    }
}

impl Drop for ScratchDir {
    fn drop(&mut self) {
        remove_while_locked(&self.lock_path);
    }
}

/// Creates a [`ScratchDir`] whose name starts with `meteor-scratch-{name}-`,
/// so a directory outliving its test shows which test left it.
///
/// Only the first call of a process looks for what killed tests left behind:
/// that reads the whole temporary directory and tries every lock in it, which
/// a test asking for a directory per step would pay for at each one, and the
/// more the busier the run is.
pub fn scratch_dir(name: &str) -> ScratchDir {
    static RECLAIMED: AtomicBool = AtomicBool::new(false);
    let parent = std::env::temp_dir();
    if RECLAIMED.swap(true, Ordering::Relaxed) {
        create_in(&parent, name)
    } else {
        scratch_dir_in(&parent, name)
    }
}

/// [`scratch_dir`] under `parent`, reclaiming what killed tests left there
/// on every call.
pub fn scratch_dir_in(parent: &Path, name: &str) -> ScratchDir {
    reclaim_abandoned(parent);
    create_in(parent, name)
}

fn create_in(parent: &Path, name: &str) -> ScratchDir {
    loop {
        match try_create(parent, name) {
            Ok(Some(dir)) => return dir,
            Ok(None) => continue,
            Err(error) => panic!("creating the scratch directory {name} failed: {error:?}"),
        }
    }
}

/// Returns `None` when a concurrent [`reclaim_abandoned`] took the new lock
/// file before this call locked it; that name then belongs to the reclaimer.
///
/// The lock file comes first so that no directory ever exists without one: a
/// test killed in between leaves only a lock file, which is reclaimed too.
fn try_create(parent: &Path, name: &str) -> io::Result<Option<ScratchDir>> {
    let lock = tempfile::Builder::new()
        .prefix(&format!("{NAME_PREFIX}{name}-"))
        .suffix(LOCK_SUFFIX)
        .tempfile_in(parent)?;
    claim(parent, lock)
}

/// Turns a lock file just created in `parent` into a [`ScratchDir`], or
/// returns `None` like [`try_create`] when a reclaimer took it first.
pub(super) fn claim(parent: &Path, lock: NamedTempFile) -> io::Result<Option<ScratchDir>> {
    let (lock, lock_path) = match lock.keep() {
        Ok(kept) => kept,
        // Windows finds the file by its name to keep it, and a reclaimer may
        // already have unlinked that name. Unix keeps it without a lookup and
        // learns the same from `still_names` below.
        Err(error) if error.error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.error),
    };
    match lock.try_lock() {
        Ok(()) => {}
        Err(TryLockError::WouldBlock) => return Ok(None),
        Err(TryLockError::Error(error)) => return Err(error),
    }
    if !still_names(&lock_path, &lock) {
        return Ok(None);
    }
    let Some(dir_name) = lock_path.file_stem() else {
        return Err(io::Error::other("the lock file has no name"));
    };
    // Unlike a plain `create_dir`, this keeps the directory private to its
    // owner on every platform. No random part: the lock file reserved the name.
    let path = tempfile::Builder::new()
        .prefix(dir_name)
        .rand_bytes(0)
        .tempdir_in(parent)?
        .keep();
    Ok(Some(ScratchDir {
        path,
        lock_path,
        _lock: lock,
    }))
}

/// Walks lock files rather than directories, so a reclaimer that was itself
/// killed between removing a directory and its lock file is finished here.
/// Whatever cannot be removed keeps its lock file and is retried next time.
fn reclaim_abandoned(parent: &Path) {
    let Ok(entries) = fs::read_dir(parent) else {
        return;
    };
    for lock_path in entries.flatten().map(|entry| entry.path()) {
        if !is_lock_path(&lock_path) {
            continue;
        }
        let Ok(lock) = File::open(&lock_path) else {
            continue;
        };
        // The check after locking matters even here: another reclaimer may
        // have finished between the open and the lock, and then a new owner
        // may have drawn the same name, with a different file behind it.
        if lock.try_lock().is_ok() && still_names(&lock_path, &lock) {
            remove_while_locked(&lock_path);
        }
    }
}

/// The caller must hold the lock at `lock_path`.
///
/// The directory goes first and the lock file last, with the lock held
/// throughout. A name only becomes free when its lock file is gone, so by
/// then there is no directory left that a new owner of the name could lose
/// to this removal. The other order would leave a window where the directory
/// is still being deleted while a creator can claim the name, and a reclaimer
/// killed inside it would leak a directory no later scan can find.
fn remove_while_locked(lock_path: &Path) {
    match fs::remove_dir_all(dir_of(lock_path)) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(_) => return,
    }
    let _ = fs::remove_file(lock_path);
}

fn is_lock_path(path: &Path) -> bool {
    path.file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| name.starts_with(NAME_PREFIX) && name.ends_with(LOCK_SUFFIX))
}

fn dir_of(lock_path: &Path) -> PathBuf {
    lock_path.with_extension("")
}

/// Whether `lock` is still the file at `lock_path`. A lock on a file a
/// reclaimer already unlinked always succeeds and protects nothing.
#[cfg(unix)]
fn still_names(lock_path: &Path, lock: &File) -> bool {
    use std::os::unix::fs::MetadataExt;

    match (fs::metadata(lock_path), lock.metadata()) {
        (Ok(at_path), Ok(locked)) => at_path.dev() == locked.dev() && at_path.ino() == locked.ino(),
        _ => false,
    }
}

/// Stable Rust has no file identity outside Unix. Names are random, so an
/// unlinked file reappearing under the same name is not worth more here.
#[cfg(not(unix))]
fn still_names(lock_path: &Path, _lock: &File) -> bool {
    lock_path.exists()
}
