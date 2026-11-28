//! The main app and the notification processes refresh the same session. A
//! process suspended mid-refresh loses its lease, and the flight of the
//! refresh is what still keeps others from spending the same token. Files
//! from before flights can hold tokens the server has since revoked, over
//! tokens that work: the session must then go on with the ones overwritten.
//!
//! The suspended main app holds a [`LapsedLock`]: that stands in for its lease
//! lapsing. Everyone else holds the real lock.

use super::{
    Acquiring, ActiveSession, HeldRefreshLock, RefreshLease, RefreshLock, SessionEvent,
    land_refreshes_before_quitting, observe_refreshes_in_air,
};
use crate::{
    error::{NetError, RefreshError, RefreshRejection},
    file_lock::FileRefreshLock,
    retry::{Retry, SendOptions},
    session::{
        FlightStart, SESSION_FILE, SessionMeta, SessionStore, SessionTokens, StoredAuthSession,
        StoredSession, TokenExpiry, UserSession,
    },
    tasks::AccountTasks,
    testing::{HeldAnswers, Requests, Route, ScratchDir, scratch_dir, scripted_server},
    transport::Net,
};
use ruma::{api::client::account::whoami, owned_device_id, owned_user_id};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    fs::TryLockError,
    path::Path,
    sync::{
        Arc, Mutex, MutexGuard, OnceLock,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, SystemTime},
};
use tokio::{
    sync::{broadcast, watch},
    task::JoinHandle,
};

#[derive(Debug)]
struct LapsedLock;

struct LapsedLease;

impl HeldRefreshLock for LapsedLease {
    fn is_lost(&self) -> bool {
        false
    }
}

impl RefreshLock for LapsedLock {
    fn acquire(&self) -> Acquiring<'_> {
        Box::pin(async { Ok(Box::new(LapsedLease) as RefreshLease) })
    }
}

fn tokens(access: &str, refresh: &str) -> SessionTokens {
    SessionTokens {
        access_token: access.to_owned(),
        refresh_token: Some(refresh.to_owned()),
        access_token_expiry: None,
    }
}

fn issued(number: u32) -> SessionTokens {
    tokens(
        &format!("issued-access-{number}"),
        &format!("issued-refresh-{number}"),
    )
}

fn user_session(tokens: SessionTokens) -> UserSession {
    UserSession {
        meta: SessionMeta {
            user_id: owned_user_id!("@me:localhost"),
            device_id: owned_device_id!("DEVICE"),
        },
        tokens,
    }
}

fn oauth_session(
    homeserver_url: &str,
    current: SessionTokens,
    replaced_tokens: Option<SessionTokens>,
) -> StoredSession {
    StoredSession {
        homeserver_url: homeserver_url.to_owned(),
        session: StoredAuthSession::OAuth {
            client_id: "client".to_owned(),
            user_session: user_session(current),
        },
        replaced_tokens,
        refresh_in_flight: None,
    }
}

fn store(dir: &Path, stored: &StoredSession) {
    let written = SessionStore::at(dir).write(stored);
    assert!(written.is_ok(), "{written:?}");
}

/// The lifetime the server gives is left out: it starts with each answer.
fn without_expiry(tokens: SessionTokens) -> SessionTokens {
    SessionTokens {
        access_token_expiry: None,
        ..tokens
    }
}

fn stored_tokens(dir: &Path) -> (Option<SessionTokens>, Option<SessionTokens>) {
    match SessionStore::at(dir).read() {
        Some(stored) => (
            Some(without_expiry(stored.session.tokens().clone())),
            stored.replaced_tokens.map(without_expiry),
        ),
        None => (None, None),
    }
}

struct RefreshToken {
    access: String,
    next: Option<String>,
}

/// Rotates refresh tokens like Matrix Authentication Service: a token can be
/// redeemed again until the tokens of its first redemption were used, which
/// revokes those. That grace is what makes the race possible: both processes
/// succeed, and the one whose answer came first holds revoked tokens. With
/// `without_grace` it rotates like continuwuity instead, which turns down a
/// token the moment it was redeemed once.
#[derive(Default)]
struct AuthServer {
    without_grace: bool,
    active_access: HashSet<String>,
    used_access: HashSet<String>,
    refresh_tokens: HashMap<String, RefreshToken>,
    issued: u32,
    redemptions: HashMap<String, u32>,
    rejected: Vec<String>,
    refused_access: Vec<String>,
    held: HashMap<String, HeldAnswers>,
    held_whoami: Option<HeldAnswers>,
    held_metadata: Option<HeldAnswers>,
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
        if previous_result.is_some() && self.without_grace {
            return None;
        }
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

    fn answer(&mut self, base: &str, line: &str, bearer: Option<&str>, body: &[u8]) -> Route {
        let path = line
            .split_whitespace()
            .nth(1)
            .and_then(|target| target.split('?').next())
            .unwrap_or_default();
        if path.ends_with("/versions") {
            return Route::ok(json!({ "versions": ["v1.11", "v1.15"] }));
        }
        if path.ends_with("auth_metadata") {
            let route = Route::ok(metadata(base));
            return match self.held_metadata.take() {
                Some(held) => route.held_by(&held),
                None => route,
            };
        }
        if path == "/oauth2/token" {
            return self.answer_refresh(body);
        }
        let Some(access) = bearer.filter(|token| self.active_access.contains(*token)) else {
            self.refused_access
                .push(bearer.unwrap_or_default().to_owned());
            let rejected = Route::with_status(
                "401 Unauthorized",
                json!({
                    "errcode": "M_UNKNOWN_TOKEN",
                    "error": "Token is not active",
                    "soft_logout": false,
                }),
            );
            return match self.held_whoami.take() {
                Some(held) if path.ends_with("/account/whoami") => rejected.held_by(&held),
                _ => rejected,
            };
        };
        self.used_access.insert(access.to_owned());
        if path.ends_with("/account/whoami") {
            return Route::ok(json!({ "user_id": "@me:localhost", "device_id": "DEVICE" }));
        }
        Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_UNRECOGNIZED", "error": "unsupported" }),
        )
    }

    fn answer_refresh(&mut self, body: &[u8]) -> Route {
        let body = String::from_utf8_lossy(body);
        let presented = body
            .split('&')
            .find_map(|pair| pair.strip_prefix("refresh_token="))
            .unwrap_or_default();
        let held = self.held.remove(presented);
        let route = match self.rotate(presented) {
            Some(rotated) => Route::ok(json!({
                "access_token": rotated.access_token,
                "token_type": "Bearer",
                "expires_in": 300,
                "refresh_token": rotated.refresh_token,
            })),
            None => {
                self.rejected.push(presented.to_owned());
                Route::with_status("400 Bad Request", json!({ "error": "invalid_grant" }))
            }
        };
        match held {
            Some(held) => route.held_by(&held),
            None => route,
        }
    }
}

fn metadata(base: &str) -> Value {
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
    })
}

fn locked(server: &Mutex<AuthServer>) -> MutexGuard<'_, AuthServer> {
    server
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

async fn serve(server: Arc<Mutex<AuthServer>>) -> String {
    let base: Arc<OnceLock<String>> = Arc::default();
    let own_base = base.clone();
    let (url, _) = scripted_server(move |line, bearer, body| {
        let base = own_base.get().map_or("", String::as_str);
        locked(&server).answer(base, line, bearer, body)
    })
    .await;
    let _ = base.set(url.clone());
    url
}

/// Keeps the response to the next refresh with `refresh_token` back.
fn hold_refresh(server: &Mutex<AuthServer>, refresh_token: &str) -> HeldAnswers {
    let held = HeldAnswers::default();
    locked(server)
        .held
        .insert(refresh_token.to_owned(), held.clone());
    held
}

fn rejected_tokens(server: &Mutex<AuthServer>) -> Vec<String> {
    // Requests running at once may each try the same refresh token.
    let mut rejected = locked(server).rejected.clone();
    rejected.dedup();
    rejected
}

/// The only tokens the server accepts right now: those of its latest refresh.
fn live_tokens(server: &Mutex<AuthServer>) -> SessionTokens {
    let server = locked(server);
    let live = issued(server.issued);
    assert_eq!(
        server.active_access,
        HashSet::from([live.access_token.clone()])
    );
    live
}

#[cfg(unix)]
fn refused_access_tokens(server: &Mutex<AuthServer>) -> Vec<String> {
    locked(server).refused_access.clone()
}

fn refreshes_issued(server: &Mutex<AuthServer>) -> u32 {
    locked(server).issued
}

/// The process of [`stale_save_over_a_push`] and the push both redeemed `R1`.
/// Any other token redeemed twice, or any token turned down other than the
/// revoked `issued(1)`, would be a refresh gone wrong.
fn assert_only_the_race_replayed_a_refresh_token(server: &Mutex<AuthServer>) {
    let replayed: Vec<String> = locked(server)
        .redemptions
        .iter()
        .filter(|(_, redemptions)| **redemptions > 1)
        .map(|(token, _)| token.clone())
        .collect();
    assert_eq!(replayed, ["R1"]);
    let rejected = rejected_tokens(server);
    assert!(
        rejected.iter().all(|token| token == "issued-refresh-1"),
        "{rejected:?}"
    );
}

fn restored(dir: &Path, lock: Option<Arc<dyn RefreshLock>>) -> Net {
    restored_in(dir, lock, AccountTasks::new())
}

fn restored_in(dir: &Path, lock: Option<Arc<dyn RefreshLock>>, tasks: AccountTasks) -> Net {
    let store = SessionStore::at(dir);
    let Some(stored) = store.read() else {
        panic!("no stored session");
    };
    let lock = lock.unwrap_or_else(|| Arc::new(FileRefreshLock::at(dir)));
    match Net::restore(stored, store, lock, tasks) {
        Ok(net) => net,
        Err(error) => panic!("{error}"),
    }
}

fn main_app(dir: &Path) -> Net {
    restored(dir, None)
}

fn suspended_main_app(dir: &Path) -> Net {
    restored(dir, Some(Arc::new(LapsedLock)))
}

fn push(dir: &Path) -> Net {
    restored(dir, None)
}

async fn whoami(net: &Net) -> Result<(), NetError> {
    net.send(whoami::v3::Request::new()).await.map(|_| ())
}

/// A push fetching its event, and refreshing `further_refreshes` more times
/// after that, as a later push would.
async fn push_arriving(dir: &Path, further_refreshes: usize) -> Result<(), NetError> {
    let net = push(dir);
    whoami(&net).await?;
    for _ in 0..further_refreshes {
        net.refresh_access_token().await?;
    }
    Ok(())
}

async fn expired_session(name: &str) -> (Arc<Mutex<AuthServer>>, ScratchDir) {
    let server = Arc::new(Mutex::new(AuthServer::with_expired_access_token(
        "A1", "R1",
    )));
    let base = serve(server.clone()).await;
    let dir = scratch_dir(name);
    store(
        &dir,
        &oauth_session(&format!("{base}/"), tokens("A1", "R1"), None),
    );
    (server, dir)
}

/// The flight went on record, and it is the answer's write that fails. The
/// directory stays read-only.
#[cfg(unix)]
async fn answer_cannot_be_stored(
    server: &Mutex<AuthServer>,
    dir: &Path,
    net: &Net,
) -> Result<(), NetError> {
    let held = hold_refresh(server, "R1");
    let requesting = net.clone();
    let answered = tokio::spawn(async move { whoami(&requesting).await });
    held.until_arrived().await;
    set_read_only(dir, true);
    held.release();
    match answered.await {
        Ok(answered) => answered,
        Err(error) => panic!("{error}"),
    }
}

fn refreshing(net: &Net) -> JoinHandle<Result<(), NetError>> {
    let net = net.clone();
    tokio::spawn(async move { net.refresh_access_token().await })
}

async fn finished(work: JoinHandle<Result<(), NetError>>) {
    match work.await {
        Ok(Ok(())) => {}
        other => panic!("{other:?}"),
    }
}

/// Leaves the returned main app holding revoked tokens, which a build from
/// before flights stored over the valid ones of the push.
async fn stale_save_over_a_push(
    server: &Mutex<AuthServer>,
    dir: &Path,
    further_refreshes: usize,
) -> Net {
    let answer = locked(server).rotate("R1");
    let Some(answer) = answer else {
        panic!("the server turned down the first refresh");
    };
    let pushed = push_arriving(dir, further_refreshes).await;
    assert!(pushed.is_ok(), "{pushed:?}");

    let store = SessionStore::at(dir);
    let Some(stored) = store.read() else {
        panic!("no stored session");
    };
    let mut session = stored.session;
    session.set_tokens(answer);
    let saved = store.save(&stored.homeserver_url, session);
    assert!(saved.is_ok(), "{saved:?}");
    suspended_main_app(dir)
}

#[tokio::test]
async fn revoked_tokens_stored_after_several_refreshes_keep_the_newest_as_fallback() {
    let (server, dir) = expired_session("several-refreshes").await;

    stale_save_over_a_push(&server, &dir, 3).await;
    let after_resuming = stored_tokens(&dir);
    let newest = live_tokens(&server);
    let pushed = push_arriving(&dir, 0).await;
    let after_next_push = stored_tokens(&dir);

    assert!(refreshes_issued(&server) >= 5);
    assert_eq!(after_resuming, (Some(issued(1)), Some(newest.clone())));
    assert!(pushed.is_ok(), "{pushed:?}");
    assert_eq!(after_next_push, (Some(newest.clone()), None));
    assert_eq!(live_tokens(&server), newest);
    assert!(dir.join(SESSION_FILE).exists());
    assert_eq!(rejected_tokens(&server), ["issued-refresh-1"]);
    assert_only_the_race_replayed_a_refresh_token(&server);
}

/// The lease of the suspended main app lapsed, so nothing but the flight
/// stands between the push and the token under way. Its answer may still come,
/// and the request itself may not even have left yet.
#[tokio::test]
async fn nobody_spends_a_token_while_its_flight_is_under_way() {
    let (server, dir) = expired_session("flight-under-way").await;
    let held = hold_refresh(&server, "R1");
    let main_app = suspended_main_app(&dir);
    let refresh = refreshing(&main_app);
    held.until_arrived().await;

    let late_push = push(&dir);
    let push_refresh = refreshing(&late_push);
    let on_record = SessionStore::at(dir.to_path_buf())
        .read()
        .map(|s| s.refresh_in_flight);
    assert!(matches!(on_record, Some(Some(_))), "{on_record:?}");
    tokio::task::yield_now().await;
    held.release();
    finished(refresh).await;
    finished(push_refresh).await;

    assert_eq!(refreshes_issued(&server), 1);
    assert_eq!(late_push.tokens().map(without_expiry), Some(issued(1)));
    let stored = SessionStore::at(dir.to_path_buf()).read();
    assert_eq!(stored.and_then(|s| s.refresh_in_flight), None);
}

async fn last_access_token(net: &Net) -> String {
    let token = net
        .with_last_session(async |session| session.tokens().access_token.clone())
        .await;
    match token {
        Ok(token) => token,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test]
async fn the_last_session_comes_after_a_refresh_of_this_process() {
    let (server, dir) = expired_session("last-session-own-refresh").await;
    let held = hold_refresh(&server, "R1");
    let net = main_app(&dir);
    let refresh = refreshing(&net);
    held.until_arrived().await;

    net.close_to_requests();
    let leaving = net.clone();
    let last = tokio::spawn(async move { last_access_token(&leaving).await });
    tokio::task::yield_now().await;
    held.release();

    finished(refresh).await;
    assert_eq!(last.await.ok(), Some(issued(1).access_token));
}

/// Lets a refresh get as far as the lock and no further until opened.
#[derive(Debug)]
struct ClosedLock {
    file: FileRefreshLock,
    reached: watch::Sender<bool>,
    open: watch::Sender<bool>,
}

impl RefreshLock for ClosedLock {
    fn acquire(&self) -> Acquiring<'_> {
        Box::pin(async move {
            self.reached.send_replace(true);
            let mut open = self.open.subscribe();
            // The sender is `self`.
            let _ = open.wait_for(|open| *open).await;
            self.file.acquire().await
        })
    }
}

/// Ahead of the flight lock, such a refresh would come after the revocation
/// and start a session nobody ends.
#[tokio::test]
async fn the_last_session_comes_after_a_refresh_still_waiting_for_its_lock() {
    let (_server, dir) = expired_session("last-session-waiting-refresh").await;
    let lock = Arc::new(ClosedLock {
        file: FileRefreshLock::at(&dir),
        reached: watch::Sender::new(false),
        open: watch::Sender::new(false),
    });
    let net = restored(&dir, Some(lock.clone()));
    let refresh = refreshing(&net);
    let mut reached = lock.reached.subscribe();
    assert!(reached.wait_for(|reached| *reached).await.is_ok());

    net.close_to_requests();
    let leaving = net.clone();
    let mut last = tokio::spawn(async move { last_access_token(&leaving).await });
    // Only what must not happen can use this up, which no wait can prove.
    let early = tokio::time::timeout(Duration::from_millis(50), &mut last).await;
    assert!(early.is_err(), "{early:?}");
    lock.open.send_replace(true);

    finished(refresh).await;
    assert_eq!(last.await.ok(), Some(issued(1).access_token));
}

#[tokio::test]
async fn the_last_session_comes_after_a_refresh_of_another_process() {
    let (server, dir) = expired_session("last-session-other-refresh").await;
    let held = hold_refresh(&server, "R1");
    let other_process = push(&dir);
    let refresh = refreshing(&other_process);
    held.until_arrived().await;

    let net = main_app(&dir);
    net.close_to_requests();
    let leaving = net.clone();
    let last = tokio::spawn(async move { last_access_token(&leaving).await });
    tokio::task::yield_now().await;
    held.release();

    finished(refresh).await;
    assert_eq!(last.await.ok(), Some(issued(1).access_token));
}

#[tokio::test]
async fn no_flight_can_start_while_the_last_session_is_in_use() {
    let (_server, dir) = expired_session("last-session-no-flight").await;
    let net = main_app(&dir);
    let flight_lock = SessionStore::at(dir.to_path_buf()).flight_lock_file();
    let Ok(flight_lock) = flight_lock else {
        panic!("the flight lock can't be opened");
    };

    let taken = net
        .with_last_session(async |_| flight_lock.try_lock())
        .await;

    assert!(
        matches!(taken, Ok(Err(TryLockError::WouldBlock))),
        "{taken:?}"
    );
    assert!(flight_lock.try_lock().is_ok());
}

#[tokio::test]
async fn a_session_closed_to_requests_takes_only_the_last_one() {
    let (server, dir) = expired_session("closed-to-requests").await;
    let net = main_app(&dir);
    net.close_to_requests();

    assert!(matches!(whoami(&net).await, Err(NetError::NotSignedIn)));
    assert!(matches!(
        net.refresh_access_token().await,
        Err(NetError::NotSignedIn)
    ));
    assert_eq!(refreshes_issued(&server), 0);

    let last = net
        .send_last(whoami::v3::Request::new(), SendOptions::default())
        .await;
    assert!(last.is_ok(), "{last:?}");
    assert_eq!(refreshes_issued(&server), 1);
}

/// A request that was on its way when the session closed gets no refresh out
/// of being rejected, and doesn't go out again.
#[tokio::test]
async fn a_request_under_way_when_the_session_closes_ends_there() {
    let (server, dir) = expired_session("closed-under-way").await;
    let held = HeldAnswers::default();
    locked(&server).held_whoami = Some(held.clone());
    let net = main_app(&dir);
    let requesting = net.clone();
    let request = tokio::spawn(async move { whoami(&requesting).await });
    held.until_arrived().await;

    net.close_to_requests();
    held.release();

    assert!(matches!(request.await, Ok(Err(_))));
    assert_eq!(refreshes_issued(&server), 0);
}

/// The only way to learn what became of a token whose process died is to
/// present it, and what the server may have issued for it was never used.
#[tokio::test]
async fn the_flight_of_a_process_that_died_is_taken_over() {
    let (server, dir) = expired_session("flight-of-the-dead").await;
    let store = SessionStore::at(dir.to_path_buf());
    let meta = user_session(tokens("A1", "R1")).meta;
    let begun = store.begin_refresh(&meta, &tokens("A1", "R1"));
    assert!(matches!(begun, Ok(FlightStart::Started(_))), "{begun:?}");
    let spent = locked(&server).rotate("R1");
    assert_eq!(spent, Some(issued(1)));

    let answered = whoami(&main_app(&dir)).await;

    assert!(answered.is_ok(), "{answered:?}");
    assert_eq!(stored_tokens(&dir).0, Some(issued(2)));
    assert_eq!(rejected_tokens(&server), Vec::<String>::new());
}

#[derive(Debug, Default)]
struct LostOnce {
    taken: AtomicUsize,
}

struct LostLease(bool);

impl HeldRefreshLock for LostLease {
    fn is_lost(&self) -> bool {
        self.0
    }
}

impl RefreshLock for LostOnce {
    fn acquire(&self) -> Acquiring<'_> {
        let first = self.taken.fetch_add(1, Ordering::Relaxed) == 0;
        Box::pin(async move { Ok(Box::new(LostLease(first)) as RefreshLease) })
    }
}

#[tokio::test]
async fn a_process_hearing_it_lost_the_lock_gets_it_anew_before_spending() {
    let (server, dir) = expired_session("lost-the-lock").await;
    let lock = Arc::new(LostOnce::default());
    let net = restored(&dir, Some(lock.clone()));

    let answered = whoami(&net).await;

    assert!(answered.is_ok(), "{answered:?}");
    assert_eq!(lock.taken.load(Ordering::Relaxed), 2);
    assert_eq!(refreshes_issued(&server), 1);
}

/// Signing in again replaces what the flight was about, and an answer coming
/// in after that must not bring the old session's tokens back.
#[tokio::test]
async fn the_answer_of_a_flight_no_longer_on_record_is_not_stored() {
    let (server, dir) = expired_session("flight-superseded").await;
    let held = hold_refresh(&server, "R1");
    let net = main_app(&dir);
    let refresh = refreshing(&net);
    held.until_arrived().await;

    let store = SessionStore::at(dir.to_path_buf());
    let Some(stored) = store.read() else {
        panic!("no stored session");
    };
    let mut session = stored.session;
    session.set_tokens(tokens("A-new", "R-new"));
    let saved = store.save(&stored.homeserver_url, session);
    assert!(saved.is_ok(), "{saved:?}");
    held.release();
    finished(refresh).await;

    assert_eq!(stored_tokens(&dir).0, Some(tokens("A-new", "R-new")));
    assert_eq!(
        net.tokens().map(without_expiry),
        Some(tokens("A-new", "R-new"))
    );
}

/// A FIFO in place of the session file stops the save in the middle of its
/// read until the test feeds it, which shows the lock is already held there
/// without having to guess when the save gets that far.
#[cfg(unix)]
#[tokio::test]
async fn a_save_reads_the_tokens_it_replaces_under_the_session_file_lock() {
    use std::{fs, fs::TryLockError, io::Write, process::Command};

    let (server, dir) = expired_session("save-under-lock").await;
    let held = hold_refresh(&server, "R1");
    let main_app = suspended_main_app(&dir);
    let refresh = refreshing(&main_app);
    held.until_arrived().await;

    let session_file = dir.join(SESSION_FILE);
    let contents = match fs::read(&session_file) {
        Ok(contents) => contents,
        Err(error) => panic!("reading the session file failed: {error}"),
    };
    let removed = fs::remove_file(&session_file);
    assert!(removed.is_ok(), "{removed:?}");
    let fifo_created = Command::new("mkfifo").arg(&session_file).status();
    assert!(
        fifo_created.as_ref().is_ok_and(|status| status.success()),
        "{fifo_created:?}"
    );
    held.release();

    let lock_file = dir.join(crate::session::SESSION_LOCK_FILE);
    let probe = tokio::task::spawn_blocking(move || {
        let mut fifo = fs::File::options().write(true).open(session_file).ok()?;
        let lock = fs::File::options().write(true).open(lock_file).ok()?;
        let lock_taken = matches!(lock.try_lock(), Err(TryLockError::WouldBlock));
        fifo.write_all(&contents).ok()?;
        Some(lock_taken)
    })
    .await;
    finished(refresh).await;
    let after = stored_tokens(&dir);

    assert_eq!(probe.ok().flatten(), Some(true));
    assert_eq!(after, (Some(issued(1)), Some(tokens("A1", "R1"))));
}

#[tokio::test]
async fn pushes_rejected_at_once_share_the_fallback() {
    let (server, dir) = expired_session("concurrent-pushes").await;
    stale_save_over_a_push(&server, &dir, 0).await;
    let fallback = live_tokens(&server);

    let (first, second) = tokio::join!(push_arriving(&dir, 0), push_arriving(&dir, 0));
    let after = stored_tokens(&dir);

    assert!(first.is_ok() && second.is_ok(), "{first:?} {second:?}");
    assert_eq!(after, (Some(fallback.clone()), None));
    assert_eq!(live_tokens(&server), fallback);
    assert_only_the_race_replayed_a_refresh_token(&server);
}

async fn revoked_session(name: &str) -> (Arc<Mutex<AuthServer>>, ScratchDir) {
    let server = Arc::new(Mutex::new(AuthServer::default()));
    let base = serve(server.clone()).await;
    let dir = scratch_dir(name);
    store(
        &dir,
        &oauth_session(
            &format!("{base}/"),
            tokens("A2", "R2"),
            Some(tokens("A1", "R1")),
        ),
    );
    (server, dir)
}

#[tokio::test]
async fn a_push_leaves_a_revoked_session_to_the_main_app() {
    let (server, dir) = revoked_session("push-revoked").await;

    let first = push_arriving(&dir, 0).await;
    let second = push_arriving(&dir, 0).await;
    let after = stored_tokens(&dir);

    assert!(first.is_err() && second.is_err(), "{first:?} {second:?}");
    assert_eq!(after, (Some(tokens("A1", "R1")), None));
    assert_eq!(rejected_tokens(&server), ["R2", "R1"]);
}

fn next_events(events: &mut broadcast::Receiver<SessionEvent>) -> Vec<SessionEvent> {
    std::iter::from_fn(|| events.try_recv().ok()).collect()
}

#[tokio::test]
async fn the_main_app_goes_on_with_the_tokens_its_stale_save_replaced() {
    let (server, dir) = expired_session("stale-tokens-stored").await;
    stale_save_over_a_push(&server, &dir, 1).await;

    let restarted = main_app(&dir);
    let answered = whoami(&restarted).await;

    assert!(answered.is_ok(), "{answered:?}");
    assert!(refreshes_issued(&server) >= 3);
    assert_eq!(
        restarted.tokens().map(without_expiry),
        Some(live_tokens(&server))
    );
    assert!(dir.join(SESSION_FILE).exists());
    assert_eq!(rejected_tokens(&server), ["issued-refresh-1"]);
    assert_only_the_race_replayed_a_refresh_token(&server);
}

/// The running session takes the tokens over in place: nothing has to restart
/// for it, so a sync under way goes on.
#[tokio::test]
async fn the_main_app_adopts_tokens_a_push_recovered_while_it_runs() {
    let (server, dir) = expired_session("push-recovered").await;
    let main_app = stale_save_over_a_push(&server, &dir, 0).await;
    let pushed = push_arriving(&dir, 1).await;
    assert!(pushed.is_ok(), "{pushed:?}");
    let mut events = main_app.session_events();

    let answered = whoami(&main_app).await;

    assert!(answered.is_ok(), "{answered:?}");
    assert!(refreshes_issued(&server) >= 3);
    assert_eq!(
        main_app.tokens().map(without_expiry),
        Some(live_tokens(&server))
    );
    assert_eq!(next_events(&mut events), [SessionEvent::TokensChanged]);
    assert_only_the_race_replayed_a_refresh_token(&server);
}

#[tokio::test]
async fn a_revoked_session_still_ends_after_trying_the_replaced_tokens() {
    let (server, dir) = revoked_session("revoked-with-replaced-tokens").await;
    let net = main_app(&dir);
    let mut events = net.session_events();

    let answered = whoami(&net).await;

    assert!(
        matches!(
            answered,
            Err(NetError::Refresh(RefreshError::Rejected(
                RefreshRejection::OAuth(_)
            )))
        ),
        "{answered:?}"
    );
    assert_eq!(
        next_events(&mut events),
        [SessionEvent::TokensChanged, SessionEvent::Revoked]
    );
    assert_eq!(rejected_tokens(&server), ["R2", "R1"]);
}

#[tokio::test]
async fn a_revoked_session_says_so_once() {
    let (_server, dir) = revoked_session("revoked-once").await;
    let net = main_app(&dir);
    let mut events = net.session_events();

    let (first, second) = tokio::join!(whoami(&net), whoami(&net));
    let third = whoami(&net).await;

    assert!(
        first.is_err() && second.is_err() && third.is_err(),
        "{first:?} {second:?} {third:?}"
    );
    let revocations = next_events(&mut events)
        .into_iter()
        .filter(|event| *event == SessionEvent::Revoked)
        .count();
    assert_eq!(revocations, 1);
}

#[cfg(unix)]
fn set_read_only(dir: &Path, read_only: bool) {
    use std::os::unix::fs::PermissionsExt;

    let mode = if read_only { 0o555 } else { 0o755 };
    let set = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(mode));
    assert!(set.is_ok(), "{set:?}");
}

/// Everything a refresh opens in the directory has to exist for a read-only
/// one to fail where a test wants it to.
#[cfg(unix)]
async fn create_lock_files(dir: &Path) {
    let lock = FileRefreshLock::at(dir).acquire().await;
    assert!(lock.is_ok(), "{:?}", lock.err());
    let session_lock = SessionStore::at(dir).lock();
    assert!(session_lock.is_ok(), "{session_lock:?}");
}

#[cfg(unix)]
#[tokio::test]
async fn a_failed_fallback_write_leaves_the_session_on_disk() {
    let server = Arc::new(Mutex::new(AuthServer::with_valid_tokens("A3", "R3")));
    let base = serve(server.clone()).await;
    let dir = scratch_dir("failed-fallback-write");
    let stale = tokens("A2", "R2");
    let fresh = tokens("A3", "R3");
    store(
        &dir,
        &oauth_session(&format!("{base}/"), stale.clone(), Some(fresh.clone())),
    );
    create_lock_files(&dir).await;
    let net = main_app(&dir);
    let mut events = net.session_events();
    set_read_only(&dir, true);

    let answered = whoami(&net).await;
    let after = stored_tokens(&dir);
    set_read_only(&dir, false);

    assert!(
        matches!(answered, Err(NetError::Storage(_))),
        "{answered:?}"
    );
    assert_eq!(next_events(&mut events), []);
    assert_eq!(after, (Some(stale), Some(fresh)));
}

/// Using tokens that are not on disk would make the server drop the ones
/// that are, and a process dying then would leave nothing that works.
#[cfg(unix)]
#[tokio::test]
async fn tokens_that_could_not_be_stored_are_not_used() {
    let (server, dir) = expired_session("unused-unstored-tokens").await;
    create_lock_files(&dir).await;
    let net = main_app(&dir);
    let mut events = net.session_events();

    let first = answer_cannot_be_stored(&server, &dir, &net).await;
    let second = whoami(&net).await;
    set_read_only(&dir, false);

    assert!(matches!(first, Err(NetError::Storage(_))), "{first:?}");
    assert!(matches!(second, Err(NetError::Storage(_))), "{second:?}");
    assert_eq!(next_events(&mut events), []);
    assert_eq!(net.tokens().map(without_expiry), Some(tokens("A1", "R1")));
    assert_eq!(stored_tokens(&dir).0, Some(tokens("A1", "R1")));
    assert_eq!(refreshes_issued(&server), 1);
    assert_eq!(locked(&server).used_access, HashSet::new());
}

#[cfg(unix)]
#[tokio::test]
async fn a_process_dying_with_unstored_tokens_leaves_a_session_that_works() {
    let (server, dir) = expired_session("died-with-unstored-tokens").await;
    create_lock_files(&dir).await;
    let net = main_app(&dir);
    let failed = answer_cannot_be_stored(&server, &dir, &net).await;
    let also_failed = whoami(&net).await;
    drop(net);
    set_read_only(&dir, false);

    let answered = whoami(&main_app(&dir)).await;

    assert!(failed.is_err(), "{failed:?}");
    assert!(also_failed.is_err(), "{also_failed:?}");
    assert!(answered.is_ok(), "{answered:?}");
    assert_eq!(stored_tokens(&dir).0, Some(issued(2)));
    assert_eq!(rejected_tokens(&server), Vec::<String>::new());
}

#[cfg(unix)]
#[tokio::test]
async fn tokens_that_could_not_be_stored_are_stored_before_anything_goes_out() {
    let (server, dir) = expired_session("stored-later").await;
    create_lock_files(&dir).await;
    let net = main_app(&dir);
    let mut events = net.session_events();
    let failed = answer_cannot_be_stored(&server, &dir, &net).await;
    set_read_only(&dir, false);
    let refused_before = refused_access_tokens(&server);

    let answered = whoami(&net).await;

    assert!(failed.is_err(), "{failed:?}");
    assert!(answered.is_ok(), "{answered:?}");
    assert_eq!(refused_access_tokens(&server), refused_before);
    assert_eq!(refreshes_issued(&server), 1);
    assert_eq!(stored_tokens(&dir).0, Some(issued(1)));
    assert_eq!(net.tokens().map(without_expiry), Some(issued(1)));
    assert_eq!(next_events(&mut events), [SessionEvent::TokensChanged]);
}

#[cfg(unix)]
#[tokio::test]
async fn asking_for_a_refresh_stores_what_the_last_one_could_not() {
    let (server, dir) = expired_session("refresh-stores-unstored").await;
    create_lock_files(&dir).await;
    let net = main_app(&dir);
    let failed = answer_cannot_be_stored(&server, &dir, &net).await;
    set_read_only(&dir, false);

    let refreshed = net.refresh_access_token().await;

    assert!(matches!(failed, Err(NetError::Storage(_))), "{failed:?}");
    assert!(refreshed.is_ok(), "{refreshed:?}");
    assert_eq!(refreshes_issued(&server), 1);
    assert_eq!(stored_tokens(&dir).0, Some(issued(1)));
}

#[cfg(unix)]
#[tokio::test]
async fn unstored_tokens_do_not_bring_a_signed_out_session_back() {
    let (server, dir) = expired_session("unstored-signed-out").await;
    create_lock_files(&dir).await;
    let net = main_app(&dir);
    let failed = answer_cannot_be_stored(&server, &dir, &net).await;
    set_read_only(&dir, false);
    let removed = std::fs::remove_file(dir.join(SESSION_FILE));
    assert!(removed.is_ok(), "{removed:?}");

    let answered = whoami(&net).await;

    assert!(matches!(failed, Err(NetError::Storage(_))), "{failed:?}");
    assert!(
        matches!(answered, Err(NetError::NotSignedIn)),
        "{answered:?}"
    );
    assert_eq!(stored_tokens(&dir).0, None);
}

#[tokio::test]
async fn requests_rejected_together_share_one_refresh() {
    let (server, dir) = expired_session("one-refresh").await;
    let net = main_app(&dir);
    let held = hold_refresh(&server, "R1");

    let requests: Vec<_> = (0..4)
        .map(|_| {
            let net = net.clone();
            tokio::spawn(async move { whoami(&net).await })
        })
        .collect();
    held.until_arrived().await;
    held.release();
    for request in requests {
        finished(request).await;
    }

    assert_eq!(refreshes_issued(&server), 1);
    assert_eq!(stored_tokens(&dir).0, Some(issued(1)));
}

/// Ends `tasks` and lets `held` answer once the end has begun, which is too
/// late for a refresh the end drops.
async fn end_and_then_answer(tasks: &AccountTasks, held: &HeldAnswers) {
    let ending = tasks.token().clone();
    let answer = async {
        ending.cancelled().await;
        held.release();
    };
    tokio::join!(tasks.end(), answer);
}

#[tokio::test]
async fn the_end_of_the_account_waits_for_the_answer_to_a_token_that_went_out() {
    let (server, dir) = expired_session("ended-refresh").await;
    locked(&server).without_grace = true;
    let tasks = AccountTasks::new();
    let net = restored_in(&dir, None, tasks.clone());
    let held = hold_refresh(&server, "R1");
    let request = {
        let net = net.clone();
        tokio::spawn(async move { whoami(&net).await })
    };
    held.until_arrived().await;

    end_and_then_answer(&tasks, &held).await;

    assert_eq!(stored_tokens(&dir).0, Some(issued(1)));
    assert!(matches!(request.await, Ok(Ok(()))));
    let next_run = main_app(&dir);
    let answered = whoami(&next_run).await;
    assert!(answered.is_ok(), "{answered:?}");
    assert_eq!(rejected_tokens(&server), Vec::<String>::new());
}

/// Never gives the lock, and says when someone came for it.
#[derive(Debug, Default)]
struct NeverFree {
    asked: watch::Sender<bool>,
}

impl RefreshLock for NeverFree {
    fn acquire(&self) -> Acquiring<'_> {
        self.asked.send_replace(true);
        Box::pin(std::future::pending())
    }
}

#[tokio::test]
async fn the_end_of_the_account_does_not_wait_for_a_refresh_lock() {
    let (server, dir) = expired_session("ended-before-refresh").await;
    let tasks = AccountTasks::new();
    let lock = Arc::new(NeverFree::default());
    let mut asked = lock.asked.subscribe();
    let net = restored_in(&dir, Some(lock), tasks.clone());
    let request = {
        let net = net.clone();
        tokio::spawn(async move { whoami(&net).await })
    };
    let _ = asked.wait_for(|asked| *asked).await;

    tasks.end().await;

    assert!(matches!(request.await, Ok(Err(NetError::NotSignedIn))));
    assert_eq!(refreshes_issued(&server), 0);
    assert_eq!(stored_tokens(&dir).0, Some(tokens("A1", "R1")));
}

#[tokio::test]
async fn the_end_of_the_account_does_not_wait_to_learn_where_the_token_goes() {
    let (server, dir) = expired_session("ended-before-token-endpoint").await;
    let held = HeldAnswers::default();
    locked(&server).held_metadata = Some(held.clone());
    let tasks = AccountTasks::new();
    let net = restored_in(&dir, None, tasks.clone());
    let request = {
        let net = net.clone();
        tokio::spawn(async move { whoami(&net).await })
    };
    held.until_arrived().await;

    tasks.end().await;

    assert!(matches!(request.await, Ok(Err(NetError::NotSignedIn))));
    assert_eq!(refreshes_issued(&server), 0);
    let stored = SessionStore::at(dir.to_path_buf()).read();
    assert!(
        stored
            .as_ref()
            .is_some_and(|stored| stored.refresh_in_flight.is_none()),
        "{stored:?}"
    );
}

/// Once the account ended, nobody comes to store the answer later, and the
/// flight lock would keep the account from being opened again.
#[cfg(unix)]
#[tokio::test]
async fn an_answer_that_cannot_be_stored_after_the_end_lets_the_flight_go() {
    let (server, dir) = expired_session("ended-unstored").await;
    create_lock_files(&dir).await;
    let tasks = AccountTasks::new();
    let net = restored_in(&dir, None, tasks.clone());
    let held = hold_refresh(&server, "R1");
    let request = {
        let net = net.clone();
        tokio::spawn(async move { whoami(&net).await })
    };
    held.until_arrived().await;
    set_read_only(&dir, true);

    end_and_then_answer(&tasks, &held).await;
    let answered = request.await;
    set_read_only(&dir, false);

    assert!(
        matches!(answered, Ok(Err(NetError::Storage(_)))),
        "{answered:?}"
    );
    let flight_lock = SessionStore::at(dir.to_path_buf()).flight_lock_file();
    let Ok(flight_lock) = flight_lock else {
        panic!("the flight lock can't be opened");
    };
    assert!(flight_lock.try_lock().is_ok());
    drop(net);
}

fn tokens_expiring(issued_ago: Duration, lifetime: Duration) -> SessionTokens {
    let issued_at = SystemTime::now() - issued_ago;
    SessionTokens {
        access_token_expiry: Some(TokenExpiry::starting_at(issued_at, lifetime)),
        ..tokens("A1", "R1")
    }
}

async fn session_with(name: &str, current: SessionTokens) -> (Arc<Mutex<AuthServer>>, ScratchDir) {
    let server = Arc::new(Mutex::new(AuthServer::with_valid_tokens("A1", "R1")));
    let base = serve(server.clone()).await;
    let dir = scratch_dir(name);
    store(&dir, &oauth_session(&format!("{base}/"), current, None));
    (server, dir)
}

const HOUR: Duration = Duration::from_secs(60 * 60);

#[tokio::test]
async fn a_token_past_half_its_life_is_refreshed_ahead() {
    let current = tokens_expiring(HOUR / 2, HOUR);
    let (server, dir) = session_with("refresh-ahead", current).await;
    let net = main_app(&dir);

    let refreshed = net.refresh_if_past_half_life().await;

    assert!(refreshed.is_ok(), "{refreshed:?}");
    assert_eq!(refreshes_issued(&server), 1);
    assert_eq!(stored_tokens(&dir).0, Some(issued(1)));
    let expiry = net.tokens().and_then(|tokens| tokens.access_token_expiry);
    assert_eq!(
        expiry.map(|expiry| expiry.lifetime()),
        Some(Duration::from_secs(300))
    );
}

#[tokio::test]
async fn a_token_in_the_first_half_of_its_life_is_kept() {
    let current = tokens_expiring(HOUR / 2 - Duration::from_secs(60), HOUR);
    let (server, dir) = session_with("no-refresh-ahead", current.clone()).await;
    let net = main_app(&dir);

    let kept = net.refresh_if_past_half_life().await;

    assert!(kept.is_ok(), "{kept:?}");
    assert_eq!(refreshes_issued(&server), 0);
    assert_eq!(net.tokens(), Some(current));
}

#[tokio::test]
async fn a_token_of_unknown_life_is_kept() {
    let (server, dir) = session_with("unknown-life", tokens("A1", "R1")).await;
    let net = main_app(&dir);

    let kept = net.refresh_if_past_half_life().await;

    assert!(kept.is_ok(), "{kept:?}");
    assert_eq!(refreshes_issued(&server), 0);
}

#[tokio::test]
async fn whoever_watches_hears_of_a_token_in_the_air_until_its_answer_is_stored() {
    let (server, dir) = expired_session("observed-refresh").await;
    let heard = Arc::new(Mutex::new(Vec::new()));
    observe_refreshes_in_air({
        let heard = heard.clone();
        move |in_air| heard.lock().unwrap_or_else(|p| p.into_inner()).push(in_air)
    });
    let net = main_app(&dir);
    let held = hold_refresh(&server, "R1");
    let request = {
        let net = net.clone();
        tokio::spawn(async move { whoami(&net).await })
    };
    held.until_arrived().await;
    let while_waiting = heard.lock().unwrap_or_else(|p| p.into_inner()).clone();

    held.release();
    let answered = request.await;

    assert!(matches!(answered, Ok(Ok(()))), "{answered:?}");
    assert_eq!(while_waiting, [true]);
    assert_eq!(
        *heard.lock().unwrap_or_else(|p| p.into_inner()),
        [true, false]
    );
}

#[tokio::test]
async fn quitting_waits_for_the_answer_to_a_token_that_went_out() {
    let (server, dir) = expired_session("quit-in-flight").await;
    let net = main_app(&dir);
    let held = hold_refresh(&server, "R1");
    let request = {
        let net = net.clone();
        tokio::spawn(async move { whoami(&net).await })
    };
    held.until_arrived().await;

    tokio::join!(land_refreshes_before_quitting(), async { held.release() });

    assert_eq!(stored_tokens(&dir).0, Some(issued(1)));
    assert!(matches!(request.await, Ok(Ok(()))));
}

#[tokio::test]
async fn no_token_goes_out_once_the_process_quits() {
    let (server, dir) = expired_session("quit-before-flight").await;
    land_refreshes_before_quitting().await;
    let tasks = AccountTasks::new();
    let net = restored_in(&dir, None, tasks.clone());
    let request = {
        let net = net.clone();
        tokio::spawn(async move { whoami(&net).await })
    };
    super::until_grounded(1).await;

    tasks.end().await;

    assert!(matches!(request.await, Ok(Err(NetError::NotSignedIn))));
    assert_eq!(refreshes_issued(&server), 0);
    assert_eq!(stored_tokens(&dir).0, Some(tokens("A1", "R1")));
}

#[tokio::test]
async fn an_answer_for_an_account_gone_from_the_disk_brings_nothing_back() {
    let (server, dir) = expired_session("deleted-refresh").await;
    let net = main_app(&dir);
    let held = hold_refresh(&server, "R1");
    let request = {
        let net = net.clone();
        tokio::spawn(async move { whoami(&net).await })
    };
    held.until_arrived().await;

    assert!(std::fs::remove_dir_all(&*dir).is_ok());
    held.release();

    assert!(matches!(request.await, Ok(Err(NetError::NotSignedIn))));
    assert!(!dir.exists());
}

#[tokio::test]
async fn the_end_of_the_account_waits_for_local_work_and_turns_away_the_rest() {
    let (_server, dir) = expired_session("ended-local-work").await;
    let store = SessionStore::at(&*dir);
    let Some(stored) = store.read() else {
        panic!("no stored session");
    };
    let tasks = AccountTasks::new();
    let lock = Arc::new(FileRefreshLock::at(&dir));
    let session = Arc::new(ActiveSession::new(stored, store, lock, tasks.clone()));
    let (entered, work_entered) = std::sync::mpsc::channel();
    let (release, released) = std::sync::mpsc::channel::<()>();
    let local_work = {
        let session = session.clone();
        tokio::spawn(async move {
            session
                .local(move || {
                    let _ = entered.send(());
                    let _ = released.recv();
                    Ok(())
                })
                .await
        })
    };
    let arrived = tokio::task::spawn_blocking(move || work_entered.recv().is_ok()).await;
    assert!(arrived.is_ok_and(|arrived| arrived));

    let mut end = Box::pin(tasks.end());
    let ended_early = tokio::select! {
        biased;
        () = end.as_mut() => true,
        () = std::future::ready(()) => false,
    };
    assert!(!ended_early);

    assert!(release.send(()).is_ok());
    end.await;
    assert!(matches!(local_work.await, Ok(Ok(()))));
    let refused = session.local(|| Ok(())).await;
    assert!(matches!(refused, Err(NetError::NotSignedIn)));
}

#[tokio::test]
async fn a_caller_giving_up_loses_no_rotated_token() {
    let (server, dir) = expired_session("cancelled-refresh").await;
    let net = main_app(&dir);
    let mut events = net.session_events();
    let held = hold_refresh(&server, "R1");
    let request = {
        let net = net.clone();
        tokio::spawn(async move { whoami(&net).await })
    };
    held.until_arrived().await;

    request.abort();
    let _ = request.await;
    held.release();
    let changed = events.recv().await;

    assert_eq!(changed.ok(), Some(SessionEvent::TokensChanged));
    assert_eq!(stored_tokens(&dir).0, Some(issued(1)));
    assert_eq!(net.tokens().map(without_expiry), Some(issued(1)));
}

#[tokio::test]
async fn a_session_gone_from_the_file_spends_no_refresh_token() {
    let (server, dir) = expired_session("signed-out-here").await;
    let net = main_app(&dir);
    let removed = std::fs::remove_file(dir.join(SESSION_FILE));
    assert!(removed.is_ok(), "{removed:?}");

    let answered = whoami(&net).await;

    assert!(
        matches!(answered, Err(NetError::NotSignedIn)),
        "{answered:?}"
    );
    assert_eq!(refreshes_issued(&server), 0);
}

#[tokio::test]
async fn a_file_of_another_device_lends_its_tokens_to_nobody() {
    let (server, dir) = expired_session("other-device").await;
    let net = main_app(&dir);
    let Some(mut stored) = SessionStore::at(dir.to_path_buf()).read() else {
        panic!("no stored session");
    };
    stored.session = StoredAuthSession::OAuth {
        client_id: "client".to_owned(),
        user_session: UserSession {
            meta: SessionMeta {
                user_id: owned_user_id!("@me:localhost"),
                device_id: owned_device_id!("NEW"),
            },
            tokens: tokens("other", "other-refresh"),
        },
    };
    store(&dir, &stored);

    let answered = whoami(&net).await;

    assert!(
        matches!(answered, Err(NetError::NotSignedIn)),
        "{answered:?}"
    );
    assert_eq!(refreshes_issued(&server), 0);
    assert_eq!(net.access_token().as_deref(), Some("A1"));
}

const EXPIRED_ACCESS_TOKEN: &str = "expired";
const REFRESHED_ACCESS_TOKEN: &str = "refreshed";

fn matrix_session(homeserver_url: &str, refresh_token: Option<&str>) -> StoredSession {
    StoredSession {
        homeserver_url: homeserver_url.to_owned(),
        session: StoredAuthSession::Matrix(user_session(SessionTokens {
            access_token: EXPIRED_ACCESS_TOKEN.to_owned(),
            refresh_token: refresh_token.map(str::to_owned),
            access_token_expiry: None,
        })),
        replaced_tokens: None,
        refresh_in_flight: None,
    }
}

/// Soft logout is what a server answers an expired token with.
fn matrix_answer(line: &str, access_token: Option<&str>, refresh: &Route) -> Route {
    if line.contains("/versions") {
        return Route::ok(json!({ "versions": ["v1.11"] }));
    }
    if line.contains("/refresh") {
        return refresh.clone();
    }
    if access_token == Some(REFRESHED_ACCESS_TOKEN) {
        return Route::ok(json!({ "user_id": "@me:localhost", "device_id": "DEVICE" }));
    }
    Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "expired", "soft_logout": true }),
    )
}

fn refreshed_route() -> Route {
    Route::ok(json!({
        "access_token": REFRESHED_ACCESS_TOKEN,
        "refresh_token": "next-refresh",
        "expires_in_ms": 300_000,
    }))
}

async fn stored_matrix_session(
    name: &str,
    refresh_token: Option<&str>,
    refresh: Route,
) -> (ScratchDir, Requests) {
    let (homeserver, requests) =
        scripted_server(move |line, token, _| matrix_answer(line, token, &refresh)).await;
    let dir = scratch_dir(name);
    store(
        &dir,
        &matrix_session(&format!("{homeserver}/"), refresh_token),
    );
    (dir, requests)
}

fn stored_access_token(dir: &Path) -> Option<String> {
    stored_tokens(dir).0.map(|tokens| tokens.access_token)
}

#[tokio::test]
async fn a_streamed_request_goes_on_with_the_token_that_replaced_an_expired_one() {
    let (dir, requests) =
        stored_matrix_session("streamed-refresh", Some("refresh"), refreshed_route()).await;
    let net = main_app(&dir);
    let url = net.homeserver().join("_matrix/client/v3/account/whoami");
    let url = url.map_or_else(|error| panic!("{error}"), |url| url.to_string());
    let tokens = Mutex::new(Vec::new());

    let sent = net
        .send_streamed(Retry::Once, |http, token| {
            let token = token.unwrap_or_default().to_owned();
            locked_tokens(&tokens).push(token.clone());
            http.get(&url).bearer_auth(token)
        })
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    let sent_with = locked_tokens(&tokens).clone();
    assert_eq!(sent_with.len(), 2);
    assert_eq!(sent_with[1], REFRESHED_ACCESS_TOKEN);
    assert_eq!(requests.count("/refresh"), 1);
}

fn locked_tokens(tokens: &Mutex<Vec<String>>) -> MutexGuard<'_, Vec<String>> {
    tokens
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[tokio::test]
async fn a_push_takes_the_tokens_the_main_app_refreshed_a_password_session_to() {
    let (dir, requests) =
        stored_matrix_session("refresh-adopted", Some("refresh"), refreshed_route()).await;
    let net = push(&dir);
    let refreshed = main_app(&dir).refresh_access_token().await;
    assert!(refreshed.is_ok(), "{refreshed:?}");

    let fetched = whoami(&net).await;

    assert!(fetched.is_ok(), "{fetched:?}");
    assert_eq!(requests.count("/refresh"), 1);
}

#[tokio::test]
async fn a_password_session_with_a_refresh_token_refreshes() {
    let (dir, requests) =
        stored_matrix_session("refresh-main", Some("refresh"), refreshed_route()).await;
    let net = main_app(&dir);

    let answered = whoami(&net).await;

    assert!(answered.is_ok(), "{answered:?}");
    assert_eq!(requests.count("/refresh"), 1);
    assert_eq!(
        stored_access_token(&dir).as_deref(),
        Some(REFRESHED_ACCESS_TOKEN)
    );
    assert_eq!(
        requests.json_body("/refresh"),
        Some(json!({ "refresh_token": "refresh" }))
    );
}

#[tokio::test]
async fn a_password_session_without_a_refresh_token_never_refreshes() {
    let (dir, requests) = stored_matrix_session("no-refresh-token", None, refreshed_route()).await;

    let fetched = whoami(&push(&dir)).await;

    assert!(fetched.is_err(), "{fetched:?}");
    assert_eq!(requests.count("/refresh"), 0);
}

/// Meteor offers no login apart from a full one, so a soft logout that no
/// refresh can fix ends the session like a hard one.
#[tokio::test]
async fn a_soft_logout_without_a_refresh_token_ends_the_session() {
    let (dir, requests) = stored_matrix_session("soft-no-refresh", None, refreshed_route()).await;
    let net = main_app(&dir);
    let mut events = net.session_events();

    let answered = whoami(&net).await;

    assert!(
        matches!(
            answered,
            Err(NetError::Refresh(RefreshError::NoRefreshToken))
        ),
        "{answered:?}"
    );
    assert_eq!(next_events(&mut events), [SessionEvent::Revoked]);
    assert_eq!(requests.count("/refresh"), 0);
}

#[tokio::test]
async fn a_rejected_matrix_refresh_token_ends_the_session() {
    let rejected = Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "only a hiccup" }),
    );
    let (dir, _) = stored_matrix_session("matrix-rejected", Some("refresh"), rejected).await;
    let net = main_app(&dir);
    let mut events = net.session_events();

    let answered = whoami(&net).await;

    assert!(
        matches!(
            answered,
            Err(NetError::Refresh(RefreshError::Rejected(
                RefreshRejection::Matrix(_)
            )))
        ),
        "{answered:?}"
    );
    assert_eq!(next_events(&mut events), [SessionEvent::Revoked]);
}

#[tokio::test]
async fn a_failing_refresh_keeps_the_session() {
    let failing = Route::with_status(
        "400 Bad Request",
        json!({ "errcode": "M_BAD_JSON", "error": "M_UNKNOWN_TOKEN invalid_grant" }),
    );
    let (dir, _) = stored_matrix_session("refresh-failing", Some("refresh"), failing).await;
    let net = main_app(&dir);
    let mut events = net.session_events();

    let answered = whoami(&net).await;

    assert!(
        matches!(answered, Err(NetError::Refresh(RefreshError::Failed(_)))),
        "{answered:?}"
    );
    assert_eq!(next_events(&mut events), []);
    assert_eq!(
        stored_tokens(&dir).0.map(|tokens| tokens.refresh_token),
        Some(Some("refresh".to_owned()))
    );
}

#[tokio::test]
async fn a_server_keeping_the_refresh_token_leaves_it_in_place() {
    let kept = Route::ok(json!({ "access_token": REFRESHED_ACCESS_TOKEN }));
    let (dir, _) = stored_matrix_session("refresh-kept", Some("refresh"), kept).await;
    let net = main_app(&dir);

    let answered = whoami(&net).await;

    assert!(answered.is_ok(), "{answered:?}");
    assert_eq!(
        stored_tokens(&dir).0,
        Some(tokens(REFRESHED_ACCESS_TOKEN, "refresh"))
    );
}

fn rejected_hard() -> Route {
    Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone", "soft_logout": false }),
    )
}

fn refreshed_to(access_token: &str, refresh_token: &str) -> Route {
    Route::ok(json!({
        "access_token": access_token,
        "refresh_token": refresh_token,
        "expires_in_ms": 300_000,
    }))
}

/// The other process spends the refresh token of the tokens this one just got,
/// which the server therefore turns down when this one's request comes in. The
/// held answer is that moment: this process has stored its tokens and sent its
/// request again, and the other one goes ahead before the answer gets back.
#[tokio::test]
async fn tokens_refreshed_away_before_the_request_is_answered_are_replaced_from_the_store() {
    let held = HeldAnswers::default();
    let held_answer = held.clone();
    let (homeserver, requests) = scripted_server(move |line, token, body| {
        if line.contains("/versions") {
            return Route::ok(json!({ "versions": ["v1.11"] }));
        }
        if line.contains("/refresh") {
            let presented = String::from_utf8_lossy(body);
            return match presented.contains("R1") {
                true => refreshed_to("A2", "R2"),
                false => refreshed_to("A3", "R3"),
            };
        }
        match token {
            Some("A2") => rejected_hard().held_by(&held_answer),
            Some("A3") => Route::ok(json!({ "user_id": "@me:localhost", "device_id": "DEVICE" })),
            _ => rejected_hard(),
        }
    })
    .await;
    let dir = scratch_dir("refreshed-away");
    let mut session = matrix_session(&format!("{homeserver}/"), Some("R1"));
    session.session.set_tokens(tokens("A1", "R1"));
    store(&dir, &session);
    let net = main_app(&dir);
    let resent = net.clone();
    let request = tokio::spawn(async move { whoami(&resent).await });

    held.until_arrived().await;
    let other_process = main_app(&dir);
    let refreshed = other_process.refresh_access_token().await;
    held.release();
    let answered = request.await;

    assert!(refreshed.is_ok(), "{refreshed:?}");
    assert!(matches!(answered, Ok(Ok(()))), "{answered:?}");
    assert_eq!(net.tokens().map(without_expiry), Some(tokens("A3", "R3")));
    assert_eq!(stored_tokens(&dir).0, Some(tokens("A3", "R3")));
    assert_eq!(requests.count("/refresh"), 2);
}

/// Refreshing goes well and the server rejects what it issued, over and over:
/// only tokens from elsewhere could change anything.
#[tokio::test]
async fn a_token_rejected_right_after_its_refresh_costs_no_further_refresh_token() {
    let (dir, requests) = stored_matrix_session(
        "rejected-after-refresh",
        Some("R1"),
        refreshed_to("also-rejected", "R2"),
    )
    .await;
    let net = main_app(&dir);

    let answered = whoami(&net).await;

    assert!(
        answered.as_ref().is_err_and(NetError::is_unknown_token),
        "{answered:?}"
    );
    assert_eq!(requests.count("/refresh"), 1);
}

#[tokio::test]
async fn a_redirected_matrix_refresh_takes_no_refresh_token_elsewhere() {
    let (elsewhere, followed) = scripted_server(|_, _, _| refreshed_route()).await;
    let (dir, requests) = stored_matrix_session(
        "redirected-matrix-refresh",
        Some("R1"),
        Route::redirect_to(&format!("{elsewhere}/refresh")),
    )
    .await;

    let answered = whoami(&main_app(&dir)).await;

    assert!(
        matches!(
            &answered,
            Err(NetError::Refresh(RefreshError::Failed(failure)))
                if matches!(**failure, NetError::Redirected { .. })
        ),
        "{answered:?}"
    );
    assert!(requests.has("/refresh"), "{:?}", requests.lines());
    assert_eq!(followed.lines(), Vec::<String>::new());
    assert_eq!(
        stored_access_token(&dir).as_deref(),
        Some(EXPIRED_ACCESS_TOKEN)
    );
}

#[tokio::test]
async fn a_redirected_oauth_refresh_takes_no_refresh_token_elsewhere() {
    let (elsewhere, followed) = scripted_server(|_, _, _| Route::ok(json!({}))).await;
    let base: Arc<OnceLock<String>> = Arc::default();
    let own_base = base.clone();
    let (homeserver, requests) = scripted_server(move |line, _, _| {
        if line.contains("/versions") {
            return Route::ok(json!({ "versions": ["v1.11", "v1.15"] }));
        }
        if line.contains("auth_metadata") {
            return Route::ok(metadata(own_base.get().map_or("", String::as_str)));
        }
        if line.contains("/oauth2/token") {
            return Route::redirect_to(&format!("{elsewhere}/token"));
        }
        rejected_hard()
    })
    .await;
    let _ = base.set(homeserver.clone());
    let dir = scratch_dir("redirected-oauth-refresh");
    store(
        &dir,
        &oauth_session(&format!("{homeserver}/"), tokens("A1", "R1"), None),
    );

    let answered = whoami(&main_app(&dir)).await;

    assert!(
        matches!(answered, Err(NetError::Refresh(RefreshError::Failed(_)))),
        "{answered:?}"
    );
    assert!(requests.has("/oauth2/token"), "{:?}", requests.lines());
    assert_eq!(followed.lines(), Vec::<String>::new());
    assert_eq!(stored_tokens(&dir).0, Some(tokens("A1", "R1")));
}
