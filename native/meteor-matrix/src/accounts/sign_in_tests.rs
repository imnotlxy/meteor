use crate::accounts::Account;
use crate::accounts::account::CREATING_THE_CHAT_BACKGROUNDS;
use crate::accounts::{AccountRuntime, PasswordLogin, SyncPolicy, layout};
use crate::crypto::pause;
use crate::crypto::test_server::{ALICE, TestServer, lease_as_another_process};
use crate::runtime::MatrixRuntime;
use crate::runtime::testing::{App, SessionEnder};
use crate::search::OPENING_THE_INDEX;
use futures_util::future::BoxFuture;
use meteor_dto::{ErrorCode, HubError, HubResult};
use meteor_net::{
    AuthFlow, LoggedIn, NetError, SessionTokens,
    testing::{HeldAnswers, Route},
};
use serde_json::json;
use std::{path::Path, pin::Pin, sync::Arc};

const LONGER_THAN_ANY_TEST_MS: u32 = 600_000;

fn code<T>(result: Result<T, HubError>) -> Option<ErrorCode> {
    result.err().map(|error| error.code)
}

fn accounts_on_disk(app: &App) -> usize {
    layout::account_dirs(&app.dir).len()
}

#[tokio::test]
async fn a_login_stores_the_account_and_brings_it_to_the_front() {
    let app = App::start("login-stores").await;
    let account = app.login("alice").await;

    assert_eq!(accounts_on_disk(&app), 1);
    let stored = account.dir().session_store().read();
    assert!(stored.is_some_and(|stored| stored.session.meta().user_id == ALICE));
    let card = account.dir().card();
    assert_eq!(card.user_id.as_deref(), Some(ALICE));
    assert!(!account.dir().waits_for_sign_in(&card));
    assert_eq!(
        app.heard.named("foreground_account").last(),
        Some(&json!(account.id().to_string()))
    );
}

#[tokio::test]
async fn a_turned_down_password_leaves_nothing_behind() {
    let app = App::start("wrong-password").await;
    let mut login = app.password_login("alice");
    login.password = "wrong".to_owned();
    let result = app.manager.password_login(&app.issued(), login).await;
    assert_eq!(code(result), Some(ErrorCode::IncorrectPassword));
    assert_eq!(accounts_on_disk(&app), 0);
}

#[tokio::test]
async fn a_login_reaching_another_user_than_asked_for_is_undone_on_the_server() {
    let app = App::start("wrong-account").await;
    let mut login = app.password_login("alice");
    login.expected_user_id = Some("@bob:localhost".to_owned());
    let result = app.manager.password_login(&app.issued(), login).await;

    assert_eq!(code(result), Some(ErrorCode::WrongAccount));
    assert_eq!(accounts_on_disk(&app), 0);
    assert_eq!(app.server.state().logouts, ["DEVICE1"]);
}

async fn browser_login_of(app: &App, user: &str) -> LoggedIn {
    let flow = AuthFlow::at(&app.server.url);
    let Ok(flow) = flow else {
        panic!("no flow");
    };
    match flow
        .password_login(user, &format!("{user}-pass"), None)
        .await
    {
        Ok(login) => login,
        Err(error) => panic!("{error:?}"),
    }
}

/// Polled once it stands in line for `moves`, which proves that whatever it
/// checks from here on, it checks behind that lock.
async fn in_line_for_moves(installing: Pin<&mut impl Future<Output = HubResult<()>>>) {
    assert!(futures_util::poll!(installing).is_pending());
}

#[tokio::test]
async fn a_browser_login_finding_a_switch_finished_ahead_of_it_stays_out() {
    let app = App::start("browser-behind-switch").await;
    let account = app.login("alice").await;
    let login = browser_login_of(&app, "bob").await;
    let started_in = app.manager.generation();

    let moves = app.manager.moves.lock().await;
    let installing = app.manager.take_up_browser_login(login, None, started_in);
    tokio::pin!(installing);
    in_line_for_moves(installing.as_mut()).await;
    app.manager.leave_foreground().await;
    drop(moves);

    assert_eq!(code(installing.await), Some(ErrorCode::LoginCancelled));
    assert!(app.manager.foreground().is_none());
    assert_eq!(accounts_on_disk(&app), 1);
    assert_eq!(account.dir().card().user_id.as_deref(), Some(ALICE));
    assert!(layout::account_dirs(&app.dir).contains(account.dir()));
}

#[tokio::test]
async fn a_browser_login_finding_a_logout_finished_ahead_of_it_stays_out() {
    let app = App::start("browser-behind-logout").await;
    app.login("alice").await;
    let login = browser_login_of(&app, "bob").await;
    let started_in = app.manager.generation();
    let held = app.server.requests.hold("/logout");

    let issued = app.issued();
    let logout = app.manager.logout(&issued);
    let installing = app.manager.take_up_browser_login(login, None, started_in);
    tokio::pin!(logout, installing);
    let logged_out = async {
        held.until_arrived().await;
        in_line_for_moves(installing.as_mut()).await;
        held.release();
    };
    tokio::join!(logout, logged_out);

    assert_eq!(code(installing.await), Some(ErrorCode::LoginCancelled));
    assert_eq!(accounts_on_disk(&app), 0);
}

#[tokio::test]
async fn a_browser_login_with_nothing_ahead_of_it_is_taken_up() {
    let app = App::start("browser-in-time").await;
    app.login("alice").await;
    let login = browser_login_of(&app, "bob").await;
    let started_in = app.manager.generation();

    let taken_up = app
        .manager
        .take_up_browser_login(login, None, started_in)
        .await;

    assert!(taken_up.is_ok(), "{taken_up:?}");
    let card = app.foreground().dir().card();
    assert_eq!(card.user_id.as_deref(), Some("@bob:localhost"));
}

#[tokio::test]
async fn logging_in_to_an_account_signed_in_here_is_refused_and_leaves_it_running() {
    let app = App::start("account-exists").await;
    let account = app.login("alice").await;
    let result = app.try_login("alice").await;

    assert_eq!(code(result), Some(ErrorCode::AccountExists));
    assert_eq!(app.foreground().id(), account.id());
    assert_eq!(accounts_on_disk(&app), 1);
    assert_eq!(app.server.state().logouts, ["DEVICE2"]);
}

#[tokio::test]
async fn a_login_issued_before_another_one_went_in_front_is_turned_down() {
    let app = App::start("replaced-session").await;
    let issued = app.issued();
    app.login("alice").await;
    let login = app.password_login("bob");
    let result = app.manager.password_login(&issued, login).await;

    assert_eq!(code(result), Some(ErrorCode::SessionEnded));
    assert!(!app.server.requests.has("bob"));
}

#[tokio::test]
async fn a_logout_tells_the_server_and_removes_the_account() {
    let app = App::start("logout").await;
    app.login("alice").await;
    app.manager.logout(&app.issued()).await;

    assert_eq!(app.server.state().logouts, ["DEVICE1"]);
    assert_eq!(accounts_on_disk(&app), 0);
    assert_eq!(app.heard.named("logged_out").len(), 1);
    assert!(app.manager.foreground().is_none());
}

#[tokio::test]
async fn a_logout_leaves_nothing_of_the_account_on_disk() {
    let app = App::start("logout-disk").await;
    let account = app.login("alice").await;
    let folder = account.dir().path().to_owned();
    assert!(folder.exists());

    app.manager.logout(&app.issued()).await;

    assert!(!folder.exists());
}

#[tokio::test]
async fn a_logout_during_the_opening_of_the_search_index_leaves_nothing_on_disk() {
    let app = App::start("logout-opening").await;
    let opening = pause::arm(OPENING_THE_INDEX);
    let account = app.login("alice").await;
    let folder = account.dir().path().to_owned();
    opening.until_arrived().await;

    let issued = app.issued();
    let logout = app.manager.logout(&issued);
    let release = async {
        account.tasks().token().cancelled().await;
        opening.release();
    };
    tokio::join!(logout, release);

    assert!(!folder.exists());
}

#[tokio::test]
async fn a_refresh_answered_after_a_logout_leaves_nothing_on_disk() {
    let app = App::start("logout-refresh").await;
    let account = app.login("alice").await;
    let store = account.dir().session_store();
    drop(account);
    let (server, dir) = app.stop().await;
    let Some(mut stored) = store.read() else {
        panic!("the session was not stored");
    };
    let access_token = stored.session.tokens().access_token.clone();
    stored.session.set_tokens(SessionTokens {
        access_token: access_token.clone(),
        refresh_token: Some("first-refresh-token".to_owned()),
    });
    assert!(store.write(&stored).is_ok());

    let held = HeldAnswers::default();
    let refreshed =
        json!({ "access_token": access_token, "refresh_token": "second-refresh-token" });
    server
        .state()
        .failures
        .push(("/refresh", Route::ok(refreshed).held_by(&held)));
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;
    let account = app.foreground();
    let folder = account.dir().path().to_owned();
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let net = session.net.clone();
    let refreshing = tokio::spawn(async move { net.refresh_access_token().await });
    held.until_arrived().await;

    app.manager.logout(&app.issued()).await;
    held.release();

    assert!(matches!(refreshing.await, Ok(Err(NetError::NotSignedIn))));
    assert!(!folder.exists());
}

#[tokio::test]
async fn a_logout_waits_for_the_chat_backgrounds_being_created() {
    let app = App::start("logout-backgrounds").await;
    let account = app.login("alice").await;
    let folder = account.dir().path().to_owned();
    let creating = pause::arm(CREATING_THE_CHAT_BACKGROUNDS);
    let created = {
        let account = account.clone();
        tokio::spawn(async move { account.chat_background_dir().await })
    };
    creating.until_arrived().await;

    let issued = app.issued();
    let logout = app.manager.logout(&issued);
    let release = async {
        account.tasks().token().cancelled().await;
        creating.release();
    };
    tokio::join!(logout, release);

    assert!(matches!(created.await, Ok(Ok(_))));
    assert!(!folder.exists());
}

#[tokio::test]
async fn a_logout_the_server_never_hears_of_still_signs_out_here() {
    let app = App::start("logout-offline").await;
    app.login("alice").await;
    let failing = Route::with_status("400 Bad Request", json!({ "errcode": "M_UNKNOWN" }));
    app.server.state().failures.push(("/logout", failing));
    app.manager.logout(&app.issued()).await;

    assert_eq!(accounts_on_disk(&app), 0);
    assert_eq!(app.heard.named("logged_out").len(), 1);
}

#[tokio::test]
async fn a_repeated_logout_leaves_the_next_login_alone() {
    let app = App::start("logout-twice").await;
    app.login("alice").await;
    let first = app.issued();
    let second = app.issued();
    app.manager.logout(&first).await;
    let next = app.login("bob").await;
    app.manager.logout(&second).await;

    assert_eq!(app.foreground().id(), next.id());
    assert_eq!(accounts_on_disk(&app), 1);
}

#[tokio::test]
async fn a_sign_out_goes_on_with_the_account_that_is_left() {
    let app = App::start("sign-out-continues").await;
    let alice = app.login("alice").await;
    let bob = app.login("bob").await;
    assert_eq!(app.foreground().id(), bob.id());
    drop(alice);

    app.manager.logout(&app.issued()).await;
    assert_eq!(accounts_on_disk(&app), 1);
    let front = app.foreground();
    assert_eq!(front.dir().card().user_id.as_deref(), Some(ALICE));
    let switching = app.heard.named("account_switching");
    assert_eq!(switching.last(), Some(&json!({ "signedOut": true })));
    assert!(app.heard.named("logged_out").is_empty());
}

fn contains_file(dir: &Path, name: &str) -> bool {
    let entries = std::fs::read_dir(dir).into_iter().flatten().flatten();
    entries
        .into_iter()
        .any(|entry| entry.file_name() == name || contains_file(&entry.path(), name))
}

#[tokio::test]
async fn signing_in_again_keeps_the_stores_of_the_account_it_replaces() {
    let app = App::start("sign-in-again").await;
    let old_dir = app.login("alice").await.dir().clone();
    let written = std::fs::write(old_dir.store().join("keep-me"), "keys found nowhere else");
    assert!(written.is_ok(), "{written:?}");
    let (server, dir) = app.stop().await;
    let damaged = std::fs::write(old_dir.session_file(), "{");
    assert!(damaged.is_ok(), "{damaged:?}");

    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;
    let login = app.try_login("alice").await;
    assert!(login.is_ok(), "{login:?}");
    let account = app.foreground();

    assert_ne!(account.dir(), &old_dir);
    assert_eq!(accounts_on_disk(&app), 1);
    assert!(contains_file(account.dir().path(), "keep-me"));
}

#[tokio::test]
async fn signing_in_again_takes_over_from_an_account_still_waiting_for_its_store() {
    let app = App::start_under("sign-in-over-waiting", SyncPolicy::AllOnline).await;
    let old_dir = app.login("alice").await.dir().clone();
    let (server, dir) = app.stop().await;
    let other = TestServer::start().await;
    other.state().sync_waits = true;
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::under(SyncPolicy::AllOnline, server, dir, runtime, ender).await;
    let written = std::fs::write(old_dir.store().join("keep-me"), "keys found nowhere else");
    assert!(written.is_ok(), "{written:?}");
    let login = PasswordLogin {
        homeserver_url: other.url.clone(),
        username: "bob".to_owned(),
        password: "bob-pass".to_owned(),
        device_id: None,
        expected_user_id: None,
    };
    let logged_in = app.manager.password_login(&app.issued(), login).await;
    assert!(logged_in.is_ok(), "{logged_in:?}");
    let (server, dir) = app.stop().await;
    lease_as_another_process(&old_dir.store(), LONGER_THAN_ANY_TEST_MS).await;
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::under(SyncPolicy::AllOnline, server, dir, runtime, ender).await;
    let marked = old_dir.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");

    let login = app.try_login("alice").await;

    assert!(login.is_ok(), "{login:?}");
    let account = app.foreground();
    assert_ne!(account.dir(), &old_dir);
    assert!(!old_dir.is_signed_in());
    assert!(contains_file(account.dir().path(), "keep-me"));
}

/// Fails to bring up what a login stored.
struct FailingRestore;

impl AccountRuntime for FailingRestore {
    fn restore<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(std::future::ready(Err(HubError::new(
            ErrorCode::Unknown,
            "scripted",
        ))))
    }

    fn run<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(std::future::ready(Ok(())))
    }
}

#[tokio::test]
async fn a_login_that_cannot_start_leaves_nothing_and_ends_on_the_server() {
    let app = App::with_runtime(
        "failed-start",
        Arc::new(FailingRestore),
        SessionEnder::default(),
    )
    .await;
    let result = app.try_login("alice").await;

    assert_eq!(code(result), Some(ErrorCode::Unknown));
    assert_eq!(accounts_on_disk(&app), 0);
    assert_eq!(
        std::fs::read_dir(app.dir.join("accounts"))
            .map(Iterator::count)
            .ok(),
        Some(0)
    );
    assert_eq!(app.server.state().logouts, ["DEVICE1"]);
}

#[tokio::test]
async fn an_account_comes_back_after_a_restart() {
    let app = App::start("login-restored").await;
    let account = app.login("alice").await;
    let id = account.id().clone();
    drop(account);
    let (server, dir) = app.stop().await;

    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;
    assert_eq!(app.foreground().id(), &id);
    assert_eq!(app.heard.named("session_restored"), [json!(true)]);
}
