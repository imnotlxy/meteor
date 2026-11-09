//! How [`scratch_dir_in`] tells abandoned directories from owned ones, with
//! real processes holding them.

use std::{
    env, fs,
    io::{BufRead, BufReader, Read},
    path::{Path, PathBuf},
    process::{Child, ChildStdin, ChildStdout, Command, Stdio},
    sync::{
        Barrier,
        atomic::{AtomicUsize, Ordering},
    },
    thread,
};

use super::scratch::{claim, scratch_dir, scratch_dir_in};

const HOLDER_PARENT: &str = "METEOR_SCRATCH_HOLDER_PARENT";
const HOLDER_TEST: &str = "testing::scratch_tests::holder_process";
const HOLDING: &str = "holding ";

/// Not a test of its own: the body of the process [`Holder`] starts. Without
/// the variable it has nothing to do.
#[test]
fn holder_process() {
    let Ok(parent) = env::var(HOLDER_PARENT) else {
        return;
    };
    let dir = scratch_dir_in(Path::new(&parent), "holder");
    println!("{HOLDING}{}", dir.display());
    let _ = std::io::stdin().read_to_end(&mut Vec::new());
}

/// Another process that owns a scratch directory under the given parent
/// until it is killed or its stdin closes.
struct Holder {
    process: Child,
    stdin: Option<ChildStdin>,
    dir: PathBuf,
}

impl Holder {
    fn start(parent: &Path) -> Self {
        let test_binary = match env::current_exe() {
            Ok(path) => path,
            Err(error) => panic!("the test binary has no path: {error}"),
        };
        let spawned = Command::new(test_binary)
            .args(["--exact", HOLDER_TEST, "--nocapture"])
            .env(HOLDER_PARENT, parent)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn();
        let mut process = match spawned {
            Ok(process) => process,
            Err(error) => panic!("starting the holder failed: {error}"),
        };
        let stdin = process.stdin.take();
        let Some(stdout) = process.stdout.take() else {
            panic!("the holder has no stdout");
        };
        let dir = Self::announced_dir(stdout);
        Self {
            process,
            stdin,
            dir,
        }
    }

    fn announced_dir(stdout: ChildStdout) -> PathBuf {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            // libtest prints its test name without a newline first.
            if let Some((_, dir)) = line.split_once(HOLDING) {
                return PathBuf::from(dir);
            }
        }
        panic!("the holder exited without a directory");
    }

    fn kill(&mut self) {
        if let Err(error) = self.process.kill() {
            panic!("killing the holder failed: {error}");
        }
        if let Err(error) = self.process.wait() {
            panic!("waiting for the killed holder failed: {error}");
        }
    }
}

impl Drop for Holder {
    fn drop(&mut self) {
        self.stdin.take();
        let _ = self.process.wait();
    }
}

fn lock_of(dir: &Path) -> PathBuf {
    let mut name = dir.as_os_str().to_owned();
    name.push(".lock");
    PathBuf::from(name)
}

fn entries(dir: &Path) -> Vec<PathBuf> {
    match fs::read_dir(dir) {
        Ok(entries) => entries.flatten().map(|entry| entry.path()).collect(),
        Err(error) => panic!("listing {dir:?} failed: {error}"),
    }
}

fn write_marker(dir: &Path) {
    if let Err(error) = fs::write(dir.join("marker"), "kept") {
        panic!("writing into {dir:?} failed: {error}");
    }
}

#[test]
fn a_killed_owners_directory_is_reclaimed_by_the_next_scratch_dir() {
    let parent = scratch_dir("reclaim-killed");
    let mut holder = Holder::start(&parent);
    write_marker(&holder.dir);

    holder.kill();
    assert!(
        holder.dir.exists(),
        "SIGKILL must leave the directory behind"
    );

    let next = scratch_dir_in(&parent, "next");

    assert!(!holder.dir.exists());
    assert!(!lock_of(&holder.dir).exists());
    assert!(next.exists());
}

#[test]
fn a_running_owners_directory_is_left_alone() {
    let parent = scratch_dir("reclaim-running");
    let holder = Holder::start(&parent);
    write_marker(&holder.dir);

    let next = scratch_dir_in(&parent, "next");
    drop(next);

    assert!(holder.dir.join("marker").exists());
    assert!(lock_of(&holder.dir).exists());
}

#[test]
fn a_directory_owned_in_this_process_is_left_alone() {
    let parent = scratch_dir("reclaim-same-process");
    let first = scratch_dir_in(&parent, "first");
    write_marker(&first);

    let _second = scratch_dir_in(&parent, "second");

    assert!(first.join("marker").exists());
}

/// A reclaimer can find a lock file between its creation and its locking,
/// take the lock nobody holds yet and remove the file.
#[test]
fn a_lock_file_a_reclaimer_removed_before_it_was_locked_is_given_up() {
    let parent = scratch_dir("reclaimed-before-locked");
    let lock = match tempfile::Builder::new()
        .prefix("meteor-scratch-taken-")
        .suffix(".lock")
        .tempfile_in(&parent)
    {
        Ok(lock) => lock,
        Err(error) => panic!(
            "creating a lock file in {:?} failed: {error}",
            parent.as_ref()
        ),
    };
    if let Err(error) = fs::remove_file(lock.path()) {
        panic!("removing {:?} failed: {error}", lock.path());
    }

    let claimed = claim(&parent, lock);

    assert!(
        matches!(claimed, Ok(None)),
        "{:?}",
        claimed.map(|dir| dir.map(|dir| dir.to_path_buf()))
    );
    assert_eq!(entries(&parent), Vec::<PathBuf>::new());
}

#[test]
fn dropping_removes_the_directory_and_its_lock() {
    let parent = scratch_dir("drop");

    drop(scratch_dir_in(&parent, "dropped"));

    assert_eq!(entries(&parent), Vec::<PathBuf>::new());
}

#[test]
fn a_lock_file_whose_directory_is_gone_is_reclaimed() {
    let parent = scratch_dir("reclaim-orphan-lock");
    let mut holder = Holder::start(&parent);
    holder.kill();
    if let Err(error) = fs::remove_dir_all(&holder.dir) {
        panic!("removing {:?} failed: {error}", holder.dir);
    }

    let next = scratch_dir_in(&parent, "next");

    assert_eq!(entries(&parent).len(), 2, "only next and its lock remain");
    assert!(next.exists());
}

/// A file in the directory's place makes the removal fail on any platform
/// and for any user. Losing the lock file here would lose the only trace of
/// the leftover, so a later scan could never retry.
#[test]
fn what_cannot_be_removed_keeps_its_lock_and_is_retried() {
    let parent = scratch_dir("reclaim-retry");
    let mut holder = Holder::start(&parent);
    holder.kill();
    let replaced = fs::remove_dir_all(&holder.dir).and_then(|()| fs::write(&holder.dir, ""));
    if let Err(error) = replaced {
        panic!("replacing {:?} failed: {error}", holder.dir);
    }

    drop(scratch_dir_in(&parent, "failing"));
    assert!(lock_of(&holder.dir).exists());

    if let Err(error) = fs::remove_file(&holder.dir) {
        panic!("removing {:?} failed: {error}", holder.dir);
    }
    drop(scratch_dir_in(&parent, "retrying"));
    assert_eq!(entries(&parent), Vec::<PathBuf>::new());
}

#[test]
fn files_that_are_not_scratch_directories_are_never_touched() {
    let parent = scratch_dir("reclaim-foreign");
    let foreign_dir = parent.join("meteor-other");
    let foreign_lock = parent.join("meteor-other.lock");
    if let Err(error) = fs::create_dir(&foreign_dir).and_then(|()| fs::write(&foreign_lock, "")) {
        panic!("preparing foreign files failed: {error}");
    }

    drop(scratch_dir_in(&parent, "next"));

    assert!(foreign_dir.exists());
    assert!(foreign_lock.exists());
}

/// Every creation also scans, so each one races the others' creations and
/// removals. A directory lost to a scan shows up as a missing marker, and a
/// lock lost to one as a directory no owner protects. Losses are counted
/// rather than asserted in place, as a panicking thread would leave the
/// others waiting at the barrier.
#[test]
fn concurrent_creators_never_remove_each_others_directories() {
    const THREADS: usize = 8;
    const ROUNDS: usize = 200;

    let parent = scratch_dir("reclaim-concurrent");
    let barrier = Barrier::new(THREADS);
    let losses = AtomicUsize::new(0);
    thread::scope(|scope| {
        for _ in 0..THREADS {
            scope.spawn(|| {
                for _ in 0..ROUNDS {
                    barrier.wait();
                    let dir = scratch_dir_in(&parent, "racer");
                    let written = fs::write(dir.join("marker"), "kept").is_ok();
                    barrier.wait();
                    if !written || !dir.join("marker").exists() || !lock_of(&dir).exists() {
                        losses.fetch_add(1, Ordering::Relaxed);
                    }
                    barrier.wait();
                }
            });
        }
    });

    assert_eq!(losses.into_inner(), 0);
    assert_eq!(entries(&parent), Vec::<PathBuf>::new());
}
