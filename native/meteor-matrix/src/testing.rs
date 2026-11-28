//! What the crate's tests share.

pub(crate) mod scope;
pub(crate) mod scoped;

pub(crate) use meteor_net::testing::{ScratchDir, Streams, scratch_dir, spawn};

use crate::accounts::layout::AccountDir;
use memchr::memmem;
use std::{
    fs,
    io::{BufRead, BufReader, Read},
    path::Path,
    process::{Child, Command, ExitStatus},
};

/// Whether a process ended the way a crash point of `meteor_faults` ends it:
/// killed by SIGKILL on Unix, and by `abort` elsewhere, whose exit code on
/// Windows is `STATUS_STACK_BUFFER_OVERRUN` from `__fastfail`.
pub(crate) fn died_at_crash_point(status: ExitStatus) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        const SIGKILL: i32 = 9;
        status.signal() == Some(SIGKILL)
    }
    #[cfg(windows)]
    {
        const STATUS_STACK_BUFFER_OVERRUN: u32 = 0xC000_0409;
        status.code().map(|code| code as u32) == Some(STATUS_STACK_BUFFER_OVERRUN)
    }
}

/// Which of a crash test's kills one test does: every `of`th, from the
/// `first` on. Each kill is the workload run in processes of its own, so all
/// of them in one test come close to the time limit of a test on a busy
/// machine. Shared out, each test has that limit to itself and runs alongside
/// the others.
#[derive(Clone, Copy)]
pub(crate) struct Share {
    first: usize,
    of: usize,
}

pub(crate) const ALL: Share = nth_of(1, 1);

pub(crate) const fn nth_of(first: usize, of: usize) -> Share {
    assert!(first >= 1 && first <= of);
    Share { first, of }
}

impl Share {
    pub(crate) fn of<T>(self, kills: impl IntoIterator<Item = T>) -> impl Iterator<Item = T> {
        kills.into_iter().skip(self.first - 1).step_by(self.of)
    }
}

#[test]
fn the_shares_of_a_crash_test_make_up_all_its_kills() {
    let kills = 1..=11;
    for of in 1..=4 {
        let mut shared: Vec<u32> = (1..=of)
            .flat_map(|first| nth_of(first, of).of(kills.clone()))
            .collect();
        shared.sort_unstable();
        assert_eq!(shared, kills.clone().collect::<Vec<_>>());
    }
}

/// Copies the folder `from` with all it holds to `to`.
pub(crate) fn copy_tree(from: &Path, to: &Path) {
    let copied = (|| -> std::io::Result<()> {
        fs::create_dir_all(to)?;
        for entry in fs::read_dir(from)? {
            let entry = entry?;
            let target = to.join(entry.file_name());
            match entry.file_type()?.is_dir() {
                true => copy_tree(&entry.path(), &target),
                false => {
                    fs::copy(entry.path(), target)?;
                }
            }
        }
        Ok(())
    })();
    if let Err(error) = copied {
        panic!("copying {} failed: {error}", from.display());
    }
}

/// Makes what is stored in `dir` name the server at `to` instead of `from`,
/// so that nothing in it can reach `from` any more. Only text names it,
/// which keeps the rest of the files as they were.
pub(crate) fn move_server(dir: &Path, from: &str, to: &str) {
    let moved = (|| -> std::io::Result<()> {
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            if entry.file_type()?.is_dir() {
                move_server(&entry.path(), from, to);
                continue;
            }
            let bytes = fs::read(entry.path())?;
            if memmem::find(&bytes, from.as_bytes()).is_none() {
                continue;
            }
            let Ok(text) = String::from_utf8(bytes) else {
                panic!("{} names {from} other than as text", entry.path().display());
            };
            fs::write(entry.path(), text.replace(from, to))?;
        }
        Ok(())
    })();
    if let Err(error) = moved {
        panic!("moving {} to {to} failed: {error}", dir.display());
    }
}

/// Another process with an account open, which only its death ends: what
/// the file locks are about can't be shown from within one process.
pub(crate) struct OtherProcess(Child);

const ACCOUNT_TO_HOLD: &str = "METEOR_TEST_ACCOUNT_TO_HOLD";
const HOLDING: &str = "holding the account";

impl OtherProcess {
    /// Returns once the process has the account locked.
    pub(crate) fn holding_open(account: &AccountDir) -> Self {
        let Ok(this_test_binary) = std::env::current_exe() else {
            panic!("the test binary has no path");
        };
        let mut command = Command::new(this_test_binary);
        command
            .args([
                "--exact",
                "testing::hold_an_account",
                "--ignored",
                "--nocapture",
            ])
            .env(ACCOUNT_TO_HOLD, account.path());
        let child = spawn(command, Streams::piped_in_and_out());
        let mut child = match child {
            Ok(child) => child,
            Err(error) => panic!("starting the other process failed: {error}"),
        };
        let Some(stdout) = child.stdout.take() else {
            panic!("the other process has no stdout");
        };
        let holding = BufReader::new(stdout)
            .lines()
            .map_while(Result::ok)
            .any(|line| line == HOLDING);
        assert!(holding, "the other process failed to lock the account");
        Self(child)
    }
}

impl Drop for OtherProcess {
    fn drop(&mut self) {
        drop(self.0.stdin.take());
        let _ = self.0.wait();
    }
}

/// The body of [`OtherProcess`], which runs just this: holds the account
/// until its stdin closes.
#[test]
#[ignore = "only runs as the other process of a test"]
fn hold_an_account() {
    let Some(account) = std::env::var_os(ACCOUNT_TO_HOLD) else {
        panic!("{ACCOUNT_TO_HOLD} is not set");
    };
    let lock = AccountDir::at(account.into()).lock();
    assert!(lock.is_ok(), "{lock:?}");
    println!("{HOLDING}");
    let _ = std::io::stdin().read_to_end(&mut Vec::new());
}
