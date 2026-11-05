//! The main app and the notification service extension refresh the same
//! session. A process that iOS suspended mid-refresh can resume after the
//! other one refreshed the same token and store tokens the server has since
//! revoked; the session must then go on with the tokens it overwrote.
//!
//! Each simulated process runs on a thread and runtime of its own, as the
//! session file lock blocks its thread. The suspended main app has a store of
//! its own too: that stands in for its refresh lease lapsing, which is what
//! lets the other process refresh while its request is under way.

use super::{
    MAIN_PROCESS_LOCK_HOLDER, MAIN_SESSION_TESTS, SESSION_FILE, SESSION_LOCK_FILE, SESSION_SWITCH,
    StoredAuthSession, StoredSession, TokenAdoption, adopt_other_stored_tokens_at,
    end_rejected_session_at, ensure_data_path_at, install_session_persistence_at,
    lock_session_file_at, main_app_client_builder, persist_client_session_at,
    read_stored_session_at, remove_stored_session_at, replaced_tokens_after_writing,
    restore_stored_session_at, stored_to_auth_session, teardown_local_session_at,
    with_standalone_client, write_stored_session_at,
};
use crate::client::session::{
    layout::{self, AccountDir},
    legacy_layout, registry,
};
use matrix_sdk::{
    Client, SessionMeta, SessionTokens,
    authentication::{matrix::MatrixSession, oauth::UserSession},
    ruma::{owned_device_id, owned_user_id, room_id},
};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    fs::TryLockError,
    future::Future,
    path::{Path, PathBuf},
    sync::{
        Arc, Barrier, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::oneshot,
    time::Instant,
};

fn scratch_dir(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("meteor-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    dir
}

fn tokens(access: &str, refresh: &str) -> SessionTokens {
    SessionTokens {
        access_token: access.to_owned(),
        refresh_token: Some(refresh.to_owned()),
    }
}

/// The tokens the fake server hands out with its `number`th refresh.
fn issued(number: u32) -> SessionTokens {
    tokens(
        &format!("issued-access-{number}"),
        &format!("issued-refresh-{number}"),
    )
}

fn oauth_session(
    homeserver_url: &str,
    current: SessionTokens,
    replaced_tokens: Option<SessionTokens>,
) -> StoredSession {
    StoredSession {
        homeserver_url: homeserver_url.to_owned(),
        session: StoredAuthSession::OAuth {
            client_id: "meteor".to_owned(),
            user_session: UserSession {
                meta: SessionMeta {
                    user_id: owned_user_id!("@me:localhost"),
                    device_id: owned_device_id!("DEVICE"),
                },
                tokens: current,
            },
        },
        replaced_tokens,
    }
}

fn store(dir: &Path, stored: &StoredSession) {
    let written = write_stored_session_at(dir, stored);
    assert!(written.is_ok(), "{written:?}");
}

fn stored_tokens(dir: &Path) -> (Option<SessionTokens>, Option<SessionTokens>) {
    match read_stored_session_at(dir) {
        Some(stored) => (
            Some(stored.session.tokens().clone()),
            stored.replaced_tokens,
        ),
        None => (None, None),
    }
}

#[tokio::test]
async fn a_write_keeps_the_tokens_it_replaces_until_other_tokens_replace_them() {
    let dir = scratch_dir("replaced-tokens");
    let client = match main_app_client_builder(&dir.join("data"))
        .homeserver_url("http://127.0.0.1:1")
        .build()
        .await
    {
        Ok(client) => client,
        Err(error) => panic!("building the client failed: {error:?}"),
    };
    let restored = client
        .restore_session(MatrixSession {
            meta: SessionMeta {
                user_id: owned_user_id!("@me:localhost"),
                device_id: owned_device_id!("DEVICE"),
            },
            tokens: tokens("stale", "stale-refresh"),
        })
        .await;
    assert!(restored.is_ok(), "{restored:?}");
    store(
        &dir,
        &oauth_session("http://127.0.0.1:1", tokens("fresh", "fresh-refresh"), None),
    );

    let first = persist_client_session_at(&dir, &client);
    let after_first = stored_tokens(&dir);
    let repeated = persist_client_session_at(&dir, &client);
    let after_repeating = stored_tokens(&dir);
    let adopted = adopt_other_stored_tokens_at(&dir, &tokens("stale", "stale-refresh"));
    let after_adopting = stored_tokens(&dir);
    let _ = std::fs::remove_dir_all(&dir);

    assert!(first.is_ok() && repeated.is_ok(), "{first:?} {repeated:?}");
    let stale_over_fresh = (
        Some(tokens("stale", "stale-refresh")),
        Some(tokens("fresh", "fresh-refresh")),
    );
    assert_eq!(after_first, stale_over_fresh);
    assert_eq!(after_repeating, stale_over_fresh);
    assert_eq!(adopted, TokenAdoption::Adopted);
    assert_eq!(
        after_adopting,
        (Some(tokens("fresh", "fresh-refresh")), None)
    );
}

#[test]
fn another_accounts_session_inherits_no_tokens() {
    let previous = oauth_session("http://127.0.0.1:1", tokens("A1", "R1"), None);
    let next = StoredAuthSession::Matrix(MatrixSession {
        meta: SessionMeta {
            user_id: owned_user_id!("@other:localhost"),
            device_id: owned_device_id!("OTHER"),
        },
        tokens: tokens("A2", "R2"),
    });

    assert_eq!(replaced_tokens_after_writing(Some(previous), &next), None);
}

#[test]
fn rejected_tokens_fall_back_to_the_ones_they_replaced_once() {
    let dir = scratch_dir("adopt-replaced");
    let stale = tokens("A2", "R2");
    let fresh = tokens("A3", "R3");
    store(
        &dir,
        &oauth_session("http://127.0.0.1:1", stale.clone(), Some(fresh.clone())),
    );

    let adopted = adopt_other_stored_tokens_at(&dir, &stale);
    let after_adopting = stored_tokens(&dir);
    let adopted_again = adopt_other_stored_tokens_at(&dir, &fresh);
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(adopted, TokenAdoption::Adopted);
    assert_eq!(after_adopting, (Some(fresh), None));
    assert_eq!(adopted_again, TokenAdoption::NoOtherTokens);
}

#[test]
fn tokens_another_process_stored_are_tried_as_they_are() {
    let dir = scratch_dir("adopt-other-process");
    let nothing_dir = scratch_dir("adopt-nothing");
    let ours = tokens("A2", "R2");
    let theirs = tokens("A4", "R4");
    let overwritten = tokens("A3", "R3");
    store(
        &dir,
        &oauth_session(
            "http://127.0.0.1:1",
            theirs.clone(),
            Some(overwritten.clone()),
        ),
    );

    let adopted = adopt_other_stored_tokens_at(&dir, &ours);
    let after = stored_tokens(&dir);
    let without_session = adopt_other_stored_tokens_at(&nothing_dir, &ours);
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_dir_all(&nothing_dir);

    assert_eq!(adopted, TokenAdoption::Adopted);
    assert_eq!(after, (Some(theirs), Some(overwritten)));
    assert_eq!(without_session, TokenAdoption::NoOtherTokens);
}

#[test]
fn a_session_file_that_cannot_be_read_is_a_storage_failure() {
    let dir = scratch_dir("adopt-unreadable");
    let created = std::fs::create_dir_all(dir.join(SESSION_FILE));
    assert!(created.is_ok(), "{created:?}");

    let adopted = adopt_other_stored_tokens_at(&dir, &tokens("A2", "R2"));
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(adopted, TokenAdoption::StorageFailed);
}

#[test]
fn a_session_file_that_can_never_be_parsed_has_no_other_tokens() {
    let dir = scratch_dir("adopt-corrupt");
    let created = std::fs::create_dir_all(&dir);
    assert!(created.is_ok(), "{created:?}");
    let written = std::fs::write(dir.join(SESSION_FILE), "{");
    assert!(written.is_ok(), "{written:?}");

    let adopted = adopt_other_stored_tokens_at(&dir, &tokens("A2", "R2"));
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(adopted, TokenAdoption::NoOtherTokens);
}

#[test]
fn the_session_file_lock_excludes_other_holders_until_it_is_dropped() {
    let dir = scratch_dir("session-lock");
    let lock = match lock_session_file_at(&dir) {
        Ok(lock) => lock,
        Err(error) => panic!("locking failed: {error}"),
    };
    let other = match std::fs::File::options()
        .write(true)
        .open(dir.join(SESSION_LOCK_FILE))
    {
        Ok(other) => other,
        Err(error) => panic!("opening the lock file failed: {error}"),
    };

    let while_held = other.try_lock();
    drop(lock);
    let after_dropping = other.try_lock();
    let _ = std::fs::remove_dir_all(&dir);

    assert!(matches!(while_held, Err(TryLockError::WouldBlock)));
    assert!(after_dropping.is_ok(), "{after_dropping:?}");
}

#[test]
fn concurrent_writers_do_not_share_a_temporary_file() {
    let dir = scratch_dir("concurrent-writers");
    let barrier = Arc::new(Barrier::new(8));
    let writers: Vec<_> = (0..8)
        .map(|writer| {
            let (dir, barrier) = (dir.clone(), barrier.clone());
            std::thread::spawn(move || {
                barrier.wait();
                (0..50).all(|round| {
                    let current = tokens(&format!("A{writer}-{round}"), "R");
                    write_stored_session_at(
                        &dir,
                        &oauth_session("http://127.0.0.1:1", current, None),
                    )
                    .is_ok()
                })
            })
        })
        .collect();

    let all_written = writers
        .into_iter()
        .all(|writer| writer.join().unwrap_or(false));
    let left_behind = std::fs::read_dir(&dir).map(|entries| entries.count());
    let _ = std::fs::remove_dir_all(&dir);

    assert!(all_written);
    assert_eq!(left_behind.ok(), Some(1));
}

#[test]
fn concurrent_fallbacks_consume_the_replaced_tokens_once() {
    let dir = scratch_dir("concurrent-fallbacks");
    let stale = tokens("A2", "R2");
    let fresh = tokens("A3", "R3");
    store(
        &dir,
        &oauth_session("http://127.0.0.1:1", stale.clone(), Some(fresh.clone())),
    );
    let barrier = Arc::new(Barrier::new(8));
    let adopters: Vec<_> = (0..8)
        .map(|_| {
            let (dir, stale, barrier) = (dir.clone(), stale.clone(), barrier.clone());
            std::thread::spawn(move || {
                barrier.wait();
                adopt_other_stored_tokens_at(&dir, &stale)
            })
        })
        .collect();

    let adoptions: Vec<_> = adopters
        .into_iter()
        .map(|adopter| adopter.join().ok())
        .collect();
    let after = stored_tokens(&dir);
    let _ = std::fs::remove_dir_all(&dir);

    assert!(
        adoptions
            .iter()
            .all(|adoption| *adoption == Some(TokenAdoption::Adopted)),
        "{adoptions:?}"
    );
    assert_eq!(after, (Some(fresh), None));
}

struct RefreshToken {
    access: String,
    /// What this token was exchanged for.
    next: Option<String>,
}

/// A response the server keeps back until the test releases it, as a
/// connection of a suspended process would.
struct HeldRefresh {
    reached: oneshot::Sender<()>,
    release: oneshot::Receiver<()>,
}

/// Rotates refresh tokens like MAS: a used token is rejected with
/// `invalid_grant`, unless the tokens it was exchanged for were never used.
/// The client then seems to have missed the response, so those are revoked
/// and it gets new ones, which is how a second refresh invalidates what a
/// first one returned.
///
/// How many refreshes a scenario takes is not fixed: the SDK refreshes on any
/// 401 that finds no refresh under way, even when the rejected token has been
/// replaced already, so its own requests can add one. Tests assert what must
/// hold for any number of them, through [`live_tokens`] and
/// [`assert_only_the_race_replayed_a_refresh_token`].
#[derive(Default)]
struct AuthServer {
    active_access: HashSet<String>,
    used_access: HashSet<String>,
    refresh_tokens: HashMap<String, RefreshToken>,
    issued: u32,
    redemptions: HashMap<String, u32>,
    rejected: Vec<String>,
    held: HashMap<String, HeldRefresh>,
}

impl AuthServer {
    fn with_valid_tokens(access: &str, refresh: &str) -> Self {
        let mut server = Self::with_expired_access_token(access, refresh);
        server.active_access.insert(access.to_owned());
        server
    }

    fn with_expired_access_token(access: &str, refresh: &str) -> Self {
        let mut server = Self::default();
        server.refresh_tokens.insert(
            refresh.to_owned(),
            RefreshToken {
                access: access.to_owned(),
                next: None,
            },
        );
        server
    }

    fn rotate(&mut self, presented: &str) -> Option<SessionTokens> {
        let previous_result = self.refresh_tokens.get(presented)?.next.clone();
        if let Some(next) = previous_result {
            let next_token = self.refresh_tokens.get(&next)?;
            if next_token.next.is_some() || self.used_access.contains(&next_token.access) {
                return None;
            }
            self.active_access.remove(&next_token.access);
            self.refresh_tokens.remove(&next);
        }
        self.issued += 1;
        *self.redemptions.entry(presented.to_owned()).or_default() += 1;
        let result = issued(self.issued);
        let new_refresh = result.refresh_token.clone()?;
        let token = self.refresh_tokens.get_mut(presented)?;
        token.next = Some(new_refresh.clone());
        let spent_access = token.access.clone();
        self.active_access.remove(&spent_access);
        self.active_access.insert(result.access_token.clone());
        self.refresh_tokens.insert(
            new_refresh,
            RefreshToken {
                access: result.access_token.clone(),
                next: None,
            },
        );
        Some(result)
    }
}

/// Keeps the response to the next refresh with `refresh_token` back; the
/// first signal tells it arrived, the second one releases it.
fn hold_refresh(
    server: &Mutex<AuthServer>,
    refresh_token: &str,
) -> (oneshot::Receiver<()>, oneshot::Sender<()>) {
    let (reached, reached_signal) = oneshot::channel();
    let (release_signal, release) = oneshot::channel();
    if let Ok(mut server) = server.lock() {
        server
            .held
            .insert(refresh_token.to_owned(), HeldRefresh { reached, release });
    }
    (reached_signal, release_signal)
}

async fn read_request(stream: &mut TcpStream) -> Option<(String, Option<String>, String)> {
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 8192];
    let header_end = loop {
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            return None;
        }
        buffer.extend_from_slice(&chunk[..read]);
        if let Some(end) = buffer.windows(4).position(|window| window == b"\r\n\r\n") {
            break end + 4;
        }
    };
    let head = String::from_utf8_lossy(&buffer[..header_end]).into_owned();
    let mut lines = head.lines();
    let path = lines
        .next()?
        .split_whitespace()
        .nth(1)?
        .split('?')
        .next()?
        .to_owned();
    let (mut length, mut bearer) = (0, None);
    for line in lines {
        let lower = line.to_ascii_lowercase();
        if let Some(value) = lower.strip_prefix("content-length:") {
            length = value.trim().parse().unwrap_or(0);
        }
        if lower.starts_with("authorization:") {
            bearer = line.split_whitespace().nth(2).map(str::to_owned);
        }
    }
    while buffer.len() < header_end + length {
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            break;
        }
        buffer.extend_from_slice(&chunk[..read]);
    }
    let body = String::from_utf8_lossy(&buffer[header_end..]).into_owned();
    Some((path, bearer, body))
}

fn presented_refresh_token(body: &str) -> Option<&str> {
    body.split('&')
        .find_map(|pair| pair.strip_prefix("refresh_token="))
}

fn answer(
    server: &Mutex<AuthServer>,
    base: &str,
    path: &str,
    bearer: Option<String>,
    body: &str,
) -> (&'static str, Value) {
    let Ok(mut server) = server.lock() else {
        return ("500 Internal Server Error", json!({}));
    };
    if path.ends_with("/versions") {
        return ("200 OK", json!({ "versions": ["v1.11", "v1.15"] }));
    }
    if path.ends_with("auth_metadata") {
        return (
            "200 OK",
            json!({
                "issuer": format!("{base}/"),
                "authorization_endpoint": format!("{base}/authorize"),
                "token_endpoint": format!("{base}/oauth2/token"),
                "revocation_endpoint": format!("{base}/oauth2/revoke"),
                "registration_endpoint": format!("{base}/oauth2/registration"),
                "response_types_supported": ["code"],
                "response_modes_supported": ["query", "fragment"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
            }),
        );
    }
    if path == "/oauth2/token" {
        let presented = presented_refresh_token(body).unwrap_or_default();
        let Some(rotated) = server.rotate(presented) else {
            server.rejected.push(presented.to_owned());
            return ("400 Bad Request", json!({ "error": "invalid_grant" }));
        };
        return (
            "200 OK",
            json!({
                "access_token": rotated.access_token,
                "token_type": "Bearer",
                "expires_in": 300,
                "refresh_token": rotated.refresh_token,
            }),
        );
    }
    let Some(access) = bearer.filter(|token| server.active_access.contains(token)) else {
        return (
            "401 Unauthorized",
            json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "Token is not active", "soft_logout": false }),
        );
    };
    server.used_access.insert(access);
    if path.ends_with("/account/whoami") {
        return (
            "200 OK",
            json!({ "user_id": "@me:localhost", "device_id": "DEVICE" }),
        );
    }
    (
        "404 Not Found",
        json!({ "errcode": "M_UNRECOGNIZED", "error": "unsupported" }),
    )
}

async fn serve(server: Arc<Mutex<AuthServer>>) -> String {
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding the test server failed: {error}"),
    };
    let base = match listener.local_addr() {
        Ok(address) => format!("http://{address}"),
        Err(error) => panic!("the test server has no address: {error}"),
    };
    let served_base = base.clone();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let server = server.clone();
            let base = served_base.clone();
            tokio::spawn(async move {
                let Some((path, bearer, body)) = read_request(&mut stream).await else {
                    return;
                };
                let (status, response_body) = answer(&server, &base, &path, bearer, &body);
                let held = presented_refresh_token(&body)
                    .and_then(|presented| server.lock().ok()?.held.remove(presented));
                if let Some(held) = held {
                    let _ = held.reached.send(());
                    let _ = held.release.await;
                }
                let response_body = response_body.to_string();
                let response = format!(
                    "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{response_body}",
                    response_body.len()
                );
                let _ = stream.write_all(response.as_bytes()).await;
            });
        }
    });
    base
}

fn rejected_tokens(server: &Mutex<AuthServer>) -> Vec<String> {
    // Requests running at once may each try the same refresh token.
    let mut rejected = server
        .lock()
        .map(|server| server.rejected.clone())
        .unwrap_or_default();
    rejected.dedup();
    rejected
}

/// The only tokens the server accepts right now: those of its latest refresh.
fn live_tokens(server: &Mutex<AuthServer>) -> SessionTokens {
    let server = match server.lock() {
        Ok(server) => server,
        Err(error) => panic!("the test server panicked: {error}"),
    };
    let live = issued(server.issued);
    assert_eq!(
        server.active_access,
        HashSet::from([live.access_token.clone()])
    );
    live
}

fn refreshes_issued(server: &Mutex<AuthServer>) -> u32 {
    server.lock().map(|server| server.issued).unwrap_or(0)
}

/// The suspended main app and the push both redeem `R1`, which is the race
/// these tests play. Any other token redeemed twice, or any token turned down
/// other than the revoked `issued(1)`, would be a refresh gone wrong.
fn assert_only_the_race_replayed_a_refresh_token(server: &Mutex<AuthServer>) {
    let replayed: Vec<String> = server
        .lock()
        .map(|server| {
            server
                .redemptions
                .iter()
                .filter(|(_, redemptions)| **redemptions > 1)
                .map(|(token, _)| token.clone())
                .collect()
        })
        .unwrap_or_default();
    assert_eq!(replayed, ["R1"]);
    let rejected = rejected_tokens(server);
    assert!(
        rejected.iter().all(|token| token == "issued-refresh-1"),
        "{rejected:?}"
    );
}

/// Runs `work` on a thread and runtime of its own, like a separate process.
fn spawn_process<T, Work, Working>(work: Work) -> oneshot::Receiver<T>
where
    T: Send + 'static,
    Work: FnOnce() -> Working + Send + 'static,
    Working: Future<Output = T>,
{
    let (sender, receiver) = oneshot::channel();
    std::thread::spawn(move || {
        let runtime = match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(runtime) => runtime,
            Err(error) => panic!("starting the runtime failed: {error}"),
        };
        let _ = sender.send(runtime.block_on(work()));
        runtime.shutdown_background();
    });
    receiver
}

async fn finished<T>(process: oneshot::Receiver<T>) -> T {
    match process.await {
        Ok(value) => value,
        Err(error) => panic!("the process died: {error}"),
    }
}

async fn signalled(signal: oneshot::Receiver<()>) {
    if let Err(error) = signal.await {
        panic!("the signal never came: {error}");
    }
}

/// The main app making a request whose access token expired, through the real
/// save callback. Once that request is over it saves the same tokens again.
fn main_app_refreshing(dir: PathBuf) -> oneshot::Receiver<()> {
    spawn_process(move || async move {
        let Some(stored) = read_stored_session_at(&dir) else {
            panic!("no stored session");
        };
        let client = match main_app_client_builder(&dir.join("suspended-main-store"))
            .homeserver_url(&stored.homeserver_url)
            .build()
            .await
        {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        let installed =
            install_session_persistence_at(&client, dir.clone(), MAIN_PROCESS_LOCK_HOLDER).await;
        assert!(installed.is_ok());
        let restored = client
            .restore_session(stored_to_auth_session(stored.session))
            .await;
        assert!(restored.is_ok(), "{restored:?}");

        let _ = client.whoami().await;

        let repeated = persist_client_session_at(&dir, &client);
        assert!(repeated.is_ok(), "{repeated:?}");
    })
}

/// The fake server answers at once; what a test waits for is its own signals.
fn no_deadline() -> Instant {
    Instant::now() + Duration::from_secs(3600)
}

async fn whoami(client: &Client) -> Result<(), String> {
    client
        .whoami()
        .await
        .map(|_| ())
        .map_err(|error| error.to_string())
}

/// One push handled by the notification service extension, which refreshes
/// `refreshes` times on top of what its request needs. Tells whether it
/// succeeded and how many clients that took.
///
/// The SDK's start-up requests are over before it goes on: one still carrying
/// a token that a refresh here replaces would refresh once more, and one left
/// when the process ends could rotate tokens that nothing saves any more.
fn push_arriving(
    dir: PathBuf,
    holder: &'static str,
    refreshes: usize,
    started: Option<Arc<Barrier>>,
) -> oneshot::Receiver<(Result<(), String>, usize)> {
    spawn_process(move || async move {
        let clients = AtomicUsize::new(0);
        let result = with_standalone_client(
            &dir,
            holder,
            room_id!("!room:localhost"),
            no_deadline(),
            |client| {
                let first_client = clients.fetch_add(1, Ordering::Relaxed) == 0;
                let started = started.clone();
                async move {
                    if let Some(started) = started.filter(|_| first_client) {
                        started.wait();
                    }
                    whoami(&client).await?;
                    client
                        .encryption()
                        .wait_for_e2ee_initialization_tasks()
                        .await;
                    for _ in 0..refreshes {
                        client
                            .refresh_access_token()
                            .await
                            .map_err(|error| error.to_string())?;
                        whoami(&client).await?;
                    }
                    Ok(())
                }
            },
        )
        .await;
        (result, clients.load(Ordering::Relaxed))
    })
}

fn create_store(dir: &Path) {
    let created = ensure_data_path_at(dir);
    assert!(created.is_ok(), "{created:?}");
}

/// A session whose access token expired, with `R1` as its refresh token.
async fn expired_session(name: &str) -> (Arc<Mutex<AuthServer>>, PathBuf) {
    let server = Arc::new(Mutex::new(AuthServer::with_expired_access_token(
        "A1", "R1",
    )));
    let base = serve(server.clone()).await;
    let dir = scratch_dir(name);
    store(
        &dir,
        &oauth_session(&format!("{base}/"), tokens("A1", "R1"), None),
    );
    create_store(&dir);
    (server, dir)
}

/// Plays the race of the issue: the main app is suspended with the response
/// to its refresh on the way, the extension refreshes the same token and then
/// `further_refreshes` times more, and the main app resumes and stores
/// `issued(1)`, which the extension's refresh revoked.
async fn race_main_app_against_push(
    server: &Mutex<AuthServer>,
    dir: &Path,
    further_refreshes: usize,
) {
    let (main_app_refreshed, resume_main_app) = hold_refresh(server, "R1");
    let main_app = main_app_refreshing(dir.to_path_buf());
    signalled(main_app_refreshed).await;

    let (pushed, clients) = finished(push_arriving(
        dir.to_path_buf(),
        "push",
        further_refreshes,
        None,
    ))
    .await;
    assert_eq!(pushed, Ok(()));
    assert_eq!(clients, 1);

    let _ = resume_main_app.send(());
    finished(main_app).await;
}

#[tokio::test]
async fn revoked_tokens_stored_after_several_refreshes_keep_the_newest_as_fallback() {
    let (server, dir) = expired_session("several-refreshes").await;

    race_main_app_against_push(&server, &dir, 3).await;
    let after_resuming = stored_tokens(&dir);
    let newest = live_tokens(&server);
    let (pushed, clients) = finished(push_arriving(dir.clone(), "push", 0, None)).await;
    let after_next_push = stored_tokens(&dir);
    let session_file_left = dir.join(SESSION_FILE).exists();
    let _ = std::fs::remove_dir_all(&dir);

    assert!(refreshes_issued(&server) >= 5);
    assert_eq!(after_resuming, (Some(issued(1)), Some(newest.clone())));
    assert_eq!(pushed, Ok(()));
    assert_eq!(clients, 2);
    assert_eq!(after_next_push, (Some(newest.clone()), None));
    assert_eq!(live_tokens(&server), newest);
    assert!(session_file_left);
    assert_eq!(rejected_tokens(&server), ["issued-refresh-1"]);
    assert_only_the_race_replayed_a_refresh_token(&server);
}

/// Whichever of two refresh responses lands first, the file must end up
/// holding the valid tokens as current or fallback, and a push must work.
async fn refresh_responses_landing_in_order(name: &str, main_app_first: bool) {
    let (server, dir) = expired_session(name).await;
    let (main_app_refreshed, resume_main_app) = hold_refresh(&server, "R1");
    let main_app = main_app_refreshing(dir.clone());
    signalled(main_app_refreshed).await;
    let (pushed, _) = finished(push_arriving(dir.clone(), "push", 0, None)).await;
    assert_eq!(pushed, Ok(()));

    let refresh_token = live_tokens(&server).refresh_token.unwrap_or_default();
    let (push_refreshed, resume_push) = hold_refresh(&server, &refresh_token);
    let push = push_arriving(dir.clone(), "push", 1, None);
    signalled(push_refreshed).await;
    if main_app_first {
        let _ = resume_main_app.send(());
        finished(main_app).await;
        let _ = resume_push.send(());
        let (pushed, _) = finished(push).await;
        assert_eq!(pushed, Ok(()));
    } else {
        let _ = resume_push.send(());
        let (pushed, _) = finished(push).await;
        assert_eq!(pushed, Ok(()));
        let _ = resume_main_app.send(());
        finished(main_app).await;
    }
    let after_both = stored_tokens(&dir);
    let live = live_tokens(&server);
    let (pushed, _) = finished(push_arriving(dir.clone(), "push", 0, None)).await;
    let _ = std::fs::remove_dir_all(&dir);

    let expected = if main_app_first {
        (Some(live.clone()), Some(issued(1)))
    } else {
        (Some(issued(1)), Some(live.clone()))
    };
    assert!(refreshes_issued(&server) >= 3);
    assert_eq!(after_both, expected);
    assert_eq!(pushed, Ok(()));
    assert_eq!(live_tokens(&server), live);
    assert_only_the_race_replayed_a_refresh_token(&server);
}

#[tokio::test]
async fn the_main_app_committing_first_leaves_the_pushes_tokens_current() {
    refresh_responses_landing_in_order("main-app-commits-first", true).await;
}

#[tokio::test]
async fn the_push_committing_first_leaves_its_tokens_as_the_fallback() {
    refresh_responses_landing_in_order("push-commits-first", false).await;
}

/// A FIFO in place of the session file stops the save callback in the middle
/// of its read until the test feeds it, which shows the lock is already held
/// there without having to guess when the callback gets that far.
#[cfg(unix)]
#[tokio::test]
async fn a_save_reads_the_tokens_it_replaces_under_the_session_file_lock() {
    use std::io::Write;

    let (server, dir) = expired_session("save-under-lock").await;
    let (main_app_refreshed, resume_main_app) = hold_refresh(&server, "R1");
    let main_app = main_app_refreshing(dir.clone());
    signalled(main_app_refreshed).await;

    let session_file = dir.join(SESSION_FILE);
    let contents = match std::fs::read(&session_file) {
        Ok(contents) => contents,
        Err(error) => panic!("reading the session file failed: {error}"),
    };
    let removed = std::fs::remove_file(&session_file);
    assert!(removed.is_ok(), "{removed:?}");
    let fifo_created = std::process::Command::new("mkfifo")
        .arg(&session_file)
        .status();
    assert!(
        fifo_created.as_ref().is_ok_and(|status| status.success()),
        "{fifo_created:?}"
    );
    let _ = resume_main_app.send(());

    let lock_file = dir.join(SESSION_LOCK_FILE);
    let probe = tokio::task::spawn_blocking(move || {
        let mut fifo = std::fs::File::options()
            .write(true)
            .open(session_file)
            .ok()?;
        let lock = std::fs::File::options().write(true).open(lock_file).ok()?;
        let lock_taken = matches!(lock.try_lock(), Err(TryLockError::WouldBlock));
        fifo.write_all(&contents).ok()?;
        Some(lock_taken)
    })
    .await;
    finished(main_app).await;
    let after = stored_tokens(&dir);
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(probe.ok().flatten(), Some(true));
    assert_eq!(after, (Some(issued(1)), Some(tokens("A1", "R1"))));
}

#[tokio::test]
async fn pushes_rejected_at_once_share_the_fallback() {
    let (server, dir) = expired_session("concurrent-pushes").await;
    race_main_app_against_push(&server, &dir, 0).await;
    let fallback = live_tokens(&server);

    let started = Arc::new(Barrier::new(2));
    let first = push_arriving(dir.clone(), "push-1", 0, Some(started.clone()));
    let second = push_arriving(dir.clone(), "push-2", 0, Some(started));
    let (first, _) = finished(first).await;
    let (second, _) = finished(second).await;
    let after = stored_tokens(&dir);
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(first, Ok(()));
    assert_eq!(second, Ok(()));
    assert_eq!(after, (Some(fallback.clone()), None));
    assert_eq!(live_tokens(&server), fallback);
    assert_only_the_race_replayed_a_refresh_token(&server);
}

#[tokio::test]
async fn a_push_leaves_a_revoked_session_to_the_main_app() {
    let server = Arc::new(Mutex::new(AuthServer::default()));
    let base = serve(server.clone()).await;
    let dir = scratch_dir("push-revoked");
    store(
        &dir,
        &oauth_session(
            &format!("{base}/"),
            tokens("A2", "R2"),
            Some(tokens("A1", "R1")),
        ),
    );
    create_store(&dir);

    let (first, first_clients) = finished(push_arriving(dir.clone(), "push", 0, None)).await;
    let (second, second_clients) = finished(push_arriving(dir.clone(), "push", 0, None)).await;
    let after = stored_tokens(&dir);
    let store_left = dir.join("data").is_dir();
    let _ = std::fs::remove_dir_all(&dir);

    assert!(first.is_err() && second.is_err(), "{first:?} {second:?}");
    assert_eq!((first_clients, second_clients), (2, 1));
    assert_eq!(after, (Some(tokens("A1", "R1")), None));
    assert!(store_left);
    assert_eq!(rejected_tokens(&server), ["R2", "R1"]);
}

/// Restores the session stored under `dir` as the app does on launch and
/// follows every rejection to its end, so that the app ends up either with a
/// session the server answers or logged out. Going through
/// [`end_rejected_session_at`] after the session's own listener is harmless,
/// and means there is nothing to wait for.
async fn run_stored_session(dir: &Path) {
    {
        let _switch = SESSION_SWITCH.lock().await;
        let restored = restore_stored_session_at(dir.to_path_buf()).await;
        assert!(restored.is_ok(), "{restored:?}");
    }
    loop {
        let client = {
            let _switch = SESSION_SWITCH.lock().await;
            registry::current().client().cloned()
        };
        let Some(client) = client else {
            return;
        };
        if client.whoami().await.is_ok() {
            return;
        }
        end_rejected_session_at(dir.to_path_buf(), client).await;
    }
}

async fn current_session_tokens() -> Option<SessionTokens> {
    registry::current().client()?.session_tokens()
}

#[tokio::test]
async fn the_main_app_goes_on_with_the_tokens_its_stale_save_replaced() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (server, dir) = expired_session("stale-tokens-stored").await;
    race_main_app_against_push(&server, &dir, 1).await;

    run_stored_session(&dir).await;
    let current = current_session_tokens().await;
    let session_file_left = dir.join(SESSION_FILE).exists();
    teardown_local_session_at(dir.clone()).await;
    let _ = std::fs::remove_dir_all(&dir);

    assert!(refreshes_issued(&server) >= 3);
    assert_eq!(current, Some(live_tokens(&server)));
    assert!(session_file_left);
    assert_eq!(rejected_tokens(&server), ["issued-refresh-1"]);
    assert_only_the_race_replayed_a_refresh_token(&server);
}

#[tokio::test]
async fn the_main_app_adopts_tokens_a_push_recovered() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let (server, dir) = expired_session("push-recovered").await;
    race_main_app_against_push(&server, &dir, 0).await;
    let (pushed, _) = finished(push_arriving(dir.clone(), "push", 1, None)).await;
    assert_eq!(pushed, Ok(()));

    run_stored_session(&dir).await;
    let current = current_session_tokens().await;
    teardown_local_session_at(dir.clone()).await;
    let _ = std::fs::remove_dir_all(&dir);

    assert!(refreshes_issued(&server) >= 3);
    assert_eq!(current, Some(live_tokens(&server)));
    assert_only_the_race_replayed_a_refresh_token(&server);
}

#[tokio::test]
async fn a_revoked_session_still_ends_after_trying_the_replaced_tokens() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = Arc::new(Mutex::new(AuthServer::default()));
    let base = serve(server.clone()).await;
    let dir = scratch_dir("revoked-with-replaced-tokens");
    store(
        &dir,
        &oauth_session(
            &format!("{base}/"),
            tokens("A2", "R2"),
            Some(tokens("A1", "R1")),
        ),
    );

    run_stored_session(&dir).await;
    let still_running = registry::current().client().is_some();
    let session_file_left = dir.join(SESSION_FILE).exists();
    teardown_local_session_at(dir.clone()).await;
    let _ = std::fs::remove_dir_all(&dir);

    assert!(!still_running);
    assert!(!session_file_left);
    assert_eq!(rejected_tokens(&server), ["R2", "R1"]);
}

#[cfg(unix)]
#[tokio::test]
async fn a_failed_fallback_write_leaves_the_session_on_disk() {
    use std::os::unix::fs::PermissionsExt;

    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = Arc::new(Mutex::new(AuthServer::with_valid_tokens("A3", "R3")));
    let base = serve(server.clone()).await;
    let dir = scratch_dir("failed-fallback-write");
    let stale = tokens("A2", "R2");
    let fresh = tokens("A3", "R3");
    store(
        &dir,
        &oauth_session(&format!("{base}/"), stale.clone(), Some(fresh.clone())),
    );
    create_store(&dir);
    drop(lock_session_file_at(&dir));
    let read_only = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o555));
    assert!(read_only.is_ok(), "{read_only:?}");
    {
        let _switch = SESSION_SWITCH.lock().await;
        let restored = restore_stored_session_at(dir.clone()).await;
        assert!(restored.is_ok(), "{restored:?}");
    }
    let Some(client) = registry::current().client().cloned() else {
        panic!("the session did not start");
    };

    end_rejected_session_at(dir.clone(), client).await;
    let still_running = registry::current().client().is_some();
    let after = stored_tokens(&dir);
    let store_left = dir.join("data").is_dir();
    let writable = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755));
    teardown_local_session_at(dir.clone()).await;
    let _ = std::fs::remove_dir_all(&dir);

    assert!(writable.is_ok(), "{writable:?}");
    assert!(still_running);
    assert_eq!(after, (Some(stale), Some(fresh)));
    assert!(store_left);
}

fn account_in(app: &Path, name: &str) -> PathBuf {
    layout::accounts_dir(app).join(name)
}

#[test]
fn a_migrated_session_keeps_the_tokens_it_replaced() {
    let app = scratch_dir("migrated-replaced-tokens");
    let stale = tokens("A2", "R2");
    let fresh = tokens("A3", "R3");
    store(
        &app,
        &oauth_session("http://127.0.0.1:1", stale.clone(), Some(fresh.clone())),
    );
    create_store(&app);
    drop(lock_session_file_at(&app));

    let migrated = legacy_layout::migrate(&app);
    let account = layout::main_account_dir(&app);
    let after_migrating = stored_tokens(account.path());
    let adopted = adopt_other_stored_tokens_at(account.path(), &stale);
    let after_adopting = stored_tokens(account.path());
    let old_lock_left = app.join(SESSION_LOCK_FILE).exists();
    let old_session_left = app.join(SESSION_FILE).exists();
    let _ = std::fs::remove_dir_all(&app);

    assert!(migrated.is_ok(), "{migrated:?}");
    assert_eq!(after_migrating, (Some(stale), Some(fresh.clone())));
    assert_eq!(adopted, TokenAdoption::Adopted);
    assert_eq!(after_adopting, (Some(fresh), None));
    assert!(!old_lock_left && !old_session_left);
}

#[test]
fn each_account_has_a_session_lock_of_its_own() {
    let app = scratch_dir("session-lock-per-account");
    let first = account_in(&app, "a");
    let second = account_in(&app, "b");

    let held = lock_session_file_at(&first);
    let other_account = lock_session_file_at(&second).map(|lock| lock.try_lock());
    let same_account = std::fs::File::options()
        .write(true)
        .open(first.join(SESSION_LOCK_FILE))
        .map(|lock| lock.try_lock());
    let _ = std::fs::remove_dir_all(&app);

    assert!(held.is_ok(), "{held:?}");
    assert!(matches!(other_account, Ok(Ok(()))), "{other_account:?}");
    assert!(matches!(same_account, Ok(Err(TryLockError::WouldBlock))));
}

#[test]
fn rejected_tokens_adopt_nothing_from_another_accounts_directory() {
    let app = scratch_dir("adopt-other-account");
    let first = account_in(&app, "a");
    let second = account_in(&app, "b");
    let theirs = tokens("A9", "R9");
    let overwritten = tokens("A8", "R8");
    let ours = tokens("A2", "R2");
    store(
        &first,
        &oauth_session(
            "http://127.0.0.1:1",
            theirs.clone(),
            Some(overwritten.clone()),
        ),
    );
    store(
        &second,
        &oauth_session("http://127.0.0.1:1", ours.clone(), None),
    );

    let adopted = adopt_other_stored_tokens_at(&second, &ours);
    let after = stored_tokens(&first);
    let _ = std::fs::remove_dir_all(&app);

    assert_eq!(adopted, TokenAdoption::NoOtherTokens);
    assert_eq!(after, (Some(theirs), Some(overwritten)));
}

#[tokio::test]
async fn a_new_login_gets_a_new_directory_without_the_old_sessions_tokens() {
    let app = scratch_dir("login-after-logout");
    let old = account_in(&app, "old");
    store(
        &old,
        &oauth_session(
            "http://127.0.0.1:1",
            tokens("A2", "R2"),
            Some(tokens("A1", "R1")),
        ),
    );
    create_store(&old);
    drop(lock_session_file_at(&old));

    remove_stored_session_at(old.clone()).await;
    let old_left = old.exists();
    let new = layout::main_account_dir(&app);
    let client = match main_app_client_builder(&new.store())
        .homeserver_url("http://127.0.0.1:1")
        .build()
        .await
    {
        Ok(client) => client,
        Err(error) => panic!("building the client failed: {error:?}"),
    };
    let restored = client
        .restore_session(MatrixSession {
            meta: SessionMeta {
                user_id: owned_user_id!("@me:localhost"),
                device_id: owned_device_id!("DEVICE"),
            },
            tokens: tokens("A3", "R3"),
        })
        .await;
    assert!(restored.is_ok(), "{restored:?}");
    let persisted = persist_client_session_at(new.path(), &client);
    let after_login = stored_tokens(new.path());
    let _ = std::fs::remove_dir_all(&app);

    assert!(!old_left);
    assert_ne!(new, AccountDir::at(old));
    assert!(persisted.is_ok(), "{persisted:?}");
    assert_eq!(after_login, (Some(tokens("A3", "R3")), None));
}

#[tokio::test]
async fn removing_an_account_waits_for_a_process_holding_the_layout() {
    let app = scratch_dir("removal-waits");
    let account = account_in(&app, "a");
    store(
        &account,
        &oauth_session("http://127.0.0.1:1", tokens("A2", "R2"), None),
    );
    let held = layout::hold_layout(&app);
    assert!(held.is_ok(), "{held:?}");

    let removal = tokio::spawn(remove_stored_session_at(account.clone()));
    // The holder goes on to the session lock: the removal, waiting for the
    // layout, must not be holding that one.
    let session_lock = lock_session_file_at(&account);
    let session_kept = account.join(SESSION_FILE).exists();
    drop(session_lock);
    drop(held);
    let removed = removal.await;
    let account_left = account.exists();
    let _ = std::fs::remove_dir_all(&app);

    assert!(session_kept);
    assert!(removed.is_ok(), "{removed:?}");
    assert!(!account_left);
}

#[tokio::test]
async fn a_push_recovers_in_the_account_it_resolved_to_under_the_layout() {
    let server = Arc::new(Mutex::new(AuthServer::with_valid_tokens("A1", "R1")));
    let base = serve(server.clone()).await;
    let app = scratch_dir("push-in-account");
    let other = account_in(&app, "a");
    let resolved = account_in(&app, "b");
    let others_tokens = (Some(tokens("A9", "R9")), Some(tokens("A8", "R8")));
    store(
        &other,
        &oauth_session(
            &format!("{base}/"),
            tokens("A9", "R9"),
            Some(tokens("A8", "R8")),
        ),
    );
    store(
        &resolved,
        &oauth_session(
            &format!("{base}/"),
            tokens("A2", "R2"),
            Some(tokens("A1", "R1")),
        ),
    );
    create_store(&resolved);
    let held = layout::hold_layout(&app);
    assert!(held.is_ok(), "{held:?}");

    let (pushed, clients) = finished(push_arriving(resolved.clone(), "push", 0, None)).await;
    let after = stored_tokens(&resolved);
    let others_after = stored_tokens(&other);
    let _ = std::fs::remove_dir_all(&app);

    assert_eq!(pushed, Ok(()));
    assert_eq!(clients, 2);
    assert_eq!(after, (Some(tokens("A1", "R1")), None));
    assert_eq!(others_after, others_tokens);
}

#[tokio::test]
async fn a_standalone_client_gives_up_at_the_deadline() {
    let (_server, dir) = expired_session("standalone-deadline").await;

    let finished_work = with_standalone_client(
        &dir,
        "push",
        room_id!("!room:localhost"),
        Instant::now(),
        |_| std::future::pending::<Result<(), String>>(),
    )
    .await;
    let _ = std::fs::remove_dir_all(&dir);

    assert!(finished_work.is_err());
}

#[tokio::test]
async fn a_revoked_session_ends_by_removing_only_its_own_account_directory() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = Arc::new(Mutex::new(AuthServer::with_valid_tokens("A9", "R9")));
    let base = serve(server.clone()).await;
    let app = scratch_dir("revoked-in-account");
    let other = account_in(&app, "a");
    let ending = account_in(&app, "b");
    store(
        &other,
        &oauth_session(&format!("{base}/"), tokens("A9", "R9"), None),
    );
    store(
        &ending,
        &oauth_session(
            &format!("{base}/"),
            tokens("A2", "R2"),
            Some(tokens("A1", "R1")),
        ),
    );

    run_stored_session(&ending).await;
    let running = current_session_tokens().await;
    let ending_left = ending.exists();
    let others_after = stored_tokens(&other);
    teardown_local_session_at(other.clone()).await;
    let _ = std::fs::remove_dir_all(&app);

    assert_eq!(
        running,
        Some(tokens("A9", "R9")),
        "the other account runs on"
    );
    assert!(!ending_left);
    assert_eq!(others_after, (Some(tokens("A9", "R9")), None));
    assert_eq!(rejected_tokens(&server), ["R2", "R1"]);
}
