//! Files that one thread or process replaces while others read them, such as
//! a session the notification process reads while the app refreshes it.
//! Writers replace them with a rename while they hold a lock file
//! exclusively, which readers on Windows wait for.

use std::path::Path;

/// Runs `read` at a moment when no writer holding `lock` replaces the file it
/// guards. Only for a lock file that came with the file: without one nothing
/// has been written yet, and the first write only adds the file, so the
/// reader does not wait and makes no lock file of its own.
///
/// A rename swaps the name over in one step on Unix, so readers there never
/// wait. On Windows a rename that replaces a file leaves the name missing, or
/// barred, to whoever opens it until the rename is done, which file system
/// filters such as the virus scanner's stretch to a second.
#[cfg(not(windows))]
pub fn while_not_replaced<T>(lock: &Path, read: impl FnOnce() -> T) -> T {
    let _ = lock;
    read()
}

#[cfg(windows)]
pub fn while_not_replaced<T>(lock: &Path, read: impl FnOnce() -> T) -> T {
    holding_shared(std::fs::File::open(lock), read)
}

/// [`while_not_replaced`] for a file that may be older than its lock, which
/// the first write under the lock then replaces: the reader makes the lock
/// file as the writers do.
#[cfg(not(windows))]
pub fn while_not_replaced_making_lock<T>(lock: &Path, read: impl FnOnce() -> T) -> T {
    let _ = lock;
    read()
}

#[cfg(windows)]
pub fn while_not_replaced_making_lock<T>(lock: &Path, read: impl FnOnce() -> T) -> T {
    let opened = std::fs::File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(lock);
    holding_shared(opened, read)
}

/// A lock that can't be had leaves the reader where it was without one.
#[cfg(windows)]
fn holding_shared<T>(lock: std::io::Result<std::fs::File>, read: impl FnOnce() -> T) -> T {
    let shared = lock.and_then(|file| file.lock_shared().map(|()| file));
    let value = read();
    drop(shared);
    value
}

#[cfg(test)]
mod tests {
    use super::while_not_replaced;
    use crate::testing::scratch_dir;
    use std::{
        fs::File,
        sync::atomic::{AtomicBool, Ordering},
    };

    #[test]
    fn readers_find_the_old_file_or_the_new_one_while_it_is_replaced() {
        let dir = scratch_dir("replaced-file");
        let path = dir.join("file");
        let lock_path = dir.join("file.lock");
        // As writers do before their first write, which only adds the file.
        let prepared = File::create(&lock_path).and_then(|_| std::fs::write(&path, [0u8; 4096]));
        assert!(prepared.is_ok(), "{prepared:?}");
        let replaced_all = AtomicBool::new(false);

        std::thread::scope(|scope| {
            let readers: Vec<_> = (0..2)
                .map(|_| {
                    scope.spawn(|| {
                        while !replaced_all.load(Ordering::SeqCst) {
                            let read = while_not_replaced(&lock_path, || std::fs::read(&path))
                                .map(|contents| contents.len());
                            assert!(matches!(read, Ok(4096)), "{read:?}");
                        }
                    })
                })
                .collect();
            for round in 0..2000u32 {
                let new = dir.join(format!("new.{round}"));
                let replaced = File::options()
                    .create(true)
                    .truncate(false)
                    .write(true)
                    .open(&lock_path)
                    .and_then(|lock| {
                        lock.lock()?;
                        std::fs::write(&new, [round.to_le_bytes()[0]; 4096])?;
                        std::fs::rename(&new, &path)
                    });
                assert!(replaced.is_ok(), "{replaced:?}");
            }
            replaced_all.store(true, Ordering::SeqCst);
            for reader in readers {
                assert!(reader.join().is_ok());
            }
        });

        assert_eq!(std::fs::read_dir(&*dir).map(Iterator::count).ok(), Some(2));
    }

    /// Unlike a rename, which leaves the name missing only while a virus
    /// scanner or the like slows it down, a writer that takes the file away
    /// under its lock leaves every reader that does not wait a gap to fall
    /// into.
    #[cfg(windows)]
    #[test]
    fn readers_wait_for_a_writer_that_has_the_file_away() {
        let dir = scratch_dir("file-away");
        let path = dir.join("file");
        let lock_path = dir.join("file.lock");
        // As writers do before their first write, which only adds the file.
        let prepared = File::create(&lock_path).and_then(|_| std::fs::write(&path, [0u8; 4096]));
        assert!(prepared.is_ok(), "{prepared:?}");
        let written_all = AtomicBool::new(false);

        std::thread::scope(|scope| {
            let readers: Vec<_> = (0..2)
                .map(|_| {
                    scope.spawn(|| {
                        while !written_all.load(Ordering::SeqCst) {
                            let read = while_not_replaced(&lock_path, || std::fs::read(&path))
                                .map(|contents| contents.len());
                            assert!(matches!(read, Ok(4096)), "{read:?}");
                        }
                    })
                })
                .collect();
            for round in 0..200u32 {
                let written = File::options()
                    .create(true)
                    .truncate(false)
                    .write(true)
                    .open(&lock_path)
                    .and_then(|lock| {
                        lock.lock()?;
                        std::fs::remove_file(&path)?;
                        std::fs::write(&path, [round.to_le_bytes()[0]; 4096])
                    });
                assert!(written.is_ok(), "{written:?}");
            }
            written_all.store(true, Ordering::SeqCst);
            for reader in readers {
                assert!(reader.join().is_ok());
            }
        });
    }
}
