//! What the crate's tests share.

#[path = "../../hub/src/client/testing/scratch.rs"]
mod scratch;

pub(crate) use scratch::{ScratchDir, scratch_dir};

use crate::accounts::layout::AccountDir;
use std::{
    io::{BufRead, BufReader, Read},
    process::{Child, Command, Stdio},
};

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
        let child = Command::new(this_test_binary)
            .args([
                "--exact",
                "testing::hold_an_account",
                "--ignored",
                "--nocapture",
            ])
            .env(ACCOUNT_TO_HOLD, account.path())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn();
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
