//! Session persistence, authentication, and Matrix sync lifecycle.

use super::{
    rooms::{
        push_room_list_update_for_client, request_room_list_refresh, spawn_room_list_refresh_worker,
    },
    timeline::clear_room_timelines,
    verification::{
        clear_verification_state, register_verification_handlers, spawn_recovery_state_listener,
    },
};
use crate::signals::{LoginResponse, LogoutResponse, SessionRestoreResponse};
use matrix_sdk::{
    Client,
    authentication::matrix::MatrixSession,
    config::SyncSettings,
    encryption::{BackupDownloadStrategy, EncryptionSettings},
};
use once_cell::sync::Lazy;
use rinf::RustSignal;
use std::{
    path::PathBuf,
    sync::{Arc, OnceLock},
};
use tokio::{sync::RwLock, time::Duration};
use tokio_util::sync::CancellationToken;

static CLIENT: Lazy<RwLock<Option<Arc<Client>>>> = Lazy::new(|| RwLock::new(None));
static SYNC_CANCEL_TOKEN: Lazy<RwLock<Option<CancellationToken>>> = Lazy::new(|| RwLock::new(None));
static APP_DATA_DIR: OnceLock<PathBuf> = OnceLock::new();

const APP_NAME: &str = "meteor";
const SESSION_FILE: &str = "meteor_session.json";

#[derive(serde::Serialize, serde::Deserialize)]
struct StoredSession {
    homeserver_url: String,
    session: MatrixSession,
}

pub async fn configure_app_data_dir(path: String) {
    if APP_DATA_DIR.set(PathBuf::from(path)).is_err() {
        return;
    }
    try_restore_session().await;
}

fn app_data_dir() -> PathBuf {
    if let Some(path) = APP_DATA_DIR.get() {
        return path.clone();
    }

    dirs::data_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(APP_NAME)
}

fn session_path() -> PathBuf {
    app_data_dir().join(SESSION_FILE)
}

fn data_path() -> PathBuf {
    app_data_dir().join("data")
}

fn encryption_settings() -> EncryptionSettings {
    EncryptionSettings {
        backup_download_strategy: BackupDownloadStrategy::AfterDecryptionFailure,
        ..Default::default()
    }
}

fn ensure_data_path() -> Result<PathBuf, String> {
    let path = data_path();
    std::fs::create_dir_all(&path)
        .map_err(|e| format!("Failed to create data directory {}: {}", path.display(), e))?;
    Ok(path)
}

fn read_stored_session() -> Option<StoredSession> {
    let path = session_path();
    let contents = std::fs::read_to_string(path).ok()?;
    serde_json::from_str(&contents).ok()
}

fn write_stored_session(session: &StoredSession) {
    let dir = app_data_dir();
    let _ = std::fs::create_dir_all(&dir);
    let path = session_path();
    if let Ok(json) = serde_json::to_string(session) {
        let _ = std::fs::write(path, json);
    }
}

fn remove_stored_session() {
    let path = session_path();
    let _ = std::fs::remove_file(path);
    let data = data_path();
    let _ = std::fs::remove_dir_all(data);
}

pub async fn try_restore_session() {
    let Some(stored) = read_stored_session() else {
        SessionRestoreResponse { restored: false }.send_signal_to_dart();
        return;
    };

    let Ok(data_path) = ensure_data_path() else {
        remove_stored_session();
        return;
    };

    let client = match Client::builder()
        .homeserver_url(&stored.homeserver_url)
        .with_encryption_settings(encryption_settings())
        .sqlite_store(data_path, None)
        .build()
        .await
    {
        Ok(c) => Arc::new(c),
        Err(_) => {
            remove_stored_session();
            SessionRestoreResponse { restored: false }.send_signal_to_dart();
            return;
        }
    };

    let session: matrix_sdk::AuthSession = stored.session.into();
    if client.restore_session(session).await.is_err() {
        remove_stored_session();
        SessionRestoreResponse { restored: false }.send_signal_to_dart();
        return;
    }

    if start_sync(client.clone()).await.is_err() {
        SessionRestoreResponse { restored: false }.send_signal_to_dart();
        return;
    }

    SessionRestoreResponse { restored: true }.send_signal_to_dart();
}

pub async fn login(homeserver_url: String, username: String, password: String) -> LoginResponse {
    let url = match url::Url::parse(&homeserver_url) {
        Ok(u) => u,
        Err(e) => {
            return LoginResponse {
                success: false,
                error: Some(format!("Invalid homeserver URL: {}", e)),
            };
        }
    };

    let user_id = if username.starts_with('@') {
        match matrix_sdk::ruma::UserId::parse(&username) {
            Ok(id) => id,
            Err(e) => {
                return LoginResponse {
                    success: false,
                    error: Some(format!("Invalid user ID: {}", e)),
                };
            }
        }
    } else {
        let host = url.host_str().unwrap_or("localhost");
        let user_id_str = format!("@{}:{}", username, host);
        match matrix_sdk::ruma::UserId::parse(&user_id_str) {
            Ok(id) => id,
            Err(e) => {
                return LoginResponse {
                    success: false,
                    error: Some(format!("Invalid user ID: {}", e)),
                };
            }
        }
    };

    let data_path = match ensure_data_path() {
        Ok(path) => path,
        Err(e) => {
            return LoginResponse {
                success: false,
                error: Some(e),
            };
        }
    };

    let client = match Client::builder()
        .homeserver_url(&homeserver_url)
        .with_encryption_settings(encryption_settings())
        .sqlite_store(data_path, None)
        .build()
        .await
    {
        Ok(c) => Arc::new(c),
        Err(e) => {
            return LoginResponse {
                success: false,
                error: Some(format!("Failed to build client: {}", e)),
            };
        }
    };

    if let Err(e) = client
        .matrix_auth()
        .login_username(&user_id, &password)
        .send()
        .await
    {
        return LoginResponse {
            success: false,
            error: Some(format!("Login failed: {}", e)),
        };
    }

    let session = match client.session() {
        Some(matrix_sdk::AuthSession::Matrix(session)) => session,
        _ => {
            return LoginResponse {
                success: false,
                error: Some("No session found after login".to_string()),
            };
        }
    };

    let stored = StoredSession {
        homeserver_url,
        session: session.clone(),
    };
    write_stored_session(&stored);

    if let Err(e) = start_sync(client.clone()).await {
        return LoginResponse {
            success: false,
            error: Some(format!("Failed to start sync: {}", e)),
        };
    }

    LoginResponse {
        success: true,
        error: None,
    }
}

pub async fn logout() -> LogoutResponse {
    let client_guard = CLIENT.read().await;
    let Some(client) = client_guard.as_ref().cloned() else {
        remove_stored_session();
        return LogoutResponse { success: true };
    };
    drop(client_guard);

    let cancel_guard = SYNC_CANCEL_TOKEN.read().await;
    if let Some(token) = cancel_guard.as_ref() {
        token.cancel();
    }
    drop(cancel_guard);

    let logout_ok = client.logout().await.is_ok();

    let mut client_guard = CLIENT.write().await;
    *client_guard = None;
    drop(client_guard);

    clear_room_timelines().await;
    remove_stored_session();

    LogoutResponse { success: logout_ok }
}

async fn start_sync(client: Arc<Client>) -> Result<(), String> {
    let cancel_guard = SYNC_CANCEL_TOKEN.read().await;
    if let Some(token) = cancel_guard.as_ref() {
        token.cancel();
    }
    drop(cancel_guard);

    clear_room_timelines().await;
    clear_verification_state().await;

    let mut client_guard = CLIENT.write().await;
    *client_guard = Some(client.clone());
    drop(client_guard);

    let cancel = CancellationToken::new();
    let mut token_guard = SYNC_CANCEL_TOKEN.write().await;
    *token_guard = Some(cancel.clone());
    drop(token_guard);

    let _ = client.event_cache().subscribe();
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;

    register_verification_handlers(&client);

    // Send initial room list before starting sync loop
    push_room_list_update_for_client(&client).await;

    spawn_room_list_refresh_worker(client.clone(), cancel.clone());

    let sync_client = client.clone();
    let sync_cancel = cancel.clone();
    tokio::spawn(async move {
        let mut next_batch: Option<String> = None;
        let mut backoff_secs = 1u64;
        loop {
            let mut settings = SyncSettings::default().timeout(Duration::from_secs(2));
            if let Some(token) = &next_batch {
                settings = settings.token(token.clone());
            }
            tokio::select! {
                _ = sync_cancel.cancelled() => break,
                result = sync_client.sync_once(settings) => {
                    match result {
                        Ok(response) => {
                            next_batch = Some(response.next_batch);
                            backoff_secs = 1;
                            request_room_list_refresh();
                        }
                        Err(_) => {
                            tokio::time::sleep(std::time::Duration::from_secs(backoff_secs)).await;
                            backoff_secs = (backoff_secs * 2).min(60);
                        }
                    }
                }
            }
        }
    });

    spawn_recovery_state_listener(client, cancel);

    Ok(())
}

pub(super) async fn current_client() -> Result<Arc<Client>, String> {
    let client_guard = CLIENT.read().await;
    let Some(client) = client_guard.as_ref().cloned() else {
        return Err("Not logged in".to_string());
    };
    Ok(client)
}
