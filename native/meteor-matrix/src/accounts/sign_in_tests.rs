use crate::accounts::Account;
use crate::accounts::account::CREATING_THE_CHAT_BACKGROUNDS;
use crate::accounts::removal::StoresOpenAtRemoval;
use crate::accounts::{AccountRuntime, PasswordLogin, SyncPolicy, layout, layout::AccountDir};
use crate::crypto::pause;
use crate::crypto::test_server::{
    ALICE, TestServer, lease_as_another_process, refresh_lease_as_another_process,
};
use crate::error::{OpError, OpResult};
use crate::runtime::MatrixRuntime;
use crate::runtime::testing::{App, SessionEnder};
use crate::runtime::{
    CRYPTO_DRIVEN, OPENING_THE_ROOMS, OPENING_THE_STATE_STORE, SESSION_OPENED, STATE_STORE_OPENED,
    STATE_STORE_SETTLED,
};
use crate::search::OPENING_THE_INDEX;
use crate::send::{OutgoingMentions, OutgoingText, RoomMessages, SendTarget};
use futures_util::future::BoxFuture;
use meteor_dto::ErrorCode;
use meteor_net::{
    AuthFlow, LoggedIn, NetError, SessionEvent, SessionTokens, StoredAuthSession, StoredSession,
    TokenExpiry,
    testing::{HeldAnswers, OpenStores, Route, ScratchDir},
};
use ruma::{OwnedRoomId, api::client::account::whoami};
use serde_json::json;
use std::{
    path::{Path, PathBuf},
    pin::Pin,
    sync::Arc,
    time::{Duration, SystemTime},
};

const LONGER_THAN_ANY_TEST_MS: u32 = 600_000;

fn code<T>(result: Result<T, OpError>) -> Option<ErrorCode> {
    result.err().map(|error| error.code)
}

fn accounts_on_disk(app: &App) -> usize {
    layout::account_dirs(&app.dir).len()
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_turned_down_password_leaves_nothing_behind() {
    let app = App::start("wrong-password").await;
    let mut login = app.password_login("alice");
    login.password = "wrong".to_owned();
    let result = app.manager.password_login(&app.issued(), login).await;
    assert_eq!(code(result), Some(ErrorCode::IncorrectPassword));
    assert_eq!(accounts_on_disk(&app), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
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
async fn in_line_for_moves(installing: Pin<&mut impl Future<Output = OpResult<()>>>) {
    assert!(futures_util::poll!(installing).is_pending());
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn logging_in_to_an_account_signed_in_here_is_refused_and_leaves_it_running() {
    let app = App::start("account-exists").await;
    let account = app.login("alice").await;
    let result = app.try_login("alice").await;

    assert_eq!(code(result), Some(ErrorCode::AccountExists));
    assert_eq!(app.foreground().id(), account.id());
    assert_eq!(accounts_on_disk(&app), 1);
    assert_eq!(app.server.state().logouts, ["DEVICE2"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_login_issued_before_another_one_went_in_front_is_turned_down() {
    let app = App::start("replaced-session").await;
    let issued = app.issued();
    app.login("alice").await;
    let login = app.password_login("bob");
    let result = app.manager.password_login(&issued, login).await;

    assert_eq!(code(result), Some(ErrorCode::SessionEnded));
    assert!(!app.server.requests.has("bob"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_logout_tells_the_server_and_removes_the_account() {
    let app = App::start("logout").await;
    app.login("alice").await;
    app.manager.logout(&app.issued()).await;

    assert_eq!(app.server.state().logouts, ["DEVICE1"]);
    assert_eq!(accounts_on_disk(&app), 0);
    assert_eq!(app.heard.named("logged_out").len(), 1);
    assert!(app.manager.foreground().is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_logout_leaves_nothing_of_the_account_on_disk() {
    let app = App::start("logout-disk").await;
    let account = app.login("alice").await;
    let folder = account.dir().path().to_owned();
    assert!(folder.exists());

    app.manager.logout(&app.issued()).await;

    assert!(!folder.exists());
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refresh_answered_after_a_logout_leaves_nothing_on_disk() {
    let (app, access_token) = app_with_a_refresh_token("logout-refresh").await;
    let held = HeldAnswers::default();
    let refreshed =
        json!({ "access_token": access_token, "refresh_token": "second-refresh-token" });
    app.server
        .state()
        .failures
        .push(("/refresh", Route::ok(refreshed).held_by(&held)));
    let account = app.foreground();
    let folder = account.dir().path().to_owned();
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let net = session.net.clone();
    let refreshing = tokio::spawn(async move { net.refresh_access_token().await });
    held.until_arrived().await;

    let issued = app.issued();
    let logout = app.manager.logout(&issued);
    // The end of the account waits for the answer to a token that went out.
    let release = async {
        account.tasks().token().cancelled().await;
        held.release();
    };
    tokio::join!(logout, release);

    // Stored before the logout took the folder away.
    let refreshed = refreshing.await;
    assert!(matches!(refreshed, Ok(Ok(()))), "{refreshed:?}");
    assert!(!folder.exists());
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_logout_the_server_never_hears_of_still_signs_out_here() {
    let app = App::start("logout-offline").await;
    app.login("alice").await;
    let failing = Route::with_status("400 Bad Request", json!({ "errcode": "M_UNKNOWN" }));
    app.server.state().failures.push(("/logout", failing));
    app.manager.logout(&app.issued()).await;

    assert_eq!(accounts_on_disk(&app), 0);
    assert_eq!(app.heard.named("logged_out").len(), 1);
}

/// An account back from a restart that holds a refresh token, as password
/// logins here come without one. Gives the app and its access token.
async fn app_with_a_refresh_token(name: &str) -> (App, String) {
    app_with_tokens(name, |_| {}).await
}

async fn app_with_tokens(name: &str, change: impl FnOnce(&mut StoredSession)) -> (App, String) {
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    app_with_tokens_on(name, change, runtime, ender).await
}

async fn app_with_tokens_on(
    name: &str,
    change: impl FnOnce(&mut StoredSession),
    runtime: Arc<MatrixRuntime>,
    ender: SessionEnder,
) -> (App, String) {
    let app = App::start(name).await;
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
        access_token_expiry: None,
    });
    change(&mut stored);
    assert!(store.write(&stored).is_ok());
    (App::on(server, dir, runtime, ender).await, access_token)
}

/// A session whose access token is past half its life, and the refresh it
/// asks for, held back. Nothing rejects its token.
async fn app_due_for_a_refresh(
    name: &str,
    runtime: Arc<MatrixRuntime>,
    ender: SessionEnder,
) -> (App, HeldAnswers) {
    let issued_at = SystemTime::now() - Duration::from_secs(60 * 60);
    let expiry = TokenExpiry::starting_at(issued_at, Duration::from_secs(60 * 60));
    let (app, access_token) = app_with_tokens_on(
        name,
        |stored| {
            let mut tokens = stored.session.tokens().clone();
            tokens.access_token_expiry = Some(expiry);
            stored.session.set_tokens(tokens);
        },
        runtime,
        ender,
    )
    .await;
    let held = HeldAnswers::default();
    let refreshed =
        json!({ "access_token": access_token, "refresh_token": "second-refresh-token" });
    app.server
        .state()
        .failures
        .push(("/refresh", Route::ok(refreshed).held_by(&held)));
    (app, held)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sync_refreshes_a_token_past_half_its_life_ahead() {
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let (app, held) = app_due_for_a_refresh("refresh-ahead-sync", runtime, ender).await;
    let Some(session) = app.foreground().session() else {
        panic!("the account has no session");
    };
    let mut events = session.net.session_events();

    held.until_arrived().await;
    held.release();

    assert_eq!(events.recv().await.ok(), Some(SessionEvent::TokensChanged));
    let tokens = session.net.tokens();
    assert_eq!(
        tokens.and_then(|tokens| tokens.refresh_token).as_deref(),
        Some("second-refresh-token")
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn coming_back_to_the_foreground_refreshes_a_token_past_half_its_life_ahead() {
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()).with_sync_on_request());
    let (app, held) = app_due_for_a_refresh("refresh-ahead-foreground", runtime, ender).await;

    app.manager.refresh_tokens_ahead();

    held.until_arrived().await;
}

const ROOM: &str = "!room:localhost";

fn must_room_id() -> OwnedRoomId {
    match OwnedRoomId::try_from(ROOM) {
        Ok(room) => room,
        Err(error) => panic!("{error}"),
    }
}

fn text(body: &str) -> OutgoingText {
    OutgoingText {
        body: body.to_owned(),
        formatted_body: None,
        mentions: OutgoingMentions::default(),
        is_emote: false,
    }
}

fn expired_token() -> Route {
    Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "expired", "soft_logout": true }),
    )
}

fn answer_logout_with_an_expired_token(app: &App, refresh: Route) {
    let mut state = app.server.state();
    state.failures.push(("/logout", expired_token()));
    state.failures.push(("/refresh", refresh));
}

fn session_requests(app: &App) -> Vec<&'static str> {
    let state = app.server.state();
    let lines = state.requests.iter().map(|(line, _)| line);
    lines
        .filter_map(|line| {
            ["/logout", "/refresh"]
                .into_iter()
                .find(|path| line.contains(path))
        })
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_logout_on_an_expired_token_refreshes_and_removes_the_device() {
    let (app, access_token) = app_with_a_refresh_token("logout-expired").await;
    let fresh_token = format!("{access_token}-fresh");
    let refreshed = json!({ "access_token": fresh_token, "refresh_token": "second" });
    answer_logout_with_an_expired_token(&app, Route::ok(refreshed));

    app.manager.logout(&app.issued()).await;

    assert_eq!(
        session_requests(&app),
        ["/logout", "/refresh", "/logout"],
        "the second try has to come after the refresh"
    );
    let Some((_, device_and_token)) = fresh_token.split_once('/') else {
        panic!("the access token names no device");
    };
    assert_eq!(app.server.state().logouts, [device_and_token]);
    assert_eq!(accounts_on_disk(&app), 0);
    assert_eq!(app.heard.named("logged_out").len(), 1);
}

/// A notification being handled can hold the refresh lock when the logout
/// needs it: the account has to be there still once its turn comes.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_logout_takes_its_turn_at_the_refresh_lock_of_another_process() {
    let (app, access_token) = app_with_a_refresh_token("logout-refresh-turn").await;
    let store = app.foreground().dir().store();
    refresh_lease_as_another_process(&store, 200).await;
    let refreshed = json!({ "access_token": format!("{access_token}-fresh") });
    answer_logout_with_an_expired_token(&app, Route::ok(refreshed));

    app.manager.logout(&app.issued()).await;

    assert_eq!(session_requests(&app), ["/logout", "/refresh", "/logout"]);
    assert_eq!(app.server.state().logouts.len(), 1);
    assert_eq!(accounts_on_disk(&app), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_logout_whose_refresh_is_refused_still_signs_out_here() {
    let (app, _) = app_with_a_refresh_token("logout-refresh-refused").await;
    let refused = Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone" }),
    );
    answer_logout_with_an_expired_token(&app, refused);

    app.manager.logout(&app.issued()).await;

    assert_eq!(session_requests(&app), ["/logout", "/refresh"]);
    assert!(app.server.state().logouts.is_empty());
    assert_eq!(accounts_on_disk(&app), 0);
    assert_eq!(app.heard.named("logged_out").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_logout_on_a_lost_connection_signs_out_here_at_once() {
    let app = App::start("logout-unreachable").await;
    app.login("alice").await;
    app.server
        .state()
        .failures
        .push(("/logout", Route::hang_up()));

    app.manager.logout(&app.issued()).await;

    assert_eq!(session_requests(&app), ["/logout"]);
    assert!(app.server.state().logouts.is_empty());
    assert_eq!(accounts_on_disk(&app), 0);
    assert_eq!(app.heard.named("logged_out").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_logout_waits_out_a_rate_limit_to_reach_the_server() {
    let app = App::start("logout-rate-limited").await;
    app.login("alice").await;
    let limited = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": 1 }),
    );
    app.server.state().failures.push(("/logout", limited));

    app.manager.logout(&app.issued()).await;

    assert_eq!(app.server.state().logouts.len(), 1);
    assert_eq!(accounts_on_disk(&app), 0);
}

/// Queued work and everything else that could reach the server has to be
/// over when it hears of the logout, with the account still there to refresh.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_server_hears_nothing_but_the_logout_once_the_account_is_leaving() {
    let app = Arc::new(App::start("logout-alone").await);
    let account = app.login("alice").await;
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    session.sync.until_connected().await;
    let member = json!({
        "type": "m.room.member",
        "state_key": ALICE,
        "sender": ALICE,
        "event_id": "$alice",
        "origin_server_ts": 1,
        "content": { "membership": "join" },
    });
    app.sync_rooms(json!({ ROOM: { "initial": true, "required_state": [member] } }))
        .await;
    let held = HeldAnswers::default();
    let answer = Route::ok(json!({})).held_by(&held);
    app.server.state().failures.push(("/logout", answer));

    let logging_out = Arc::clone(&app);
    let logout =
        tokio::spawn(async move { logging_out.manager.logout(&logging_out.issued()).await });
    held.until_arrived().await;

    assert!(!session.sync.is_connected());
    assert_eq!(account.tasks().running_tasks(), 0);
    assert!(!account.session_tasks().is_ended());
    assert!(app.issued().account().is_err());
    assert_eq!(accounts_on_disk(&app), 1);
    assert!(app.heard.named("logged_out").is_empty());

    let messages = RoomMessages::new(session.clone());
    let target = SendTarget::room(must_room_id());
    let queued = messages.send_text(&target, text("too late"), None).await;
    assert!(queued.is_ok(), "{queued:?}");
    let whoami = session.net.send(whoami::v3::Request::new()).await;
    assert!(matches!(whoami, Err(NetError::NotSignedIn)), "{whoami:?}");
    held.release();
    assert!(logout.await.is_ok());

    assert_eq!(app.server.requests.count("/send/"), 0);
    assert_eq!(app.server.requests.count("/whoami"), 0);
    assert!(account.session_tasks().is_ended());
    assert_eq!(accounts_on_disk(&app), 0);
}

/// The answer to the refresh comes in after the logout looked for the token
/// to revoke: the one to end is the one it stored.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_oauth_logout_revokes_the_token_of_a_refresh_under_way() {
    let (app, access_token) = app_with_tokens("logout-oauth-refresh", |stored| {
        stored.session = StoredAuthSession::OAuth {
            client_id: "client".to_owned(),
            user_session: stored.session.user_session().clone(),
        };
    })
    .await;
    let app = Arc::new(app);
    let base = app.server.url.trim_end_matches('/').to_owned();
    let metadata = json!({
        "issuer": format!("{base}/"),
        "authorization_endpoint": format!("{base}/authorize"),
        "token_endpoint": format!("{base}/oauth2/token"),
        "revocation_endpoint": format!("{base}/oauth2/revoke"),
        "registration_endpoint": format!("{base}/oauth2/registration"),
        "response_types_supported": ["code"],
        "response_modes_supported": ["query", "fragment"],
        "grant_types_supported": ["authorization_code", "refresh_token"],
        "code_challenge_methods_supported": ["S256"],
    });
    let held = HeldAnswers::default();
    let fresh_token = format!("{access_token}-fresh");
    let refreshed = json!({
        "access_token": fresh_token,
        "token_type": "Bearer",
        "refresh_token": "second-refresh-token",
    });
    app.server.state().failures.extend([
        ("auth_metadata", Route::ok(metadata.clone())),
        ("auth_metadata", Route::ok(metadata)),
        ("/oauth2/token", Route::ok(refreshed).held_by(&held)),
        ("/oauth2/revoke", Route::ok(json!({}))),
    ]);
    let account = app.foreground();
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let net = session.net.clone();
    let refreshing = tokio::spawn(async move { net.refresh_access_token().await });
    held.until_arrived().await;

    let logging_out = Arc::clone(&app);
    let logout =
        tokio::spawn(async move { logging_out.manager.logout(&logging_out.issued()).await });
    account.tasks().token().cancelled().await;
    held.release();

    assert!(matches!(refreshing.await, Ok(Ok(()))));
    assert!(logout.await.is_ok());
    let revoked = app.server.requests.text_body("/oauth2/revoke");
    let Some(revoked) = revoked else {
        panic!("nothing was revoked");
    };
    let form: Vec<(String, String)> = url::form_urlencoded::parse(revoked.as_bytes())
        .into_owned()
        .collect();
    assert!(
        form.contains(&("token".to_owned(), fresh_token)),
        "{form:?}"
    );
    assert_eq!(accounts_on_disk(&app), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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

/// Bob in front, and Alice waiting for a new login.
async fn app_with_alice_waiting_for_sign_in(name: &str) -> (App, layout::AccountDir) {
    let app = App::start(name).await;
    let waiting = app.login("alice").await.dir().clone();
    app.login("bob").await;
    let marked = waiting.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");
    (app, waiting)
}

fn signing_in_again_as_alice(app: &App) -> PasswordLogin {
    let mut login = app.password_login("alice");
    login.expected_user_id = Some(ALICE.to_owned());
    login
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn signing_in_again_to_an_account_removed_meanwhile_does_not_bring_it_back() {
    let (app, waiting) = app_with_alice_waiting_for_sign_in("sign-in-again-removed").await;
    let bob = app.foreground();
    let held = app.server.requests.hold("POST /_matrix/client/v3/login");

    let issued = app.issued();
    let login = signing_in_again_as_alice(&app);
    let signing_in = app.manager.password_login(&issued, login);
    let removing = async {
        held.until_arrived().await;
        let id = waiting.id().unwrap_or_default();
        let removed = app.manager.remove_account(&app.issued(), id).await;
        assert!(removed.is_ok(), "{removed:?}");
        held.release();
    };
    let (signed_in, ()) = tokio::join!(signing_in, removing);

    assert_eq!(code(signed_in), Some(ErrorCode::NotFound));
    assert!(Arc::ptr_eq(&app.foreground(), &bob));
    assert_eq!(layout::account_dirs(&app.dir), [bob.dir().clone()]);
    assert_eq!(app.server.state().logouts, ["DEVICE3"]);
    assert_eq!(stores_open_at_removal(), [] as [PathBuf; 0]);
}

fn stores_open_at_removal() -> Vec<PathBuf> {
    crate::testing::scope::part::<StoresOpenAtRemoval>().all()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn removing_an_account_whose_start_is_opening_its_state_store_leaves_nothing_of_it() {
    let app = App::start("remove-while-opening").await;
    let alice = app.login("alice").await.dir().clone();
    let native = alice.native().display().to_string();
    let opening = pause::arm_of(OPENING_THE_STATE_STORE, native.clone());
    let settled = pause::arm_of(STATE_STORE_SETTLED, native);
    settled.release();
    let bob = app.login("bob").await;
    opening.until_arrived().await;
    let marked = alice.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");

    let issued = app.issued();
    let id = alice.id().unwrap_or_default();
    let removing = app.manager.remove_account(&issued, id);
    let releasing = async { opening.release() };
    let (removed, ()) = tokio::join!(removing, releasing);

    assert!(removed.is_ok(), "{removed:?}");
    assert!(settled.has_arrived());
    assert_eq!(layout::account_dirs(&app.dir), [bob.dir().clone()]);
    assert_eq!(stores_open_at_removal(), [] as [PathBuf; 0]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn removing_an_account_whose_start_waits_for_the_crypto_lease_leaves_nothing_of_it() {
    let (app, alice, bob) = alice_and_bob("remove-while-waiting-for-lease").await;
    let (server, dir) = app.stop().await;
    lease_as_another_process(&alice.store(), LONGER_THAN_ANY_TEST_MS).await;
    let refused = pause::arm("crypto.lease.refused");
    let app = started_again(server, dir).await;
    refused.until_arrived().await;

    let removed = remove_signed_out(&app, &alice).await;

    assert!(removed.is_ok(), "{removed:?}");
    assert_eq!(layout::account_dirs(&app.dir), [bob]);
    assert_eq!(stores_open_at_removal(), [] as [PathBuf; 0]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_start_called_off_once_it_has_its_crypto_lease_opens_nothing_more() {
    let (app, alice, bob) = alice_and_bob("call-off-after-crypto").await;
    let (server, dir) = app.stop().await;
    let driven = pause::arm_of(CRYPTO_DRIVEN, alice.path().display().to_string());
    let opening = pause::arm_of(
        OPENING_THE_STATE_STORE,
        alice.native().display().to_string(),
    );
    opening.release();
    let app = started_again(server, dir).await;
    driven.until_arrived().await;

    let removed = remove_signed_out(&app, &alice).await;

    assert!(removed.is_ok(), "{removed:?}");
    assert!(!opening.has_arrived());
    assert_eq!(layout::account_dirs(&app.dir), [bob]);
    assert_eq!(stores_open_at_removal(), [] as [PathBuf; 0]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_start_called_off_once_its_state_store_is_open_closes_it_and_goes_no_further() {
    let (app, alice, bob) = alice_and_bob("call-off-after-state-store").await;
    let (server, dir) = app.stop().await;
    let opened = pause::arm_of(STATE_STORE_OPENED, alice.path().display().to_string());
    let session = pause::arm_of(SESSION_OPENED, alice.path().display().to_string());
    session.release();
    let app = started_again(server, dir).await;
    opened.until_arrived().await;

    let removed = remove_signed_out(&app, &alice).await;

    assert!(removed.is_ok(), "{removed:?}");
    assert!(!session.has_arrived());
    assert_eq!(layout::account_dirs(&app.dir), [bob]);
    assert_eq!(stores_open_at_removal(), [] as [PathBuf; 0]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_start_that_fails_on_an_open_state_store_closes_it() {
    let (app, alice, _bob) = alice_and_bob("fail-on-state-store").await;
    let (server, dir) = app.stop().await;
    pause::fail_next_of(OPENING_THE_ROOMS, alice.path().display().to_string());

    let app = started_again(server, dir).await;
    app.manager.background_start_finished(&alice).await;

    let left_open = OpenStores::of_this_scope().under(alice.path());
    assert_eq!(left_open, [] as [PathBuf; 0]);
    let accounts = app.manager.accounts();
    assert!(accounts.iter().all(|account| account.dir() != &alice));
}

/// Bob in front of Alice, whose start the app does behind him.
async fn alice_and_bob(test: &str) -> (App, AccountDir, AccountDir) {
    let app = App::start(test).await;
    let alice = app.login("alice").await.dir().clone();
    let bob = app.login("bob").await.dir().clone();
    app.manager.background_start_finished(&alice).await;
    (app, alice, bob)
}

async fn started_again(server: TestServer, dir: ScratchDir) -> App {
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    App::on(server, dir, runtime, ender).await
}

/// Removing an account that is signed in takes a sign-out at the server
/// first, which these tests are not about.
async fn remove_signed_out(app: &App, account: &AccountDir) -> Result<(), OpError> {
    let marked = account.set_needs_sign_in(true);
    assert!(marked.is_ok(), "{marked:?}");
    let id = account.id().unwrap_or_default();
    app.manager.remove_account(&app.issued(), id).await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn signing_in_again_brings_back_the_account_that_waits_for_it() {
    let (app, waiting) = app_with_alice_waiting_for_sign_in("sign-in-again-waiting").await;

    let login = signing_in_again_as_alice(&app);
    let signed_in = app.manager.password_login(&app.issued(), login).await;

    assert!(signed_in.is_ok(), "{signed_in:?}");
    let account = app.foreground();
    assert_eq!(account.dir().card().user_id.as_deref(), Some(ALICE));
    assert!(!waiting.is_signed_in());
    assert_eq!(accounts_on_disk(&app), 2);
}

/// Fails to bring up what a login stored.
struct FailingRestore;

impl AccountRuntime for FailingRestore {
    fn restore<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>> {
        Box::pin(std::future::ready(Err(OpError::new(
            ErrorCode::Unknown,
            "scripted",
        ))))
    }

    fn run<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, Result<(), OpError>> {
        Box::pin(std::future::ready(Ok(())))
    }

    fn caught_up<'a>(&'a self, _account: &'a Arc<Account>) -> BoxFuture<'a, ()> {
        Box::pin(std::future::pending())
    }

    fn wind_down<'a>(
        &'a self,
        _account: &'a Arc<Account>,
    ) -> BoxFuture<'a, Option<meteor_dto::AccountUnreadData>> {
        Box::pin(std::future::pending())
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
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

#[tokio::test(crate = "crate::testing::scoped")]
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
