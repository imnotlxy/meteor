//! Session persistence, authentication, and Matrix sync lifecycle.

use super::{
    describe_error,
    presence::{
        clear_presence_state, register_presence_handler, spawn_presence_batch_worker, sync_presence,
    },
    rooms::{
        push_room_list_update_for_client, request_room_list_refresh, retry_failed_read_receipts,
        spawn_room_list_refresh_worker,
    },
    root_cause,
    spaces::clear_space_state,
    timeline::clear_room_timelines,
    verification::{
        clear_verification_state, register_verification_handlers, spawn_recovery_state_listener,
    },
};
use crate::dto::{
    LoginResponse, LogoutResponse, OAuthLoginUrlResponse, ProbeLoginTypesResponse,
    SsoIdentityProvider, SyncState, SyncStatusData,
};
use crate::ffi::events;
use matrix_sdk::{
    Client, SessionChange, SessionTokens, ThreadingSupport,
    authentication::{
        AuthSession,
        matrix::MatrixSession,
        oauth::{
            ClientId, ClientRegistrationData, CsrfToken, OAuthSession, UserSession,
            registration::{ApplicationType, ClientMetadata, Localized, OAuthGrantType},
        },
    },
    config::SyncSettings,
    cross_process_lock::CrossProcessLockConfig,
    encryption::{BackupDownloadStrategy, EncryptionSettings},
    ruma::{RoomId, api::client::session::get_login_types::v3::LoginType, serde::Raw},
    store::RoomLoadSettings,
};
use once_cell::sync::Lazy;
use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    spawn,
    sync::{Notify, RwLock},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

static CLIENT: Lazy<RwLock<Option<Arc<Client>>>> = Lazy::new(|| RwLock::new(None));
static SYNC_CANCEL_TOKEN: Lazy<RwLock<Option<CancellationToken>>> = Lazy::new(|| RwLock::new(None));
static APP_DATA_DIR: OnceLock<PathBuf> = OnceLock::new();
static PENDING_OAUTH_CLIENT: Lazy<RwLock<Option<Arc<Client>>>> = Lazy::new(|| RwLock::new(None));
static PENDING_OAUTH_STATE: Lazy<RwLock<Option<CsrfToken>>> = Lazy::new(|| RwLock::new(None));
static OAUTH_CANCEL_TOKEN: Lazy<RwLock<Option<CancellationToken>>> =
    Lazy::new(|| RwLock::new(None));
static SYNC_STATUS: Mutex<SyncStatusData> =
    Mutex::new(SyncStatusData::without_error(SyncState::Updating));
static SYNC_RETRY_NOW: Lazy<Notify> = Lazy::new(Notify::new);

fn set_sync_status(status: SyncStatusData) {
    let mut current = SYNC_STATUS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if *current == status {
        return;
    }
    *current = status.clone();
    drop(current);
    events::sync_state(&status);
}

fn set_sync_state(state: SyncState) {
    set_sync_status(SyncStatusData::without_error(state));
}

pub fn current_sync_state() -> SyncStatusData {
    SYNC_STATUS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()
}

fn emit_current_sync_state() {
    events::sync_state(&current_sync_state());
}

/// Cuts the current backoff wait short. A no-op while a sync request is in
/// flight; `notify_waiters` stores no permit, so later backoffs are unaffected.
pub fn retry_sync_now() {
    SYNC_RETRY_NOW.notify_waiters();
}

fn unix_millis_after(delay: Duration) -> u64 {
    (std::time::SystemTime::now() + delay)
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since_epoch| {
            u64::try_from(since_epoch.as_millis()).unwrap_or(u64::MAX)
        })
}

const APP_NAME: &str = "meteor";
const SESSION_FILE: &str = "meteor_session.json";
/// Matches the SDK's default cross-process store lock holder name, which the
/// main app's `Client::builder()` already uses; other processes pick their own.
const MAIN_PROCESS_LOCK_HOLDER: &str = "main";

#[derive(serde::Serialize, serde::Deserialize)]
enum StoredAuthSession {
    Matrix(MatrixSession),
    OAuth {
        client_id: String,
        user_session: UserSession,
    },
}

#[derive(serde::Serialize, serde::Deserialize)]
struct StoredSession {
    homeserver_url: String,
    session: StoredAuthSession,
}

fn auth_session_to_stored(session: AuthSession) -> StoredAuthSession {
    match session {
        AuthSession::Matrix(matrix_session) => StoredAuthSession::Matrix(matrix_session),
        AuthSession::OAuth(oauth_session) => StoredAuthSession::OAuth {
            client_id: oauth_session.client_id.as_str().to_owned(),
            user_session: oauth_session.user,
        },
        _ => todo!("unsupported AuthSession variant"),
    }
}

fn stored_to_auth_session(session: StoredAuthSession) -> AuthSession {
    match session {
        StoredAuthSession::Matrix(matrix_session) => AuthSession::Matrix(matrix_session),
        StoredAuthSession::OAuth {
            client_id,
            user_session,
        } => AuthSession::OAuth(Box::new(OAuthSession {
            client_id: ClientId::new(client_id),
            user: user_session,
        })),
    }
}

pub async fn configure_app_data_dir(path: String) {
    if APP_DATA_DIR.set(PathBuf::from(path)).is_err() {
        // Flutter hot restart: the runtime and client survived, only Dart
        // state was lost, so just report the current session state.
        let restored = CLIENT.read().await.is_some();
        events::session_restored(restored);
        if restored {
            emit_current_sync_state();
        }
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

/// Lets the event cache keep thread summaries and open thread timelines live
/// as replies arrive through sync. Subscriptions (MSC4306) stay off because
/// thread notifications are not supported yet.
const MAIN_APP_THREADING_SUPPORT: ThreadingSupport = ThreadingSupport::Enabled {
    with_subscriptions: false,
};

/// Without a cross-signing identity other users cannot verify this account,
/// so the main app creates one when it is missing. Password logins answer the
/// upload's user-interactive auth with the login password; other logins and
/// restored sessions rely on servers allowing the first upload without it.
/// Background processes keep the plain settings so they never upload keys.
fn main_app_encryption_settings() -> EncryptionSettings {
    EncryptionSettings {
        auto_enable_cross_signing: true,
        ..encryption_settings()
    }
}

fn ensure_data_path() -> Result<PathBuf, String> {
    let path = data_path();
    std::fs::create_dir_all(&path)
        .map_err(|e| format!("Failed to create data directory {}: {}", path.display(), e))?;
    Ok(path)
}

fn read_stored_session() -> Option<StoredSession> {
    read_stored_session_at(&app_data_dir())
}

fn read_stored_session_at(dir: &Path) -> Option<StoredSession> {
    let contents = std::fs::read_to_string(dir.join(SESSION_FILE)).ok()?;
    serde_json::from_str(&contents).ok()
}

fn remove_stored_session() {
    let path = session_path();
    let _ = std::fs::remove_file(path);
    let data = data_path();
    let _ = std::fs::remove_dir_all(data);
}

fn persist_client_session(client: &Client) -> Result<(), String> {
    persist_client_session_at(&app_data_dir(), client)
}

fn persist_client_session_at(dir: &Path, client: &Client) -> Result<(), String> {
    let session = client
        .session()
        .ok_or_else(|| "No session to persist".to_string())?;
    let stored = StoredSession {
        homeserver_url: client.homeserver().to_string(),
        session: auth_session_to_stored(session),
    };
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let json = serde_json::to_string(&stored).map_err(|e| e.to_string())?;
    let path = dir.join(SESSION_FILE);
    // Write-then-rename so a crash mid-write can never leave a truncated
    // session file behind, which would force a re-login.
    let tmp_path = path.with_extension("json.tmp");
    std::fs::write(&tmp_path, json).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp_path, &path).map_err(|e| e.to_string())?;
    Ok(())
}

fn stored_session_tokens_at(dir: &Path) -> Result<SessionTokens, String> {
    let stored = read_stored_session_at(dir).ok_or_else(|| "No stored session".to_string())?;
    Ok(match stored.session {
        StoredAuthSession::Matrix(matrix_session) => matrix_session.tokens,
        StoredAuthSession::OAuth { user_session, .. } => user_session.tokens,
    })
}

/// Refresh tokens issued by OAuth 2.0 servers (e.g. MAS) are single-use: the
/// old one is revoked as soon as a new one is handed out. Persisting through
/// the SDK's synchronous save callback guarantees the new tokens hit disk
/// while the refresh lock is still held, before any request is retried. A
/// broadcast listener spawned later would miss refreshes triggered by the
/// first requests after restore and could be pre-empted by app termination,
/// leaving a revoked refresh token on disk and forcing a re-login.
fn install_session_persistence(client: &Client) {
    install_session_persistence_at(client, app_data_dir());
}

fn install_session_persistence_at(client: &Client, dir: PathBuf) {
    let reload_dir = dir.clone();
    let _ = client.set_session_callbacks(
        Box::new(move |_client| {
            stored_session_tokens_at(&reload_dir)
                .map_err(|e| Box::from(e) as Box<dyn std::error::Error + Send + Sync>)
        }),
        Box::new(move |client| {
            persist_client_session_at(&dir, &client)
                .map_err(|e| Box::from(e) as Box<dyn std::error::Error + Send + Sync>)
        }),
    );
}

/// The notification service extension (iOS/macOS) and the Android background
/// isolate open the same stores as the main app. OAuth refresh tokens are
/// single-use, so every process that may refresh must take part in the
/// cross-process refresh lock; otherwise a refresh in one process silently
/// logs the other one out.
async fn enable_cross_process_refresh_lock(client: &Client, holder_name: &str) {
    let _ = client
        .oauth()
        .enable_cross_process_refresh_lock(holder_name.to_owned())
        .await;
}

/// Builds a client for a process other than the main app, restoring the
/// persisted session found under `dir` without starting a sync loop. Only
/// `room_id` is loaded from the state store to keep the extension's memory
/// and startup time small.
pub(super) async fn build_standalone_client(
    dir: &Path,
    holder_name: &str,
    room_id: &RoomId,
) -> Result<Client, String> {
    let stored = read_stored_session_at(dir).ok_or_else(|| "No stored session".to_owned())?;
    let data_path = dir.join("data");
    if !data_path.is_dir() {
        return Err("Session store is missing".to_owned());
    }

    let client = Client::builder()
        .homeserver_url(&stored.homeserver_url)
        .with_encryption_settings(encryption_settings())
        .handle_refresh_tokens()
        .sqlite_store(data_path, None)
        .cross_process_store_config(CrossProcessLockConfig::MultiProcess {
            holder_name: holder_name.to_owned(),
        })
        .build()
        .await
        .map_err(|e| format!("Failed to build client: {e}"))?;

    install_session_persistence_at(&client, dir.to_path_buf());
    enable_cross_process_refresh_lock(&client, holder_name).await;

    client
        .restore_session_with(
            stored_to_auth_session(stored.session),
            RoomLoadSettings::One(room_id.to_owned()),
        )
        .await
        .map_err(|e| format!("Failed to restore session: {e}"))?;

    Ok(client)
}

pub async fn try_restore_session() {
    let Some(stored) = read_stored_session() else {
        events::session_restored(false);
        return;
    };

    let Ok(data_path) = ensure_data_path() else {
        remove_stored_session();
        return;
    };

    let client = match Client::builder()
        .homeserver_url(&stored.homeserver_url)
        .with_encryption_settings(main_app_encryption_settings())
        .with_threading_support(MAIN_APP_THREADING_SUPPORT)
        .handle_refresh_tokens()
        .sqlite_store(data_path, None)
        .build()
        .await
    {
        Ok(c) => Arc::new(c),
        Err(_) => {
            remove_stored_session();
            events::session_restored(false);
            return;
        }
    };

    install_session_persistence(&client);
    enable_cross_process_refresh_lock(&client, MAIN_PROCESS_LOCK_HOLDER).await;

    let session = stored_to_auth_session(stored.session);
    if client.restore_session(session).await.is_err() {
        remove_stored_session();
        events::session_restored(false);
        return;
    }

    // The room list is served from the local store, so Dart can show it as
    // soon as the session is valid; sync progress is reported via `sync_state`.
    events::session_restored(true);

    if start_sync(client.clone()).await.is_err() {
        events::session_restored(false);
    }
}

async fn clear_existing_session() {
    let cancel_guard = SYNC_CANCEL_TOKEN.read().await;
    if let Some(token) = cancel_guard.as_ref() {
        token.cancel();
    }
    drop(cancel_guard);

    {
        let mut client_guard = CLIENT.write().await;
        *client_guard = None;
    }

    clear_room_timelines().await;
    clear_space_state();
    remove_stored_session();
}

pub async fn probe_login_types(server_name_or_url: String) -> ProbeLoginTypesResponse {
    let client = match Client::builder()
        .server_name_or_homeserver_url(&server_name_or_url)
        .build()
        .await
    {
        Ok(c) => c,
        Err(e) => {
            return ProbeLoginTypesResponse {
                success: false,
                homeserver_url: String::new(),
                supports_password: false,
                supports_sso: false,
                sso_oauth_aware_preferred: false,
                sso_identity_providers: vec![],
                error: Some(format!("Failed to discover server: {}", e)),
            };
        }
    };

    let homeserver_url = client.homeserver().to_string();

    let supports_oauth = client.oauth().server_metadata().await.is_ok();

    let login_types = match client.matrix_auth().get_login_types().await {
        Ok(response) => response,
        // Servers that delegate authentication entirely to OAuth 2.0 may
        // not serve the legacy `/login` endpoint at all.
        Err(_) if supports_oauth => {
            return ProbeLoginTypesResponse {
                success: true,
                homeserver_url,
                supports_password: false,
                supports_sso: true,
                sso_oauth_aware_preferred: true,
                sso_identity_providers: vec![],
                error: None,
            };
        }
        Err(e) => {
            return ProbeLoginTypesResponse {
                success: false,
                homeserver_url,
                supports_password: false,
                supports_sso: false,
                sso_oauth_aware_preferred: false,
                sso_identity_providers: vec![],
                error: Some(format!("Failed to get login types: {}", e)),
            };
        }
    };

    let mut supports_password = false;
    let mut supports_sso = supports_oauth;
    let mut sso_oauth_aware_preferred = supports_oauth;
    let mut sso_identity_providers = Vec::new();

    for login_type in &login_types.flows {
        match login_type {
            LoginType::Password(_) => {
                supports_password = true;
            }
            LoginType::Sso(sso) => {
                supports_sso = true;
                if sso.oauth_aware_preferred {
                    sso_oauth_aware_preferred = true;
                }
                for idp in &sso.identity_providers {
                    sso_identity_providers.push(SsoIdentityProvider {
                        id: idp.id.clone(),
                        name: idp.name.clone(),
                    });
                }
            }
            _ => {}
        }
    }

    ProbeLoginTypesResponse {
        success: true,
        homeserver_url,
        supports_password,
        supports_sso,
        sso_oauth_aware_preferred,
        sso_identity_providers,
        error: None,
    }
}

pub async fn login(homeserver_url: String, username: String, password: String) -> LoginResponse {
    clear_existing_session().await;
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
        .with_encryption_settings(main_app_encryption_settings())
        .with_threading_support(MAIN_APP_THREADING_SUPPORT)
        .handle_refresh_tokens()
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

    install_session_persistence(&client);
    enable_cross_process_refresh_lock(&client, MAIN_PROCESS_LOCK_HOLDER).await;

    if let Err(e) = client
        .matrix_auth()
        .login_username(&user_id, &password)
        .request_refresh_token()
        .send()
        .await
    {
        return LoginResponse {
            success: false,
            error: Some(format!("Login failed: {}", e)),
        };
    }

    if let Err(e) = persist_client_session(&client) {
        return LoginResponse {
            success: false,
            error: Some(format!("Failed to persist session: {}", e)),
        };
    }

    if let Err(e) = start_sync(client.clone()).await {
        return LoginResponse {
            success: false,
            error: Some(format!("Failed to start sync: {}", e)),
        };
    }

    let response = LoginResponse {
        success: true,
        error: None,
    };
    events::login_completed(&response);
    response
}

pub async fn logout() -> LogoutResponse {
    let client_guard = CLIENT.read().await;
    let Some(client) = client_guard.as_ref().cloned() else {
        remove_stored_session();
        events::logged_out();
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
    clear_space_state();
    clear_presence_state();
    remove_stored_session();

    if logout_ok {
        events::logged_out();
    }
    LogoutResponse { success: logout_ok }
}

/// Drops the local session after the server has already invalidated it (e.g.
/// the account was deactivated), so there is nothing left to log out remotely.
pub(super) async fn discard_invalidated_session() {
    clear_existing_session().await;
    events::logged_out();
}

pub async fn oauth_login(server_name_or_url: String) -> OAuthLoginUrlResponse {
    clear_pending_oauth_state().await;
    clear_existing_session().await;

    let data_path = match ensure_data_path() {
        Ok(path) => path,
        Err(e) => {
            return OAuthLoginUrlResponse {
                success: false,
                auth_url: None,
                redirect_uri: None,
                error: Some(e),
            };
        }
    };

    let client = match Client::builder()
        .server_name_or_homeserver_url(&server_name_or_url)
        .with_encryption_settings(main_app_encryption_settings())
        .with_threading_support(MAIN_APP_THREADING_SUPPORT)
        .handle_refresh_tokens()
        .sqlite_store(data_path, None)
        .build()
        .await
    {
        Ok(c) => Arc::new(c),
        Err(e) => {
            return OAuthLoginUrlResponse {
                success: false,
                auth_url: None,
                redirect_uri: None,
                error: Some(format!("Failed to build client: {}", e)),
            };
        }
    };

    install_session_persistence(&client);
    enable_cross_process_refresh_lock(&client, MAIN_PROCESS_LOCK_HOLDER).await;

    let is_mobile = cfg!(any(target_os = "android", target_os = "ios"));

    let (redirect_uri, listener) = if is_mobile {
        // On mobile the in-app webview intercepts the redirect navigation,
        // so we only need a concrete port for the registered redirect URI.
        // The TCP listener is dropped immediately; the webview never
        // actually connects to it.
        let port = match TcpListener::bind("127.0.0.1:0").await {
            Ok(l) => match l.local_addr() {
                Ok(addr) => addr.port(),
                Err(e) => {
                    return OAuthLoginUrlResponse {
                        success: false,
                        auth_url: None,
                        redirect_uri: None,
                        error: Some(format!("Failed to get redirect port: {}", e)),
                    };
                }
            },
            Err(e) => {
                return OAuthLoginUrlResponse {
                    success: false,
                    auth_url: None,
                    redirect_uri: None,
                    error: Some(format!("Failed to bind for redirect port: {}", e)),
                };
            }
        };
        let uri = match url::Url::parse(&format!("http://127.0.0.1:{}/callback", port)) {
            Ok(u) => u,
            Err(e) => {
                return OAuthLoginUrlResponse {
                    success: false,
                    auth_url: None,
                    redirect_uri: None,
                    error: Some(format!("Failed to parse redirect URI: {}", e)),
                };
            }
        };
        (uri, None)
    } else {
        let listener = match TcpListener::bind("127.0.0.1:0").await {
            Ok(l) => l,
            Err(e) => {
                return OAuthLoginUrlResponse {
                    success: false,
                    auth_url: None,
                    redirect_uri: None,
                    error: Some(format!("Failed to start redirect server: {}", e)),
                };
            }
        };

        let port = match listener.local_addr() {
            Ok(addr) => addr.port(),
            Err(e) => {
                return OAuthLoginUrlResponse {
                    success: false,
                    auth_url: None,
                    redirect_uri: None,
                    error: Some(format!("Failed to get redirect port: {}", e)),
                };
            }
        };

        let uri = match url::Url::parse(&format!("http://127.0.0.1:{}/callback", port)) {
            Ok(u) => u,
            Err(e) => {
                return OAuthLoginUrlResponse {
                    success: false,
                    auth_url: None,
                    redirect_uri: None,
                    error: Some(format!("Failed to parse redirect URI: {}", e)),
                };
            }
        };
        (uri, Some(listener))
    };

    let client_uri = match url::Url::parse("https://github.com/meteor") {
        Ok(u) => u,
        Err(_) => match url::Url::parse("https://example.org") {
            Ok(u) => u,
            Err(e) => {
                return OAuthLoginUrlResponse {
                    success: false,
                    auth_url: None,
                    redirect_uri: None,
                    error: Some(format!("Failed to parse client URI: {}", e)),
                };
            }
        },
    };

    // RFC 8252 §7.3: loopback redirect URIs are registered without a port,
    // and the authorization server must accept any port at authorization time.
    // Some servers reject registration if a port is given.
    let mut registered_redirect_uri = redirect_uri.clone();
    let _ = registered_redirect_uri.set_port(None);

    let metadata = ClientMetadata {
        application_type: ApplicationType::Native,
        grant_types: vec![OAuthGrantType::AuthorizationCode {
            redirect_uris: vec![registered_redirect_uri],
        }],
        client_uri: Localized::new(client_uri, []),
        client_name: Some(Localized::new("Meteor".to_string(), [])),
        logo_uri: None,
        policy_uri: None,
        tos_uri: None,
    };

    let raw_metadata = match Raw::new(&metadata) {
        Ok(r) => r,
        Err(e) => {
            return OAuthLoginUrlResponse {
                success: false,
                auth_url: None,
                redirect_uri: None,
                error: Some(format!("Failed to serialize client metadata: {}", e)),
            };
        }
    };

    let registration_data = ClientRegistrationData::from(raw_metadata);

    let auth_data = match client
        .oauth()
        .login(redirect_uri.clone(), None, Some(registration_data), None)
        .build()
        .await
    {
        Ok(data) => data,
        Err(e) => {
            return OAuthLoginUrlResponse {
                success: false,
                auth_url: None,
                redirect_uri: None,
                error: Some(format!("Failed to start OAuth login: {}", e)),
            };
        }
    };

    let auth_url = auth_data.url.to_string();
    let state = auth_data.state;

    {
        let mut pending = PENDING_OAUTH_CLIENT.write().await;
        *pending = Some(client.clone());
    }
    {
        let mut state_guard = PENDING_OAUTH_STATE.write().await;
        *state_guard = Some(state.clone());
    }

    let cancel = CancellationToken::new();
    {
        let mut cancel_guard = OAUTH_CANCEL_TOKEN.write().await;
        *cancel_guard = Some(cancel.clone());
    }

    if let Some(listener) = listener {
        let redirect_base = redirect_uri.to_string();
        let redirect_base = redirect_base.trim_end_matches('/').to_owned();
        spawn(async move {
            let accept_result = tokio::select! {
                _ = cancel.cancelled() => return,
                result = listener.accept() => result,
            };

            let Ok((mut stream, _)) = accept_result else {
                return;
            };

            let mut buf = vec![0u8; 8192];
            let n = match stream.read(&mut buf).await {
                Ok(n) if n > 0 => n,
                _ => {
                    let _ = stream
                        .write_all(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
                        .await;
                    complete_oauth_login_failed("Invalid redirect from browser").await;
                    return;
                }
            };

            let request = String::from_utf8_lossy(&buf[..n]);
            let path = request
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1));

            let Some(path) = path else {
                let _ = stream
                    .write_all(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
                    .await;
                complete_oauth_login_failed("Invalid redirect from browser").await;
                return;
            };

            let full_url = format!("{}{}", redirect_base, path);

            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n<!DOCTYPE html><html><body style=\"text-align:center;font-family:sans-serif;padding:2em\"><h1>Login completed</h1><p>You can close this tab and return to Meteor.</p></body></html>";
            let _ = stream.write_all(response.as_bytes()).await;
            let _ = stream.shutdown().await;

            let parsed_url = match url::Url::parse(&full_url) {
                Ok(u) => u,
                Err(e) => {
                    complete_oauth_login_failed(format!("Failed to parse redirect URL: {}", e))
                        .await;
                    return;
                }
            };

            complete_oauth_login(client, parsed_url).await;
        });
    }

    let redirect_uri_str = if is_mobile {
        Some(redirect_uri.to_string())
    } else {
        None
    };

    OAuthLoginUrlResponse {
        success: true,
        auth_url: Some(auth_url),
        redirect_uri: redirect_uri_str,
        error: None,
    }
}

async fn complete_oauth_login(client: Arc<Client>, url: url::Url) {
    if let Err(e) = client.oauth().finish_login(url.into()).await {
        complete_oauth_login_failed(format!("OAuth login failed: {}", e)).await;
        return;
    }

    if let Err(e) = persist_client_session(&client) {
        complete_oauth_login_failed(format!("Failed to persist session: {}", e)).await;
        return;
    }

    clear_pending_oauth_state().await;

    if let Err(e) = start_sync(client).await {
        events::login_completed(&LoginResponse {
            success: false,
            error: Some(format!("Failed to start sync: {}", e)),
        });
        return;
    }

    events::login_completed(&LoginResponse {
        success: true,
        error: None,
    });
}

async fn complete_oauth_login_failed(error: impl Into<String>) {
    clear_pending_oauth_state().await;
    events::login_completed(&LoginResponse {
        success: false,
        error: Some(error.into()),
    });
}

pub async fn oauth_complete_from_redirect(redirect_url: String) {
    let client = {
        let pending = PENDING_OAUTH_CLIENT.read().await;
        pending.as_ref().cloned()
    };

    let Some(client) = client else {
        complete_oauth_login_failed("No pending OAuth login to complete").await;
        return;
    };

    let parsed_url = match url::Url::parse(&redirect_url) {
        Ok(u) => u,
        Err(e) => {
            complete_oauth_login_failed(format!("Failed to parse redirect URL: {}", e)).await;
            return;
        }
    };

    complete_oauth_login(client, parsed_url).await;
}

pub async fn oauth_abort_login() {
    let state = {
        let mut state_guard = PENDING_OAUTH_STATE.write().await;
        state_guard.take()
    };
    if let Some(state) = state {
        let client = {
            let pending = PENDING_OAUTH_CLIENT.read().await;
            pending.as_ref().cloned()
        };
        if let Some(client) = client {
            let _ = client.oauth().abort_login(&state).await;
        }
    }

    if let Some(token) = OAUTH_CANCEL_TOKEN.read().await.as_ref() {
        token.cancel();
    }

    clear_pending_oauth_state().await;
}

async fn clear_pending_oauth_state() {
    {
        let mut pending = PENDING_OAUTH_CLIENT.write().await;
        *pending = None;
    }
    {
        let mut state_guard = PENDING_OAUTH_STATE.write().await;
        *state_guard = None;
    }
    {
        let mut cancel_guard = OAUTH_CANCEL_TOKEN.write().await;
        *cancel_guard = None;
    }
}

async fn start_sync(client: Arc<Client>) -> Result<(), String> {
    let cancel_guard = SYNC_CANCEL_TOKEN.read().await;
    if let Some(token) = cancel_guard.as_ref() {
        token.cancel();
    }
    drop(cancel_guard);

    clear_room_timelines().await;
    clear_space_state();
    clear_verification_state().await;
    clear_presence_state();

    let mut client_guard = CLIENT.write().await;
    *client_guard = Some(client.clone());
    drop(client_guard);

    let cancel = CancellationToken::new();
    let mut token_guard = SYNC_CANCEL_TOKEN.write().await;
    *token_guard = Some(cancel.clone());
    drop(token_guard);

    let _ = client.event_cache().subscribe();
    register_verification_handlers(&client);
    register_presence_handler(&client);

    set_sync_state(SyncState::Updating);
    // Send the locally cached room list before any network work so the UI is
    // usable immediately; e2ee initialization may block on the network.
    push_room_list_update_for_client(&client).await;

    spawn_room_list_refresh_worker(client.clone(), cancel.clone());
    spawn_presence_batch_worker(cancel.clone());

    let sync_client = client.clone();
    let sync_cancel = cancel.clone();
    tokio::spawn(async move {
        let encryption = sync_client.encryption();
        tokio::select! {
            _ = sync_cancel.cancelled() => return,
            _ = encryption.wait_for_e2ee_initialization_tasks() => {}
        }

        let mut next_batch: Option<String> = None;
        let mut backoff_secs = 1u64;
        loop {
            let mut settings = SyncSettings::default()
                .timeout(Duration::from_secs(2))
                .set_presence(sync_presence());
            if let Some(token) = &next_batch {
                settings = settings.token(token.clone());
            }
            tokio::select! {
                _ = sync_cancel.cancelled() => break,
                result = sync_client.sync_once(settings) => {
                    match result {
                        Ok(response) => {
                            next_batch = Some(response.next_batch);
                            // A recoverable send failure pauses the room's send
                            // queue; a sync succeeding after failures means the
                            // network is back, so resume queued messages.
                            let sync_recovered = backoff_secs > 1;
                            if sync_recovered {
                                sync_client.send_queue().set_enabled(true).await;
                            }
                            retry_failed_read_receipts(sync_recovered);
                            backoff_secs = 1;
                            set_sync_state(SyncState::Idle);
                            request_room_list_refresh();
                        }
                        Err(error) => {
                            let delay = Duration::from_secs(backoff_secs);
                            set_sync_status(SyncStatusData {
                                state: SyncState::Connecting,
                                error: Some(error.as_client_api_error().map_or_else(
                                    || root_cause(&error),
                                    ToString::to_string,
                                )),
                                error_details: Some(describe_error(&error)),
                                retry_at_millis: Some(unix_millis_after(delay)),
                            });
                            tokio::select! {
                                _ = sync_cancel.cancelled() => break,
                                _ = tokio::time::sleep(delay) => {}
                                _ = SYNC_RETRY_NOW.notified() => {}
                            }
                            backoff_secs = (backoff_secs * 2).min(60);
                        }
                    }
                }
            }
        }
    });

    spawn_recovery_state_listener(client.clone(), cancel.clone());
    spawn_session_invalidation_listener(client.clone(), cancel.clone());
    spawn_ignored_users_listener(client, cancel);

    Ok(())
}

/// The SDK only broadcasts `UnknownToken` once the access token is rejected
/// and cannot be refreshed, so at that point the session is unrecoverable
/// without re-authenticating. Tear it down and send Dart back to the login
/// page instead of letting the sync loop retry forever.
fn spawn_session_invalidation_listener(client: Arc<Client>, cancel: CancellationToken) {
    tokio::spawn(async move {
        let mut changes = client.subscribe_to_session_changes();
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                change = changes.recv() => match change {
                    Ok(SessionChange::UnknownToken(_)) => {
                        clear_existing_session().await;
                        events::logged_out();
                        break;
                    }
                    Ok(SessionChange::TokensRefreshed) => {}
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        }
    });
}

fn spawn_ignored_users_listener(client: Arc<Client>, cancel: CancellationToken) {
    tokio::spawn(async move {
        let mut subscriber = client.subscribe_to_ignore_user_list_changes();
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                user_ids = subscriber.next() => {
                    let Some(user_ids) = user_ids else {
                        break;
                    };
                    events::ignored_users(&user_ids);
                }
            }
        }
    });
}

/// Non-blocking peek at the main client, for entry points that run outside the
/// hub runtime (e.g. the push notification fetcher called from a background
/// isolate). `None` also when the lock is momentarily held for writing.
pub(super) fn running_client() -> Option<Arc<Client>> {
    CLIENT.try_read().ok()?.as_ref().cloned()
}

pub(super) async fn current_client() -> Result<Arc<Client>, String> {
    let client_guard = CLIENT.read().await;
    let Some(client) = client_guard.as_ref().cloned() else {
        return Err("Not logged in".to_string());
    };
    Ok(client)
}
