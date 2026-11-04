//! The main app and the notification service extension refresh the same
//! session. A process that iOS suspended mid-refresh can resume after the
//! other one refreshed the same token and store tokens the server has since
//! revoked; the session must then go on with the tokens it overwrote.

use super::{
    CLIENT, MAIN_SESSION_TESTS, SESSION_FILE, SESSION_SWITCH, StoredAuthSession, StoredSession,
    adopt_other_stored_tokens_at, main_app_client_builder, persist_client_session_at,
    read_stored_session_at, restore_stored_session_at, running_client, teardown_local_session_at,
    write_stored_session_at,
};
use matrix_sdk::{
    SessionMeta, SessionTokens,
    authentication::{matrix::MatrixSession, oauth::UserSession},
    ruma::{owned_device_id, owned_user_id},
};
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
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
async fn a_write_keeps_the_tokens_it_replaces() {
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
    let second = persist_client_session_at(&dir, &client);
    let after_second = stored_tokens(&dir);
    let _ = std::fs::remove_dir_all(&dir);

    assert!(first.is_ok() && second.is_ok(), "{first:?} {second:?}");
    assert_eq!(
        after_first,
        (
            Some(tokens("stale", "stale-refresh")),
            Some(tokens("fresh", "fresh-refresh"))
        )
    );
    assert_eq!(after_second, (Some(tokens("stale", "stale-refresh")), None));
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

    assert!(adopted);
    assert_eq!(after_adopting, (Some(fresh), None));
    assert!(!adopted_again);
}

#[test]
fn tokens_another_process_stored_are_tried_as_they_are() {
    let dir = scratch_dir("adopt-other-process");
    let ours = tokens("A2", "R2");
    let theirs = tokens("A3", "R3");
    store(
        &dir,
        &oauth_session("http://127.0.0.1:1", theirs.clone(), None),
    );

    let adopted = adopt_other_stored_tokens_at(&dir, &ours);
    let after = stored_tokens(&dir);
    let without_session = adopt_other_stored_tokens_at(&scratch_dir("adopt-nothing"), &ours);
    let _ = std::fs::remove_dir_all(&dir);

    assert!(adopted);
    assert_eq!(after, (Some(theirs), None));
    assert!(!without_session);
}

/// Refresh tokens rotate like in MAS: each one can be used once, and a used
/// one is rejected with `invalid_grant`. Access tokens of rejected refresh
/// tokens are inactive.
#[derive(Default)]
struct AuthServer {
    valid_access: Vec<String>,
    valid_refresh: Vec<String>,
    issued: u32,
    rejected: Vec<String>,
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
        let presented = body
            .split('&')
            .find_map(|pair| pair.strip_prefix("refresh_token="))
            .unwrap_or_default()
            .to_owned();
        let Some(index) = server.valid_refresh.iter().position(|t| *t == presented) else {
            server.rejected.push(presented);
            return ("400 Bad Request", json!({ "error": "invalid_grant" }));
        };
        server.valid_refresh.remove(index);
        server.issued += 1;
        let (access, refresh) = (
            format!("issued-access-{}", server.issued),
            format!("issued-refresh-{}", server.issued),
        );
        server.valid_access.push(access.clone());
        server.valid_refresh.push(refresh.clone());
        return (
            "200 OK",
            json!({
                "access_token": access,
                "token_type": "Bearer",
                "expires_in": 300,
                "refresh_token": refresh,
            }),
        );
    }
    if !bearer.is_some_and(|token| server.valid_access.contains(&token)) {
        return (
            "401 Unauthorized",
            json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "Token is not active", "soft_logout": false }),
        );
    }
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
                let (status, body) = answer(&server, &base, &path, bearer, &body);
                let body = body.to_string();
                let response = format!(
                    "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(response.as_bytes()).await;
            });
        }
    });
    base
}

/// Restores the session stored under `dir` as the app does on launch, then
/// waits until `settled` holds for the main client's current tokens, which
/// are `None` while no session runs.
async fn run_stored_session(dir: &Path, settled: impl Fn(Option<SessionTokens>) -> bool) {
    {
        let _switch = SESSION_SWITCH.lock().await;
        restore_stored_session_at(dir.to_path_buf()).await;
    }
    let started = Instant::now();
    while started.elapsed() < Duration::from_secs(15) {
        let current = running_client().and_then(|client| client.session_tokens());
        if settled(current) && SESSION_SWITCH.try_lock().is_ok() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[tokio::test]
async fn a_session_whose_stale_tokens_were_stored_goes_on_with_the_replaced_ones() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let server = Arc::new(Mutex::new(AuthServer {
        valid_access: vec!["A3".to_owned()],
        valid_refresh: vec!["R3".to_owned()],
        ..AuthServer::default()
    }));
    let base = serve(server.clone()).await;
    let dir = scratch_dir("stale-tokens-stored");
    store(
        &dir,
        &oauth_session(
            &format!("{base}/"),
            tokens("A2", "R2"),
            Some(tokens("A3", "R3")),
        ),
    );

    run_stored_session(&dir, |current| {
        current.is_some_and(|current| current.access_token == "A3")
    })
    .await;
    let current = running_client().and_then(|client| client.session_tokens());
    let answered = match running_client() {
        Some(client) => client.whoami().await.is_ok(),
        None => false,
    };
    let session_file_left = dir.join(SESSION_FILE).exists();
    teardown_local_session_at(dir.clone()).await;
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(current, Some(tokens("A3", "R3")));
    assert!(answered);
    assert!(session_file_left);
    // Requests running at once may each try the same refresh token.
    let mut rejected = server
        .lock()
        .map(|server| server.rejected.clone())
        .unwrap_or_default();
    rejected.dedup();
    assert_eq!(rejected, ["R2"]);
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

    run_stored_session(&dir, |_| !dir.join(SESSION_FILE).exists()).await;
    let still_running = CLIENT.read().await.is_some();
    let session_file_left = dir.join(SESSION_FILE).exists();
    teardown_local_session_at(dir.clone()).await;
    let _ = std::fs::remove_dir_all(&dir);

    assert!(!still_running);
    assert!(!session_file_left);
    // Requests running at once may each try the same refresh token.
    let mut rejected = server
        .lock()
        .map(|server| server.rejected.clone())
        .unwrap_or_default();
    rejected.dedup();
    assert_eq!(rejected, ["R2", "R1"]);
}
