//! Kills a child process at every crash point a session passes, and checks
//! after each kill that the session file still gets the account signed in.
//!
//! What to kill is enumerated from a dry run, so a new crash point is covered
//! the moment the workload reaches it, and one it doesn't reach fails the test.
//!
//! The server rotates like Matrix Authentication Service: a refresh token can
//! be redeemed again until the tokens of its first redemption were used. That
//! is what makes a process dying between the answer and the write survivable,
//! and why nothing may use new tokens before they are on disk.

#![cfg(unix)]

use meteor_faults::POINTS;
use meteor_net::{
    FileRefreshLock, Net, SessionMeta, SessionStore, SessionTokens, StoredAuthSession,
    StoredSession, UserSession,
    testing::{Route, scripted_server},
};
use ruma::{api::client::account::whoami, owned_device_id, owned_user_id};
use serde_json::json;
use std::{
    collections::BTreeMap,
    env, fs,
    os::unix::process::ExitStatusExt,
    path::Path,
    process::{Command, ExitStatus, Stdio},
    sync::{Arc, Mutex, MutexGuard},
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const WORKLOAD_DIRECTORY: &str = "METEOR_NET_CRASH_WORKLOAD";
const REFRESHES: u32 = 2;
const SIGKILL: i32 = 9;

fn tokens_of(generation: u32) -> SessionTokens {
    SessionTokens {
        access_token: format!("access-{generation}"),
        refresh_token: Some(format!("refresh-{generation}")),
        access_token_expiry: None,
    }
}

/// Tokens a process stored over the good ones after its lease lapsed.
fn revoked_tokens() -> SessionTokens {
    SessionTokens {
        access_token: "revoked-access".to_owned(),
        refresh_token: Some("revoked-refresh".to_owned()),
        access_token_expiry: None,
    }
}

#[derive(Default)]
struct RotatingServer {
    generation: u32,
    latest_used: bool,
    turned_down: Vec<String>,
}

impl RotatingServer {
    fn refresh(&mut self, presented: &str) -> Route {
        let current = self.generation;
        let is = |generation| tokens_of(generation).refresh_token.as_deref() == Some(presented);
        if is(current) {
            self.generation += 1;
            self.latest_used = false;
        } else if !(current > 0 && is(current - 1) && !self.latest_used) {
            self.turned_down.push(presented.to_owned());
            return unknown_token();
        }
        let issued = tokens_of(self.generation);
        Route::ok(json!({
            "access_token": issued.access_token,
            "refresh_token": issued.refresh_token,
            "expires_in_ms": 300_000,
        }))
    }

    fn whoami(&mut self, access_token: Option<&str>) -> Route {
        if access_token != Some(tokens_of(self.generation).access_token.as_str()) {
            return unknown_token();
        }
        self.latest_used = true;
        Route::ok(json!({ "user_id": "@me:localhost", "device_id": "DEVICE" }))
    }
}

fn unknown_token() -> Route {
    Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone", "soft_logout": false }),
    )
}

fn locked(server: &Mutex<RotatingServer>) -> MutexGuard<'_, RotatingServer> {
    server
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

async fn serve(server: Arc<Mutex<RotatingServer>>) -> String {
    let (url, _) = scripted_server(move |line, token, body| {
        if line.contains("/versions") {
            return Route::ok(json!({ "versions": ["v1.11"] }));
        }
        if line.contains("/refresh") {
            let body: serde_json::Value = serde_json::from_slice(body).unwrap_or_default();
            let presented = body["refresh_token"].as_str().unwrap_or_default();
            return locked(&server).refresh(presented);
        }
        locked(&server).whoami(token)
    })
    .await;
    url
}

/// A session whose stored tokens are dead and whose good ones are the
/// replaced ones, which takes the workload through the fallback first.
fn store_overwritten_session(dir: &Path, homeserver: &str) -> TestResult {
    let session = StoredAuthSession::Matrix(UserSession {
        meta: SessionMeta {
            user_id: owned_user_id!("@me:localhost"),
            device_id: owned_device_id!("DEVICE"),
        },
        tokens: revoked_tokens(),
    });
    fs::create_dir_all(dir)?;
    SessionStore::at(dir).write(&StoredSession {
        homeserver_url: format!("{homeserver}/"),
        session,
        replaced_tokens: Some(tokens_of(0)),
        refresh_in_flight: None,
    })?;
    Ok(())
}

async fn run_workload(dir: &Path) -> TestResult {
    let store = SessionStore::at(dir);
    let Some(stored) = store.load()? else {
        return Err("no stored session".into());
    };
    let lock = Arc::new(FileRefreshLock::at(dir));
    let net = Net::restore(stored, store, lock, meteor_net::AccountTasks::new())?;
    net.send(whoami::v3::Request::new()).await?;
    for _ in 0..REFRESHES {
        net.refresh_access_token().await?;
        net.send(whoami::v3::Request::new()).await?;
    }
    Ok(())
}

/// What the child process runs. It isn't a test of its own, hence ignored and
/// doing nothing outside of a child.
#[tokio::test]
#[ignore = "the workload of the crash tests, run by them in a child process"]
async fn crash_workload() -> TestResult {
    if let Some(dir) = env::var_os(WORKLOAD_DIRECTORY) {
        run_workload(Path::new(&dir)).await?;
    }
    Ok(())
}

/// The server has to go on answering while this waits.
async fn run_child(
    dir: &Path,
    variable: &'static str,
    value: String,
) -> Result<ExitStatus, String> {
    let dir = dir.to_path_buf();
    tokio::task::spawn_blocking(move || {
        Command::new(env::current_exe()?)
            .args(["--exact", "crash_workload", "--ignored", "--nocapture"])
            .env(WORKLOAD_DIRECTORY, dir)
            .env(variable, value)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
    })
    .await
    .map_err(|error| error.to_string())?
    .map_err(|error| error.to_string())
}

/// Every point a clean run passes, and how many times.
async fn dry_run(directory: &Path) -> Result<BTreeMap<String, u32>, Box<dyn std::error::Error>> {
    let homeserver = serve(Arc::default()).await;
    let session = directory.join("dry-run");
    store_overwritten_session(&session, &homeserver)?;
    let trace = directory.join("trace");
    let status = run_child(
        &session,
        "METEOR_CRASH_TRACE",
        trace.to_string_lossy().into_owned(),
    )
    .await?;
    assert!(status.success(), "the dry run failed: {status}");
    let mut passings = BTreeMap::new();
    for point in fs::read_to_string(trace)?.lines() {
        *passings.entry(point.to_owned()).or_insert(0) += 1;
    }
    Ok(passings)
}

async fn check_a_kill_at(directory: &Path, point: &str, passing: u32) -> TestResult {
    let context = format!("killed at {point}:{passing}");
    let server = Arc::new(Mutex::new(RotatingServer::default()));
    let homeserver = serve(server.clone()).await;
    let session = directory.join(format!("{point}-{passing}"));
    store_overwritten_session(&session, &homeserver)?;

    let status = run_child(&session, "METEOR_CRASH_AT", format!("{point}:{passing}")).await?;
    assert_eq!(status.signal(), Some(SIGKILL), "{context}: {status}");

    let store = SessionStore::at(&session);
    assert!(store.load()?.is_some(), "{context}: no session left");
    let resumed = run_workload(&session).await;
    assert!(resumed.is_ok(), "{context}: {resumed:?}");

    let server = locked(&server);
    let expected = tokens_of(server.generation);
    // The lifetime the server gives starts with each answer.
    let stored = store.load()?.map(|stored| SessionTokens {
        access_token_expiry: None,
        ..stored.session.tokens().clone()
    });
    assert_eq!(stored, Some(expected), "{context}");
    let turned_down: Vec<&String> = server
        .turned_down
        .iter()
        .filter(|token| Some(token.as_str()) != revoked_tokens().refresh_token.as_deref())
        .collect();
    assert_eq!(turned_down, Vec::<&String>::new(), "{context}");
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn every_crash_point_of_a_session_leaves_it_signed_in() -> TestResult {
    let directory = tempfile::tempdir()?;
    let passings = dry_run(directory.path()).await?;

    let reached: Vec<&str> = passings.keys().map(String::as_str).collect();
    let mut declared: Vec<&str> = POINTS
        .iter()
        .copied()
        .filter(|point| point.starts_with("net."))
        .collect();
    declared.sort_unstable();
    assert_eq!(reached, declared, "the workload must reach every net point");
    assert_eq!(passings["net.refresh.commit.after"], REFRESHES);

    for (point, count) in &passings {
        for passing in 1..=*count {
            check_a_kill_at(directory.path(), point, passing).await?;
        }
    }
    Ok(())
}
