//! Password logins hold no refresh token, as the SDK has no cross-process lock
//! for refreshing them: they don't ask for one and refuse a server that hands
//! one out anyway.

use super::{
    configure_app_data_dir, password_login, password_login_to_new_account,
    signed_in_password_client, start_password_account,
};
use crate::client::session::layout;
use crate::client::testing::{
    homeserver::{Requests, Route, scripted_server, scripted_server_holding},
    scratch_dir,
};
use crate::error::ErrorCode;
use matrix_sdk::Client;
use serde_json::{Value, json};
use tokio::sync::watch;

fn login_server_answer(line: &str, login: &Value) -> Route {
    if line.contains("/_matrix/client/versions") {
        return Route::ok(json!({
            "versions": ["v1.11"],
            "unstable_features": { "org.matrix.simplified_msc3575": true },
        }));
    }
    if line.starts_with("POST") && line.contains("/login") {
        return Route::ok(login.clone());
    }
    if line.starts_with("POST") && line.contains("/logout") {
        return Route::ok(json!({}));
    }
    Route {
        status: "404 Not Found",
        body: json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }).to_string(),
        delay: std::time::Duration::ZERO,
    }
}

async fn login_server(login: Value) -> (String, Requests) {
    scripted_server(move |line, _| login_server_answer(line, &login)).await
}

fn successful_login() -> Value {
    json!({ "user_id": "@me:localhost", "access_token": "access", "device_id": "DEVICE" })
}

#[tokio::test]
async fn a_password_login_asks_for_no_refresh_token() {
    let (homeserver, requests) = login_server(successful_login()).await;
    let client = match Client::builder().homeserver_url(&homeserver).build().await {
        Ok(client) => client,
        Err(error) => panic!("building the client failed: {error:?}"),
    };

    let login = password_login(&client, "me", "password", None).await;

    assert!(login.is_ok(), "{login:?}");
    let Some(body) = requests.json_body("/login") else {
        panic!("no login request reached the server");
    };
    assert_eq!(body["type"], "m.login.password");
    assert_eq!(body.get("refresh_token"), None);
}

#[tokio::test]
async fn a_server_insisting_on_refresh_tokens_gets_its_new_session_signed_out() {
    let app = scratch_dir("refresh-token-refused");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let mut login = successful_login();
    login["refresh_token"] = json!("unasked-for");
    let (homeserver, requests) = login_server(login).await;

    let result = password_login_to_new_account(
        homeserver,
        "me".to_owned(),
        "password".to_owned(),
        None,
        None,
    )
    .await;

    match result {
        Err(error) => assert_eq!(error.code, ErrorCode::RefreshTokensRequired),
        Ok(()) => panic!("the login went on with a refresh token"),
    }
    let logouts = requests
        .beyond_sync()
        .into_iter()
        .filter(|line| line.starts_with("POST") && line.contains("/logout"))
        .count();
    assert_eq!(logouts, 1);
    assert!(layout::signed_in_account_dirs(&app).is_empty());
}

/// The server takes back the access token of the login right away, so that
/// everything sent after it would have a reason to refresh.
fn revoking_server_answer(line: &str) -> Route {
    if line.contains("/_matrix/client/versions") {
        return login_server_answer(line, &json!({}));
    }
    if line.starts_with("POST") && line.contains("/login") {
        return Route::ok(json!({
            "user_id": "@me:localhost",
            "access_token": "access",
            "device_id": "DEVICE",
            "refresh_token": "unasked-for",
        }));
    }
    if line.contains("/refresh") {
        return Route::ok(json!({
            "access_token": "refreshed",
            "refresh_token": "next",
            "expires_in_ms": 300_000,
        }));
    }
    Route {
        status: "401 Unauthorized",
        body: json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone", "soft_logout": true })
            .to_string(),
        delay: std::time::Duration::ZERO,
    }
}

#[tokio::test]
async fn a_refused_login_refreshes_nothing_and_leaves_no_session_behind() {
    let app = scratch_dir("refused-login-refresh");
    configure_app_data_dir(app.to_string_lossy().into_owned()).await;
    let (release_refreshes, refreshes_released) = watch::channel(false);
    let (homeserver, requests) =
        scripted_server_holding("/refresh", refreshes_released, |line, _| {
            revoking_server_answer(line)
        })
        .await;
    let dir = layout::new_login_dir(&app);
    let client =
        match signed_in_password_client(dir.path(), &homeserver, "me", "password", None).await {
            Ok(client) => client,
            Err(error) => panic!("the login failed: {error:?}"),
        };

    let refused = start_password_account(client.clone(), dir, None).await;
    let released = release_refreshes.send(true);
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;

    assert!(released.is_ok(), "{released:?}");
    match refused {
        Err(error) => assert_eq!(error.code, ErrorCode::RefreshTokensRequired),
        Ok(()) => panic!("the login went on with a refresh token"),
    }
    let sent = requests.beyond_sync();
    assert!(
        sent.iter().any(|line| line.contains("/keys/")),
        "encryption setup sent nothing: {sent:?}"
    );
    assert!(sent.iter().any(|line| line.contains("/logout")), "{sent:?}");
    assert!(
        !sent.iter().any(|line| line.contains("/refresh")),
        "{sent:?}"
    );
    assert!(layout::signed_in_account_dirs(&app).is_empty());
}

async fn login_refused_with(status: &'static str, errcode: &str) -> Option<ErrorCode> {
    let refusal = json!({ "errcode": errcode, "error": "free text the app must not read" });
    let (homeserver, _) = scripted_server(move |line, _| {
        if line.starts_with("POST") && line.contains("/login") {
            return Route {
                status,
                body: refusal.to_string(),
                delay: std::time::Duration::ZERO,
            };
        }
        login_server_answer(line, &successful_login())
    })
    .await;
    let client = match Client::builder().homeserver_url(&homeserver).build().await {
        Ok(client) => client,
        Err(error) => panic!("building the client failed: {error:?}"),
    };

    password_login(&client, "me", "password", None)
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
            "429 Too Many Requests",
            "M_LIMIT_EXCEEDED",
            ErrorCode::RateLimited,
        ),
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
