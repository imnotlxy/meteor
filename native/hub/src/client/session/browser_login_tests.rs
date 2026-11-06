//! Browser logins against a server that goes as far as handing out the
//! authorization URL: what happens to an attempt that was given up, replaced
//! or answered with something else than it asked for.

use super::browser_login::{
    complete_browser_login, oauth_abort_login, oauth_complete_from_redirect, oauth_login,
    sso_login, sso_provider_icon,
};
use super::{MAIN_SESSION_TESTS, configure_app_data_dir, login, probe_login_types};
use crate::client::session::registry;
use crate::client::testing::{
    homeserver::{Requests, Route, plain_http_server, scripted_server_holding},
    scratch_dir,
};
use crate::dto::{BrowserLoginPage, BrowserLoginUrl};
use crate::error::ErrorCode;
use crate::ffi::events::posted_events_for_tests;
use serde_json::{Value, json};
use std::{
    path::Path,
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::watch,
    task::JoinHandle,
};

fn page() -> BrowserLoginPage {
    BrowserLoginPage {
        finishing_title: "Almost there".to_owned(),
        success_title: "Signed in".to_owned(),
        success_message: "Close this tab".to_owned(),
        failure_title: "Not signed in".to_owned(),
        failure_message: "Try again".to_owned(),
    }
}

/// Answers what starting an OAuth login and a password login take. Token
/// requests fail, so that a redirect that gets through shows in the log
/// without the test having to run a whole account.
async fn oauth_server() -> (String, Requests) {
    let (_, never_waited_on) = watch::channel(true);
    let refused = || Route {
        status: "400 Bad Request",
        body: json!({ "error": "invalid_grant" }).to_string(),
        delay: Duration::ZERO,
    };
    scripted_oauth_server("", never_waited_on, refused).await
}

/// A server whose token endpoint hands out a session, once `released`.
async fn oauth_server_holding_tokens(released: watch::Receiver<bool>) -> (String, Requests) {
    let tokens = || {
        Route::ok(json!({
            "access_token": "access",
            "refresh_token": "refresh",
            "token_type": "Bearer",
            "expires_in": 3600,
        }))
    };
    scripted_oauth_server("/oauth2/token", released, tokens).await
}

async fn scripted_oauth_server(
    held: &'static str,
    released: watch::Receiver<bool>,
    token_answer: impl Fn() -> Route + Send + Sync + 'static,
) -> (String, Requests) {
    let base: Arc<OnceLock<String>> = Arc::default();
    let own_base = base.clone();
    let (url, requests) = scripted_server_holding(held, released, move |line, _| {
        let base = own_base.get().map_or("", String::as_str);
        if line.contains("/_matrix/client/versions") {
            return Route::ok(json!({
                "versions": ["v1.15"],
                "unstable_features": { "org.matrix.simplified_msc3575": true },
            }));
        }
        if line.contains("auth_metadata") {
            return Route::ok(json!({
                "issuer": format!("{base}/"),
                "authorization_endpoint": format!("{base}/authorize"),
                "token_endpoint": format!("{base}/oauth2/token"),
                "revocation_endpoint": format!("{base}/oauth2/revoke"),
                "registration_endpoint": format!("{base}/oauth2/registration"),
                "response_types_supported": ["code"],
                "response_modes_supported": ["query", "fragment"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
            }));
        }
        if line.contains("/oauth2/registration") {
            return Route {
                status: "201 Created",
                body: json!({ "client_id": "meteor" }).to_string(),
                delay: Duration::ZERO,
            };
        }
        if line.contains("/oauth2/token") {
            return token_answer();
        }
        if line.contains("/oauth2/revoke") {
            return Route::ok(json!({}));
        }
        if line.contains("/account/whoami") {
            return Route::ok(json!({ "user_id": "@me:localhost", "device_id": "DEVICE" }));
        }
        Route {
            status: "404 Not Found",
            body: json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }).to_string(),
            delay: Duration::ZERO,
        }
    })
    .await;
    let _ = base.set(url.trim_end_matches('/').to_owned());
    (url, requests)
}

async fn started_login(homeserver: &str) -> BrowserLoginUrl {
    match oauth_login(homeserver.to_owned(), None, page()).await {
        Ok(url) => url,
        Err(error) => panic!("starting the login failed: {error:?}"),
    }
}

fn query_value(url: &url::Url, name: &str) -> String {
    match url.query_pairs().find(|(key, _)| key == name) {
        Some((_, value)) => value.into_owned(),
        None => panic!("{url} has no {name}"),
    }
}

/// Where the browser would be sent back to for `login`, with `query`.
fn redirect_of(login: &BrowserLoginUrl, query: &str) -> url::Url {
    let auth_url = match url::Url::parse(&login.auth_url) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    };
    let redirect = format!(
        "{}?state={}&{query}",
        query_value(&auth_url, "redirect_uri"),
        query_value(&auth_url, "state"),
    );
    match url::Url::parse(&redirect) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    }
}

fn account_dirs(app: &Path) -> usize {
    std::fs::read_dir(app.join("accounts")).map_or(0, |dirs| dirs.flatten().count())
}

/// Brings `login` back from the browser, up to the token request it then
/// waits on.
async fn begin_exchange(
    login: &BrowserLoginUrl,
    requests: &Requests,
) -> JoinHandle<Option<crate::error::HubResult<()>>> {
    let exchange = tokio::spawn(complete_browser_login(
        login.attempt,
        redirect_of(login, "code=code"),
    ));
    while !requests.has("/oauth2/token") {
        tokio::task::yield_now().await;
    }
    exchange
}

async fn outcome_of(
    exchange: JoinHandle<Option<crate::error::HubResult<()>>>,
) -> Option<crate::error::HubResult<()>> {
    match exchange.await {
        Ok(outcome) => outcome,
        Err(error) => panic!("the exchange panicked: {error}"),
    }
}

async fn can_connect(url: &url::Url) -> bool {
    let (Some(host), Some(port)) = (url.host_str(), url.port()) else {
        panic!("{url} has no address");
    };
    TcpStream::connect((host, port)).await.is_ok()
}

#[tokio::test]
async fn an_aborted_attempt_stops_listening_and_its_redirect_reaches_nothing() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-abort");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, requests) = oauth_server().await;
    let login = started_login(&homeserver).await;
    let redirect = redirect_of(&login, "code=code");
    assert!(can_connect(&redirect).await);

    oauth_abort_login(login.attempt).await;
    let outcome = complete_browser_login(login.attempt, redirect.clone()).await;

    assert_eq!(outcome, None);
    assert!(!requests.has("/oauth2/token"));
    assert_eq!(registry::pending_browser_login_id(), None);
    assert_eq!(account_dirs(&app), 0);
    while can_connect(&redirect).await {
        tokio::task::yield_now().await;
    }
}

#[tokio::test]
async fn aborting_an_old_attempt_leaves_the_one_that_replaced_it() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-abort-old");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, _) = oauth_server().await;
    let replaced = started_login(&homeserver).await;
    let current = started_login(&homeserver).await;

    oauth_abort_login(replaced.attempt).await;

    assert_eq!(registry::pending_browser_login_id(), Some(current.attempt));
    assert!(can_connect(&redirect_of(&current, "code=code")).await);
    assert!(!can_connect(&redirect_of(&replaced, "code=code")).await);
    oauth_abort_login(current.attempt).await;
}

#[tokio::test]
async fn a_webview_redirect_of_a_replaced_attempt_leaves_the_current_one_alone() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-stale-webview");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, requests) = oauth_server().await;
    let replaced = started_login(&homeserver).await;
    let current = started_login(&homeserver).await;

    let redirect = redirect_of(&replaced, "code=code");
    oauth_complete_from_redirect(replaced.attempt, redirect.to_string()).await;

    assert_eq!(registry::pending_browser_login_id(), Some(current.attempt));
    assert!(!requests.has("/oauth2/token"));
    oauth_abort_login(current.attempt).await;
}

#[tokio::test]
async fn a_redirect_with_a_foreign_state_exchanges_no_code() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-foreign-state");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, requests) = oauth_server().await;
    let login = started_login(&homeserver).await;
    let foreign = match url::Url::parse("http://127.0.0.1:1/callback?code=code&state=other") {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    };

    let outcome = complete_browser_login(login.attempt, foreign).await;

    assert_eq!(
        outcome.and_then(Result::err).map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
    assert!(!requests.has("/oauth2/token"));
    assert_eq!(account_dirs(&app), 0);
}

#[tokio::test]
async fn turning_the_login_down_in_the_browser_is_told_from_a_failure() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-denied");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, requests) = oauth_server().await;
    let login = started_login(&homeserver).await;

    let redirect = redirect_of(&login, "error=access_denied");
    let outcome = complete_browser_login(login.attempt, redirect).await;

    assert_eq!(
        outcome.and_then(Result::err).map(|error| error.code),
        Some(ErrorCode::LoginCancelled)
    );
    assert!(!requests.has("/oauth2/token"));
    assert_eq!(account_dirs(&app), 0);
}

#[tokio::test]
async fn a_refused_code_ends_the_attempt_and_its_directory() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-refused");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, requests) = oauth_server().await;
    let login = started_login(&homeserver).await;

    let redirect = redirect_of(&login, "code=code");
    let outcome = complete_browser_login(login.attempt, redirect).await;

    assert!(matches!(outcome, Some(Err(_))), "{outcome:?}");
    assert!(requests.has("/oauth2/token"));
    assert_eq!(account_dirs(&app), 0);
}

#[tokio::test]
async fn a_failed_password_login_leaves_the_browser_login_waiting() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-password-failed");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, _) = oauth_server().await;
    let browser = started_login(&homeserver).await;

    let password = login(homeserver, "me".to_owned(), "x".to_owned(), None).await;

    assert!(!password.success);
    assert_eq!(registry::pending_browser_login_id(), Some(browser.attempt));
    oauth_abort_login(browser.attempt).await;
}

#[tokio::test]
async fn dart_hears_when_an_attempt_can_no_longer_be_cancelled() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-finishing");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (release, released) = watch::channel(false);
    let (homeserver, requests) = oauth_server_holding_tokens(released).await;
    let login = started_login(&homeserver).await;

    let exchange = begin_exchange(&login, &requests).await;

    assert!(posted_events_for_tests("browser_login_finishing").contains(&json!(login.attempt)));
    oauth_abort_login(login.attempt).await;
    let _ = release.send(true);
    outcome_of(exchange).await;
}

#[tokio::test]
async fn an_abort_crossing_the_exchange_is_not_held_up_and_nothing_gets_installed() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-abort-exchange");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (release, released) = watch::channel(false);
    let (homeserver, requests) = oauth_server_holding_tokens(released).await;
    let login = started_login(&homeserver).await;
    let exchange = begin_exchange(&login, &requests).await;

    oauth_abort_login(login.attempt).await;
    assert!(!exchange.is_finished());

    let _ = release.send(true);
    assert!(outcome_of(exchange).await.is_none());
    assert_eq!(account_dirs(&app), 0);
}

#[tokio::test]
async fn a_login_started_during_an_exchange_outlives_the_one_it_overtook() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("browser-overtaken-exchange");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (release, released) = watch::channel(false);
    let (homeserver, requests) = oauth_server_holding_tokens(released).await;
    let overtaken = started_login(&homeserver).await;
    let exchange = begin_exchange(&overtaken, &requests).await;

    let next = started_login(&homeserver).await;
    let _ = release.send(true);

    assert!(outcome_of(exchange).await.is_none());
    assert_eq!(registry::pending_browser_login_id(), Some(next.attempt));
    assert_eq!(account_dirs(&app), 1);
    oauth_abort_login(next.attempt).await;
}

/// A server that only knows `m.login.sso`, whose `POST /login` answers with
/// `login`.
async fn legacy_sso_server(login: Route) -> (String, Requests) {
    let (_, never_waited_on) = watch::channel(true);
    legacy_sso_server_holding("", never_waited_on, login).await
}

async fn legacy_sso_server_holding(
    held: &'static str,
    released: watch::Receiver<bool>,
    login: Route,
) -> (String, Requests) {
    let login = Arc::new(login);
    scripted_server_holding(held, released, move |line, _| {
        if line.contains("/_matrix/client/versions") {
            return Route::ok(json!({
                "versions": ["v1.11"],
                "unstable_features": { "org.matrix.simplified_msc3575": true },
            }));
        }
        if line.starts_with("GET") && line.contains("/login") {
            return Route::ok(json!({ "flows": [{
                "type": "m.login.sso",
                "identity_providers": [
                    { "id": "rocket", "name": "Rocket ID", "icon": "mxc://localhost/rocket" },
                    { "id": "probe", "name": "Probe Pass" },
                ],
            }]}));
        }
        if line.starts_with("POST") && line.contains("/login") {
            return Route {
                status: login.status,
                body: login.body.clone(),
                delay: login.delay,
            };
        }
        if line.starts_with("POST") && line.contains("/logout") {
            return Route::ok(json!({}));
        }
        Route {
            status: "404 Not Found",
            body: json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }).to_string(),
            delay: Duration::ZERO,
        }
    })
    .await
}

fn refusal(status: &'static str, errcode: &str) -> Route {
    Route {
        status,
        body: json!({ "errcode": errcode, "error": "free text" }).to_string(),
        delay: Duration::ZERO,
    }
}

async fn started_sso_login(homeserver: &str) -> BrowserLoginUrl {
    match sso_login(
        homeserver.to_owned(),
        Some("rocket".to_owned()),
        None,
        page(),
    )
    .await
    {
        Ok(url) => url,
        Err(error) => panic!("starting the login failed: {error:?}"),
    }
}

/// Where the server sends the browser back to: the URL the login asked for
/// with `query` added.
fn sso_redirect_of(login: &BrowserLoginUrl, query: &str) -> url::Url {
    let auth_url = match url::Url::parse(&login.auth_url) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    };
    match url::Url::parse(&format!(
        "{}&{query}",
        query_value(&auth_url, "redirectUrl")
    )) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    }
}

fn token_login(requests: &Requests) -> Option<Value> {
    requests
        .json_bodies("/login")
        .into_iter()
        .find(|body| body["type"] == "m.login.token")
}

#[tokio::test]
async fn the_probe_tells_a_server_with_only_legacy_sso_from_one_with_oauth() {
    let (legacy, _) = legacy_sso_server(Route::ok(json!({}))).await;

    let probed = probe_login_types(legacy).await;

    assert!(probed.supports_sso);
    assert!(!probed.supports_oauth);
    let providers: Vec<_> = probed
        .sso_identity_providers
        .iter()
        .map(|provider| (provider.id.as_str(), provider.icon.as_deref()))
        .collect();
    assert_eq!(
        providers,
        [("rocket", Some("mxc://localhost/rocket")), ("probe", None)]
    );
}

#[tokio::test]
async fn a_legacy_login_goes_to_the_chosen_provider_and_comes_back_with_a_state() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("sso-url");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, _) = legacy_sso_server(Route::ok(json!({}))).await;

    let login = started_sso_login(&homeserver).await;

    let auth_url = match url::Url::parse(&login.auth_url) {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    };
    assert!(
        auth_url.path().ends_with("/login/sso/redirect/rocket"),
        "{auth_url}"
    );
    let back = sso_redirect_of(&login, "loginToken=token");
    assert_eq!(back.path(), "/callback");
    assert!(!query_value(&back, "state").is_empty());
    assert!(can_connect(&back).await);
    oauth_abort_login(login.attempt).await;
}

#[tokio::test]
async fn a_legacy_redirect_without_a_token_sends_nothing_to_the_server() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("sso-no-token");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, requests) = legacy_sso_server(Route::ok(json!({}))).await;
    let login = started_sso_login(&homeserver).await;

    let redirect = sso_redirect_of(&login, "nothing=here");
    let outcome = complete_browser_login(login.attempt, redirect).await;

    assert_eq!(
        outcome.and_then(Result::err).map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
    assert_eq!(token_login(&requests), None);
    assert_eq!(account_dirs(&app), 0);
}

#[tokio::test]
async fn a_legacy_token_of_a_foreign_state_is_not_spent() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("sso-foreign-state");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, requests) = legacy_sso_server(Route::ok(json!({}))).await;
    let login = started_sso_login(&homeserver).await;
    let foreign = match url::Url::parse("http://127.0.0.1:1/callback?state=other&loginToken=token")
    {
        Ok(url) => url,
        Err(error) => panic!("{error}"),
    };

    let outcome = complete_browser_login(login.attempt, foreign).await;

    assert!(matches!(outcome, Some(Err(_))), "{outcome:?}");
    assert_eq!(token_login(&requests), None);
}

#[tokio::test]
async fn a_refused_legacy_token_is_told_apart_and_no_matter_of_a_password() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("sso-refused");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    for (errcode, expected) in [
        ("M_FORBIDDEN", ErrorCode::Forbidden),
        ("M_USER_DEACTIVATED", ErrorCode::UserDeactivated),
    ] {
        let (homeserver, requests) = legacy_sso_server(refusal("403 Forbidden", errcode)).await;
        let login = started_sso_login(&homeserver).await;

        let redirect = sso_redirect_of(&login, "loginToken=token");
        let outcome = complete_browser_login(login.attempt, redirect).await;

        assert_eq!(
            outcome.and_then(Result::err).map(|error| error.code),
            Some(expected),
            "{errcode}"
        );
        let Some(sent) = token_login(&requests) else {
            panic!("no token login reached the server");
        };
        assert_eq!(sent["token"], "token");
        assert_eq!(sent.get("refresh_token"), None);
        assert_eq!(account_dirs(&app), 0);
    }
}

#[tokio::test]
async fn a_legacy_login_refuses_a_refresh_token_like_a_password_login() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("sso-refresh-token");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (homeserver, requests) = legacy_sso_server(Route::ok(json!({
        "user_id": "@me:localhost",
        "access_token": "access",
        "device_id": "DEVICE",
        "refresh_token": "unasked-for",
    })))
    .await;
    let login = started_sso_login(&homeserver).await;

    let redirect = sso_redirect_of(&login, "loginToken=token");
    let outcome = complete_browser_login(login.attempt, redirect).await;

    assert_eq!(
        outcome.and_then(Result::err).map(|error| error.code),
        Some(ErrorCode::RefreshTokensRequired)
    );
    assert!(requests.has("/logout"));
    assert_eq!(account_dirs(&app), 0);
}

#[tokio::test]
async fn a_provider_icon_comes_from_the_unauthenticated_media_api() {
    let server = plain_http_server(|line| {
        if line.contains("/_matrix/media/v3/download/localhost/rocket") {
            ("200 OK", "icon".to_owned())
        } else {
            ("404 Not Found", String::new())
        }
    })
    .await;

    let found = sso_provider_icon(server.clone(), "mxc://localhost/rocket".to_owned()).await;
    let missing = sso_provider_icon(server.clone(), "mxc://localhost/other".to_owned()).await;
    let no_mxc = sso_provider_icon(server, "https://example.org/icon".to_owned()).await;

    assert_eq!(found, Some(b"icon".to_vec()));
    assert_eq!(missing, None);
    assert_eq!(no_mxc, None);
}

/// Sends `head` and then `body` for as long as anyone reads it, and with an
/// empty `body` keeps the response open.
async fn endless_response(head: &'static str, body: Vec<u8>) -> String {
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding failed: {error}"),
    };
    let address = match listener.local_addr() {
        Ok(address) => address,
        Err(error) => panic!("no address: {error}"),
    };
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let body = body.clone();
            tokio::spawn(async move {
                let mut request = [0; 2048];
                let _ = stream.read(&mut request).await;
                let _ = stream.write_all(head.as_bytes()).await;
                while !body.is_empty() && stream.write_all(&body).await.is_ok() {}
                // No body at all: left waiting by a client that reads on.
                let _ = stream.read(&mut request).await;
            });
        }
    });
    format!("http://{address}/")
}

#[tokio::test]
async fn a_provider_icon_without_a_length_is_dropped_as_soon_as_it_is_too_big() {
    let server = endless_response(
        "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
        vec![0; 65536],
    )
    .await;

    let icon = sso_provider_icon(server, "mxc://localhost/rocket".to_owned()).await;

    assert_eq!(icon, None);
}

#[tokio::test]
async fn a_provider_icon_with_too_big_a_length_is_not_read_at_all() {
    let server = endless_response(
        "HTTP/1.1 200 OK\r\nContent-Length: 1048577\r\nConnection: close\r\n\r\n",
        Vec::new(),
    )
    .await;

    let icon = sso_provider_icon(server, "mxc://localhost/rocket".to_owned()).await;

    assert_eq!(icon, None);
}

#[tokio::test]
async fn a_legacy_login_given_up_during_its_exchange_leaves_no_session_on_the_server() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let app = scratch_dir("legacy-abort-exchange");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (release, released) = watch::channel(false);
    let signed_in = Route::ok(json!({
        "user_id": "@me:localhost",
        "access_token": "access",
        "device_id": "DEVICE",
    }));
    let (homeserver, requests) =
        legacy_sso_server_holding("POST /_matrix/client/v3/login", released, signed_in).await;
    let login = started_sso_login(&homeserver).await;
    let exchange = tokio::spawn(complete_browser_login(
        login.attempt,
        sso_redirect_of(&login, "loginToken=token"),
    ));
    while token_login(&requests).is_none() {
        tokio::task::yield_now().await;
    }
    assert!(posted_events_for_tests("browser_login_finishing").contains(&json!(login.attempt)));

    oauth_abort_login(login.attempt).await;
    let _ = release.send(true);

    assert!(outcome_of(exchange).await.is_none());
    assert!(requests.has("/logout"));
    assert_eq!(account_dirs(&app), 0);
}
