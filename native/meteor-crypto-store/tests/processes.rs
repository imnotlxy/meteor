//! Real processes on one file, as what the OS lock promises is about processes
//! that wait, stop and die.

use matrix_sdk_crypto::store::CryptoStore;
use meteor_crypto_store::{DATABASE_NAME, OlmStore, StoreError, WRITE_LOCK_NAME};
use rusqlite::{Connection, ErrorCode};
use std::{
    env,
    error::Error,
    fs::OpenOptions,
    io::{BufRead, BufReader, Write, stdin},
    path::Path,
    process::{Child, ChildStdin, Command, Stdio},
    sync::mpsc::{self, Receiver},
    thread,
    time::Duration,
};
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn Error>>;

const ROLE: &str = "METEOR_CRYPTO_STORE_ROLE";
const DIR: &str = "METEOR_CRYPTO_STORE_DIR";
const REPLY: &str = "reply: ";
const KEY: &str = "probe";

/// rusqlite gives every connection five seconds of waiting. The waits below
/// have to outlast them for the test to say anything.
const PAST_SQLITES_WAIT: Duration = Duration::from_millis(5500);

struct Process {
    child: Child,
    stdin: ChildStdin,
    replies: Receiver<String>,
}

impl Process {
    fn spawn(dir: &Path, role: &str) -> Result<Self, Box<dyn Error>> {
        let mut child = Command::new(env::current_exe()?)
            .args(["--exact", "process", "--ignored", "--nocapture"])
            .env(ROLE, role)
            .env(DIR, dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
            return Err("the process has no pipes".into());
        };
        let (reply, replies) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if let Some(text) = line.strip_prefix(REPLY)
                    && reply.send(text.to_owned()).is_err()
                {
                    return;
                }
            }
        });
        Ok(Self {
            child,
            stdin,
            replies,
        })
    }

    fn reply(&self) -> Result<String, Box<dyn Error>> {
        Ok(self.replies.recv()?)
    }

    fn go_on(&mut self) -> TestResult {
        writeln!(self.stdin)?;
        Ok(())
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn wait_to_go_on() -> TestResult {
    let mut line = String::new();
    stdin().read_line(&mut line)?;
    Ok(())
}

/// What a participant does for a write: the OS lock, then SQLite's.
fn write_until_told(dir: &Path) -> TestResult {
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(WRITE_LOCK_NAME))?;
    lock.lock()?;
    let connection = Connection::open(dir.join(DATABASE_NAME))?;
    connection.execute_batch("BEGIN IMMEDIATE")?;
    println!("{REPLY}writing");
    wait_to_go_on()?;
    connection.execute_batch("COMMIT")?;
    Ok(())
}

async fn open_when_told(dir: &Path) -> TestResult {
    println!("{REPLY}ready");
    wait_to_go_on()?;
    let opened = OlmStore::open(dir, &std::process::id().to_string()).await;
    println!(
        "{REPLY}{:?}",
        opened.map(|_| ()).map_err(|error| error.to_string())
    );
    Ok(())
}

#[tokio::test]
#[ignore = "one of the processes of the tests below"]
async fn process() -> TestResult {
    let dir = env::var(DIR)?;
    match env::var(ROLE)?.as_str() {
        "write" => write_until_told(Path::new(&dir)),
        "open" => open_when_told(Path::new(&dir)).await,
        role => Err(format!("no such role: {role}").into()),
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_write_waits_for_another_process_however_long_it_takes() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    let mut other = Process::spawn(dir.path(), "write")?;
    assert_eq!(other.reply()?, "writing");

    let writing = tokio::spawn({
        let store = store.clone();
        async move { store.set_custom_value(KEY, vec![1]).await }
    });
    tokio::time::sleep(PAST_SQLITES_WAIT).await;
    assert!(!writing.is_finished());
    other.go_on()?;

    writing.await??;
    assert_eq!(store.get_custom_value(KEY).await?, Some(vec![1]));
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn opening_waits_for_another_process_however_long_it_takes() -> TestResult {
    let dir = tempdir()?;
    drop(OlmStore::open(dir.path(), "first").await?);
    let mut other = Process::spawn(dir.path(), "write")?;
    assert_eq!(other.reply()?, "writing");

    let path = dir.path().to_owned();
    let opening = tokio::spawn(async move { OlmStore::open(path, "second").await });
    tokio::time::sleep(PAST_SQLITES_WAIT).await;
    assert!(!opening.is_finished());
    other.go_on()?;

    opening.await??;
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn a_process_dying_in_a_write_lets_the_others_go_on() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    let other = Process::spawn(dir.path(), "write")?;
    assert_eq!(other.reply()?, "writing");

    let writing = tokio::spawn({
        let store = store.clone();
        async move { store.set_custom_value(KEY, vec![1]).await }
    });
    drop(other);

    writing.await??;
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn eight_processes_making_a_new_file_together_all_get_it() -> TestResult {
    for _ in 0..3 {
        let dir = tempdir()?;
        let mut processes = (0..8)
            .map(|_| Process::spawn(dir.path(), "open"))
            .collect::<Result<Vec<_>, _>>()?;
        for process in &processes {
            assert_eq!(process.reply()?, "ready");
        }
        for process in &mut processes {
            process.go_on()?;
        }
        for process in &processes {
            assert_eq!(process.reply()?, "Ok(())");
        }
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn a_tool_outside_of_the_lock_is_a_busy_store() -> TestResult {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    let tool = Connection::open(dir.path().join(DATABASE_NAME))?;
    tool.execute_batch("BEGIN IMMEDIATE")?;

    let busy = store.set_custom_value(KEY, vec![1]).await;

    let Err(StoreError::Sqlite(error)) = busy else {
        panic!("{busy:?}");
    };
    assert_eq!(error.sqlite_error_code(), Some(ErrorCode::DatabaseBusy));
    tool.execute_batch("ROLLBACK")?;
    store.set_custom_value(KEY, vec![1]).await?;
    Ok(())
}
