//! A password session that still holds a refresh token is only refreshed by
//! the main app. Goes away with [`super::super::legacy_password_refresh`].

use super::{
    MAIN_PROCESS_LOCK_HOLDER, StoredAuthSession, StoredSession, ensure_data_path_at,
    install_session_persistence_at, main_app_client_builder, read_stored_session_at,
    stored_to_auth_session, with_standalone_client, write_stored_session_at,
};
use crate::client::testing::{
    homeserver::{Requests, Route, scripted_server},
    scratch_dir,
};
use matrix_sdk::{
    Client, SessionMeta, SessionTokens,
    authentication::matrix::MatrixSession,
    ruma::{owned_device_id, owned_user_id, room_id},
};
use serde_json::json;
use std::{path::Path, time::Duration};
use tokio::time::Instant;

const EXPIRED_ACCESS_TOKEN: &str = "expired";
const REFRESHED_ACCESS_TOKEN: &str = "refreshed";

/// Soft logout is what a server answers an expired token with, and what makes
/// Meteor's own check of a rejected session try a refresh. Only `whoami`
/// looks at the token, so that nothing the SDK sends on its own refreshes too.
fn answer(line: &str, access_token: Option<&str>) -> Route {
    let not_found = || Route {
        status: "404 Not Found",
        body: json!({ "errcode": "M_UNRECOGNIZED", "error": "not here" }).to_string(),
        delay: Duration::ZERO,
    };
    if line.contains("/versions") {
        return Route::ok(json!({ "versions": ["v1.11"] }));
    }
    if line.contains("/refresh") {
        return Route::ok(json!({
            "access_token": REFRESHED_ACCESS_TOKEN,
            "refresh_token": "next-refresh",
            "expires_in_ms": 300_000,
        }));
    }
    if !line.contains("/account/whoami") {
        return not_found();
    }
    if access_token == Some(REFRESHED_ACCESS_TOKEN) {
        return Route::ok(json!({ "user_id": "@me:localhost", "device_id": "DEVICE" }));
    }
    Route {
        status: "401 Unauthorized",
        body: json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "expired", "soft_logout": true })
            .to_string(),
        delay: Duration::ZERO,
    }
}

fn expired_session(refresh_token: Option<&str>) -> StoredAuthSession {
    StoredAuthSession::Matrix(MatrixSession {
        meta: SessionMeta {
            user_id: owned_user_id!("@me:localhost"),
            device_id: owned_device_id!("DEVICE"),
        },
        tokens: SessionTokens {
            access_token: EXPIRED_ACCESS_TOKEN.to_owned(),
            refresh_token: refresh_token.map(str::to_owned),
        },
    })
}

async fn stored_expired_session(dir: &Path, refresh_token: Option<&str>) -> Requests {
    let (homeserver, requests) = scripted_server(answer).await;
    let written = write_stored_session_at(
        dir,
        &StoredSession {
            homeserver_url: format!("{homeserver}/"),
            session: expired_session(refresh_token),
            replaced_tokens: None,
        },
    );
    assert!(written.is_ok(), "{written:?}");
    let created = ensure_data_path_at(dir);
    assert!(created.is_ok(), "{created:?}");
    requests
}

async fn whoami(client: &Client) -> Result<(), String> {
    client
        .whoami()
        .await
        .map(|_| ())
        .map_err(|error| error.to_string())
}

async fn push_arriving(dir: &Path) -> Result<(), String> {
    with_standalone_client(
        dir,
        "push",
        room_id!("!room:localhost"),
        Instant::now() + Duration::from_secs(20),
        |client| async move {
            let result = whoami(&client).await;
            client
                .encryption()
                .wait_for_e2ee_initialization_tasks()
                .await;
            result
        },
    )
    .await
}

fn refreshes(requests: &Requests) -> usize {
    requests
        .beyond_sync()
        .iter()
        .filter(|line| line.contains("/refresh"))
        .count()
}

fn stored_access_token(dir: &Path) -> Option<String> {
    read_stored_session_at(dir).map(|stored| stored.session.tokens().access_token.clone())
}

#[tokio::test]
async fn a_push_leaves_refreshing_a_password_session_to_the_main_app() {
    let dir = scratch_dir("legacy-refresh-push");
    let requests = stored_expired_session(&dir, Some("refresh")).await;

    let fetched = push_arriving(&dir).await;

    assert!(fetched.is_err(), "{fetched:?}");
    assert_eq!(refreshes(&requests), 0);
    assert_eq!(
        stored_access_token(&dir).as_deref(),
        Some(EXPIRED_ACCESS_TOKEN)
    );
}

#[tokio::test]
async fn the_main_app_still_refreshes_a_password_session() {
    let dir = scratch_dir("legacy-refresh-main");
    let requests = stored_expired_session(&dir, Some("refresh")).await;
    let Some(stored) = read_stored_session_at(&dir) else {
        panic!("the session was not stored");
    };
    let client = match main_app_client_builder(&dir.join("data"))
        .homeserver_url(&stored.homeserver_url)
        .build()
        .await
    {
        Ok(client) => client,
        Err(error) => panic!("building the client failed: {error:?}"),
    };
    let installed =
        install_session_persistence_at(&client, dir.to_path_buf(), MAIN_PROCESS_LOCK_HOLDER).await;
    assert!(installed.is_ok(), "{installed:?}");
    let restored = client
        .restore_session(stored_to_auth_session(stored.session))
        .await;
    assert!(restored.is_ok(), "{restored:?}");

    let answered = whoami(&client).await;

    assert!(answered.is_ok(), "{answered:?}");
    assert_eq!(refreshes(&requests), 1);
    assert_eq!(
        stored_access_token(&dir).as_deref(),
        Some(REFRESHED_ACCESS_TOKEN)
    );
}

#[tokio::test]
async fn a_password_session_without_a_refresh_token_never_refreshes() {
    let dir = scratch_dir("no-refresh-token");
    let requests = stored_expired_session(&dir, None).await;

    let fetched = push_arriving(&dir).await;

    assert!(fetched.is_err(), "{fetched:?}");
    assert_eq!(refreshes(&requests), 0);
}
