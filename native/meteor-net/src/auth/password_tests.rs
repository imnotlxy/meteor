//! Password logins hold no refresh token: they don't ask for one and refuse a
//! server that hands one out anyway.

use super::{AuthFlow, LoggedIn, platform_name, session_homeserver, validate_login_username};
use crate::{
    error::{NetError, RefreshError},
    file_lock::FileRefreshLock,
    refresh::ProcessRole,
    session::{SessionStore, StoredAuthSession},
    testing::{Requests, Route, scratch_dir, scripted_server},
    transport::Net,
};
use meteor_dto::{ErrorCode, HubResult};
use ruma::api::client::account::whoami;
use serde_json::{Value, json};
use std::sync::Arc;

fn versions() -> Route {
    Route::ok(json!({
        "versions": ["v1.11"],
        "unstable_features": { "org.matrix.simplified_msc3575": true },
    }))
}

fn not_here() -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }),
    )
}

fn login_server_answer(line: &str, login: &Route) -> Route {
    if line.contains("/_matrix/client/versions") {
        return versions();
    }
    if line.starts_with("POST") && line.contains("/login") {
        return login.clone();
    }
    if line.starts_with("POST") && line.contains("/logout") {
        return Route::ok(json!({}));
    }
    not_here()
}

async fn login_server(login: Route) -> (String, Requests) {
    scripted_server(move |line, _, _| login_server_answer(line, &login)).await
}

fn successful_login() -> Value {
    json!({ "user_id": "@me:localhost", "access_token": "access", "device_id": "DEVICE" })
}

async fn logged_in(homeserver: &str, username: &str, password: &str) -> HubResult<LoggedIn> {
    AuthFlow::at(homeserver)?
        .password_login(username, password, None)
        .await
}

#[tokio::test]
async fn a_password_login_asks_for_no_refresh_token() {
    let (homeserver, requests) = login_server(Route::ok(successful_login())).await;

    let login = logged_in(&homeserver, "me", "password").await;

    let Ok(login) = login else {
        panic!("{login:?}");
    };
    assert!(matches!(login.session, StoredAuthSession::Matrix(_)));
    assert_eq!(login.session.tokens().access_token, "access");
    assert_eq!(login.session.meta().user_id, "@me:localhost");
    let Some(body) = requests.json_body("/login") else {
        panic!("no login request reached the server");
    };
    assert_eq!(body["type"], "m.login.password");
    assert_eq!(body.get("refresh_token"), None);
    assert_eq!(
        body["initial_device_display_name"],
        super::device_display_name()
    );
}

#[tokio::test]
async fn a_device_can_be_logged_in_again() {
    let (homeserver, requests) = login_server(Route::ok(successful_login())).await;
    let Ok(flow) = AuthFlow::at(&homeserver) else {
        panic!("no flow");
    };

    let login = flow.password_login("me", "password", Some("OLD")).await;

    assert!(login.is_ok(), "{login:?}");
    assert_eq!(
        requests
            .json_body("/login")
            .map(|body| body["device_id"].clone()),
        Some(json!("OLD"))
    );
}

#[tokio::test]
async fn the_homeserver_a_login_names_is_the_one_kept() {
    let mut answer = successful_login();
    answer["well_known"] = json!({ "m.homeserver": { "base_url": "https://real.example.org/" } });
    let (homeserver, _) = login_server(Route::ok(answer)).await;

    let login = logged_in(&homeserver, "me", "password").await;

    assert_eq!(
        login.map(|login| login.homeserver_url).ok().as_deref(),
        Some("https://real.example.org/")
    );
}

#[test]
fn a_login_over_https_keeps_it_whatever_the_server_names() {
    let at = |address: &str| match url::Url::parse(address) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    };
    let kept = |signed_in_at: &str, named: &str| {
        session_homeserver(&at(signed_in_at), Some(at(named))).to_string()
    };

    assert_eq!(
        kept("https://example.org/", "https://matrix.example.org/"),
        "https://matrix.example.org/"
    );
    assert_eq!(
        kept("https://example.org/", "http://matrix.example.org/"),
        "https://example.org/"
    );
    assert_eq!(
        kept("https://example.org/", "http://127.0.0.1:8008/"),
        "https://example.org/"
    );
    assert_eq!(
        kept("http://127.0.0.1:8008/", "http://localhost:8008/"),
        "http://127.0.0.1:8008/"
    );
    assert_eq!(
        kept("http://127.0.0.1:8008/", "https://matrix.example.org/"),
        "https://matrix.example.org/"
    );
}

/// The login answers on this machine, where nobody is asked about plain
/// HTTP, and names a homeserver elsewhere without HTTPS.
#[tokio::test]
async fn a_login_on_this_machine_keeps_its_session_there_when_named_plain_http_elsewhere() {
    let mut answer = successful_login();
    answer["well_known"] = json!({ "m.homeserver": { "base_url": "http://remote.example/" } });
    let (homeserver, _) = login_server(Route::ok(answer)).await;
    let login = match logged_in(&homeserver, "me", "password").await {
        Ok(login) => login,
        Err(error) => panic!("{error:?}"),
    };
    let dir = scratch_dir("plain-well-known");
    let store = SessionStore::at(dir.to_path_buf());
    let saved = store.save(&login.homeserver_url, login.session.clone());
    assert!(saved.is_ok(), "{saved:?}");
    let Some(stored) = store.read() else {
        panic!("the session was not stored");
    };

    let restored = Net::restore(
        stored,
        store,
        ProcessRole::MainApp,
        Arc::new(FileRefreshLock::at(&dir)),
        crate::AccountTasks::new(),
    );

    assert_eq!(login.homeserver_url, format!("{homeserver}/"));
    assert_eq!(
        restored.map(|net| net.homeserver().to_string()).ok(),
        Some(format!("{homeserver}/"))
    );
}

#[tokio::test]
async fn a_server_insisting_on_refresh_tokens_gets_its_new_session_signed_out() {
    let mut login = successful_login();
    login["refresh_token"] = json!("unasked-for");
    let (homeserver, requests) = login_server(Route::ok(login)).await;

    let result = logged_in(&homeserver, "me", "password").await;

    match result {
        Err(error) => assert_eq!(error.code, ErrorCode::RefreshTokensRequired),
        Ok(login) => panic!("the login went on with a refresh token: {login:?}"),
    }
    assert_eq!(requests.count("POST /_matrix/client/v3/logout"), 1);
    assert!(!requests.has("/refresh"), "{:?}", requests.lines());
}

/// The logout is what a server would answer with a rejected token. The login
/// is no session, so nothing may try to refresh it for that.
#[tokio::test]
async fn a_refused_login_refreshes_nothing() {
    let (homeserver, requests) = scripted_server(|line, _, _| {
        if line.contains("/_matrix/client/versions") {
            return versions();
        }
        if line.starts_with("POST") && line.contains("/login") {
            let mut login = successful_login();
            login["refresh_token"] = json!("unasked-for");
            return Route::ok(login);
        }
        Route::with_status(
            "401 Unauthorized",
            json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone", "soft_logout": true }),
        )
    })
    .await;

    let result = logged_in(&homeserver, "me", "password").await;

    assert_eq!(
        result.err().map(|error| error.code),
        Some(ErrorCode::RefreshTokensRequired)
    );
    assert!(requests.has("/logout"), "{:?}", requests.lines());
    assert!(!requests.has("/refresh"), "{:?}", requests.lines());
}

async fn login_refused_with(status: &'static str, errcode: &str) -> Option<ErrorCode> {
    let refusal = Route::with_status(
        status,
        json!({ "errcode": errcode, "error": "free text the app must not read" }),
    );
    let (homeserver, _) = login_server(refusal).await;

    logged_in(&homeserver, "me", "password")
        .await
        .err()
        .map(|error| error.code)
}

#[tokio::test]
async fn a_refused_login_is_told_apart_by_its_error_code() {
    for (status, errcode, expected) in [
        ("403 Forbidden", "M_FORBIDDEN", ErrorCode::IncorrectPassword),
        (
            "401 Unauthorized",
            "M_UNAUTHORIZED",
            ErrorCode::IncorrectPassword,
        ),
        (
            "403 Forbidden",
            "M_USER_DEACTIVATED",
            ErrorCode::UserDeactivated,
        ),
        ("401 Unauthorized", "M_USER_LOCKED", ErrorCode::UserLocked),
        (
            "403 Forbidden",
            "M_RESOURCE_LIMIT_EXCEEDED",
            ErrorCode::Forbidden,
        ),
    ] {
        assert_eq!(
            login_refused_with(status, errcode).await,
            Some(expected),
            "{errcode}"
        );
    }
}

#[tokio::test]
async fn a_rate_limited_login_says_so_after_one_attempt() {
    let limited = Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "wait", "retry_after_ms": 1 }),
    );
    let (homeserver, requests) = login_server(limited).await;

    let result = logged_in(&homeserver, "me", "password").await;

    assert_eq!(
        result.err().map(|error| error.code),
        Some(ErrorCode::RateLimited)
    );
    assert_eq!(requests.count("POST /_matrix/client/v3/login"), 1);
}

#[tokio::test]
async fn a_redirected_login_takes_no_password_elsewhere() {
    let (elsewhere, followed) = scripted_server(|_, _, _| Route::ok(successful_login())).await;
    let (homeserver, requests) =
        login_server(Route::redirect_to(&format!("{elsewhere}/login"))).await;

    let login = logged_in(&homeserver, "me", "secret").await;

    assert!(login.is_err(), "{login:?}");
    assert!(requests.has("/login"), "{:?}", requests.lines());
    assert_eq!(followed.lines(), Vec::<String>::new());
}

#[tokio::test]
async fn a_server_without_sliding_sync_gets_no_password() {
    let (homeserver, requests) =
        scripted_server(|_, _, _| Route::ok(json!({ "versions": ["v1.11"] }))).await;

    let result = logged_in(&homeserver, "me", "password").await;

    assert_eq!(
        result.err().map(|error| error.code),
        Some(ErrorCode::Unsupported)
    );
    assert!(!requests.has("/login"), "{:?}", requests.lines());
}

const SERVER_NAME: &str = "example.org";
const RIGHT_PASSWORD: &str = "right password";

/// A homeserver named [`SERVER_NAME`] reached at `http://127.0.0.1:PORT`, with
/// one account `me` that only [`RIGHT_PASSWORD`] opens.
async fn delegated_homeserver() -> (String, Requests) {
    scripted_server(|line, _, body| {
        if line.contains("/_matrix/client/versions") {
            return versions();
        }
        if !(line.starts_with("POST") && line.contains("/login")) {
            return not_here();
        }
        let body: Value = serde_json::from_slice(body).unwrap_or_default();
        let identifier = &body["identifier"];
        let user = identifier["user"].as_str().unwrap_or_default();
        let full_user_id = format!("@me:{SERVER_NAME}");
        let known_user = user == "me" || user == full_user_id;
        if identifier["type"] == "m.id.user" && known_user && body["password"] == RIGHT_PASSWORD {
            Route::ok(json!({
                "user_id": full_user_id,
                "access_token": "token",
                "device_id": "DEVICE",
            }))
        } else {
            Route::with_status(
                "403 Forbidden",
                json!({ "errcode": "M_FORBIDDEN", "error": "Invalid username or password" }),
            )
        }
    })
    .await
}

fn identifier_sent(requests: &Requests) -> Option<Value> {
    requests
        .json_body("/login")
        .map(|body| body["identifier"].clone())
}

#[tokio::test]
async fn a_bare_username_logs_in_where_the_server_name_is_not_the_url_host() {
    let (homeserver, requests) = delegated_homeserver().await;

    let login = logged_in(&homeserver, "me", RIGHT_PASSWORD).await;

    let Ok(login) = login else {
        panic!("{login:?}");
    };
    assert_eq!(
        login.session.meta().user_id.as_str(),
        format!("@me:{SERVER_NAME}")
    );
    assert_eq!(
        identifier_sent(&requests),
        Some(json!({ "type": "m.id.user", "user": "me" }))
    );
}

#[tokio::test]
async fn a_full_user_id_logs_in_as_typed() {
    let (homeserver, requests) = delegated_homeserver().await;

    let login = logged_in(&homeserver, "@me:example.org", RIGHT_PASSWORD).await;

    assert!(login.is_ok(), "{login:?}");
    assert_eq!(
        identifier_sent(&requests),
        Some(json!({ "type": "m.id.user", "user": "@me:example.org" }))
    );
}

#[tokio::test]
async fn a_wrong_password_is_reported_as_incorrect() {
    let (homeserver, _) = delegated_homeserver().await;

    let login = logged_in(&homeserver, "me", "wrong password").await;

    assert_eq!(
        login.err().map(|error| error.code),
        Some(ErrorCode::IncorrectPassword)
    );
}

#[test]
fn only_full_user_ids_are_checked_before_logging_in() {
    assert!(validate_login_username("me").is_ok());
    assert!(validate_login_username("@me:example.org").is_ok());
    assert_eq!(
        validate_login_username("@me").err().map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
}

#[test]
fn device_names_spell_platforms_like_their_vendors() {
    assert_eq!(platform_name("linux"), "Linux");
    assert_eq!(platform_name("ios"), "iOS");
    assert_eq!(platform_name("macos"), "macOS");
    assert_eq!(platform_name("freebsd"), "freebsd");
}

/// Needs a homeserver whose server name is not the host it is reached at,
/// like any `mt-hs` instance (server name `localhost`) reached at
/// `http://127.0.0.1:PORT`:
///
/// ```text
/// mt-hs up login                   # prints HS=http://localhost:PORT
/// METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT \
///     cargo nextest run -p meteor-net --run-ignored only -E 'test(/live_/)'
/// mt-hs down login
/// ```
#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER from `mt-hs up`"]
async fn live_bare_username_logs_in_on_a_real_homeserver() {
    let homeserver = match std::env::var("METEOR_TEST_HOMESERVER") {
        Ok(url) => url,
        Err(_) => panic!("set METEOR_TEST_HOMESERVER to a private homeserver from `mt-hs up`"),
    };
    let dir = scratch_dir("bare-username-login");
    let flow = match AuthFlow::discover(&homeserver).await {
        Ok(flow) => flow,
        Err(error) => panic!("{error:?}"),
    };

    let login = match flow.password_login("tpl1", "tpl1-pass", None).await {
        Ok(login) => login,
        Err(error) => panic!("login failed: {}", error.message),
    };
    let store = SessionStore::at(dir.to_path_buf());
    let saved = store.save(&login.homeserver_url, login.session.clone());
    assert!(saved.is_ok(), "{saved:?}");
    let Some(stored) = store.read() else {
        panic!("the session was not stored");
    };
    let lock = Arc::new(FileRefreshLock::at(&dir));
    let net = match Net::restore(
        stored,
        store,
        ProcessRole::MainApp,
        lock,
        crate::AccountTasks::new(),
    ) {
        Ok(net) => net,
        Err(error) => panic!("{error}"),
    };
    let whoami = net.send(whoami::v3::Request::new()).await;
    let signed_out = flow.sign_out(&login).await;
    let after_sign_out = net.send(whoami::v3::Request::new()).await;
    let wrong_password = flow.password_login("tpl1", "wrong password", None).await;

    assert_eq!(login.session.meta().user_id, "@tpl1:localhost");
    assert_eq!(
        whoami
            .map(|answer| answer.user_id.to_string())
            .ok()
            .as_deref(),
        Some("@tpl1:localhost")
    );
    assert!(signed_out.is_ok(), "{signed_out:?}");
    assert!(
        matches!(
            after_sign_out,
            Err(NetError::Refresh(RefreshError::NoRefreshToken))
        ),
        "{after_sign_out:?}"
    );
    assert_eq!(
        wrong_password.err().map(|error| error.code),
        Some(ErrorCode::IncorrectPassword)
    );
}
