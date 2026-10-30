//! Session persistence, authentication, and Matrix sync lifecycle.

use super::{
    presence::{clear_presence_state, spawn_own_presence_heartbeat, spawn_presence_batch_worker},
    rooms::{push_room_list_update_for_client, spawn_room_list_refresh_worker},
    send_queue::spawn_send_queue_resumer,
    session_validity::{
        SessionValidity, classify_build_error, classify_refresh_error, classify_restore_error,
    },
    spaces::clear_space_state,
    sync::{
        emit_current_sync_state, ensure_sliding_sync_supported, start_sync_service,
        stop_sync_service,
    },
    timeline::clear_room_timelines,
    verification::{
        clear_verification_state, register_verification_handlers, spawn_recovery_state_listener,
    },
};
use crate::dto::{
    LoginResponse, LogoutResponse, OAuthLoginUrlResponse, ProbeLoginTypesResponse,
    SsoIdentityProvider,
};
use crate::error::HubError;
use crate::ffi::events;
use matrix_sdk::{
    Client, ClientBuilder, SessionChange, SessionTokens, ThreadingSupport,
    authentication::{
        AuthSession,
        matrix::MatrixSession,
        oauth::{
            ClientId, ClientRegistrationData, CsrfToken, OAuthSession, UserSession,
            registration::{ApplicationType, ClientMetadata, Localized, OAuthGrantType},
        },
    },
    cross_process_lock::CrossProcessLockConfig,
    encryption::{BackupDownloadStrategy, EncryptionSettings},
    ruma::{
        RoomId,
        api::{client::session::get_login_types::v3::LoginType, error::UnknownTokenErrorData},
        serde::Raw,
    },
    sliding_sync::VersionBuilder as SlidingSyncVersionBuilder,
    store::RoomLoadSettings,
};
use once_cell::sync::Lazy;
use std::{
    path::{Path, PathBuf},
    sync::{Arc, OnceLock},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    spawn,
    sync::RwLock,
};
use tokio_util::sync::CancellationToken;

static CLIENT: Lazy<RwLock<Option<Arc<Client>>>> = Lazy::new(|| RwLock::new(None));
static SYNC_CANCEL_TOKEN: Lazy<RwLock<Option<CancellationToken>>> = Lazy::new(|| RwLock::new(None));
static APP_DATA_DIR: OnceLock<PathBuf> = OnceLock::new();
static PENDING_OAUTH_CLIENT: Lazy<RwLock<Option<Arc<Client>>>> = Lazy::new(|| RwLock::new(None));
static PENDING_OAUTH_STATE: Lazy<RwLock<Option<CsrfToken>>> = Lazy::new(|| RwLock::new(None));
static OAUTH_CANCEL_TOKEN: Lazy<RwLock<Option<CancellationToken>>> =
    Lazy::new(|| RwLock::new(None));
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

/// The interactive app syncs only through native sliding sync (MSC4186);
/// support is checked at login so the version is set rather than discovered,
/// which would make building the client fail while offline.
fn main_app_client_builder(data_path: &Path) -> ClientBuilder {
    Client::builder()
        .with_encryption_settings(main_app_encryption_settings())
        .with_threading_support(MAIN_APP_THREADING_SUPPORT)
        .sliding_sync_version_builder(SlidingSyncVersionBuilder::Native)
        .handle_refresh_tokens()
        .sqlite_store(data_path, None)
}

fn ensure_data_path() -> Result<PathBuf, String> {
    let path = data_path();
    std::fs::create_dir_all(&path)
        .map_err(|e| format!("Failed to create data directory {}: {}", path.display(), e))?;
    Ok(path)
}

fn read_stored_session_at(dir: &Path) -> Option<StoredSession> {
    parse_stored_session_at(dir)?.ok()
}

/// `None` when there is no readable session file; `Some(Err)` when its
/// contents can never be parsed.
fn parse_stored_session_at(dir: &Path) -> Option<Result<StoredSession, serde_json::Error>> {
    let contents = std::fs::read_to_string(dir.join(SESSION_FILE)).ok()?;
    Some(serde_json::from_str(&contents))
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
/// persisted session found under `dir` without starting sync. Only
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
    let stored = match parse_stored_session_at(&app_data_dir()) {
        Some(Ok(stored)) => stored,
        Some(Err(_)) => {
            remove_stored_session();
            events::session_restored(false);
            return;
        }
        None => {
            events::session_restored(false);
            return;
        }
    };

    let Ok(data_path) = ensure_data_path() else {
        events::session_restored(false);
        return;
    };

    let client = match main_app_client_builder(&data_path)
        .homeserver_url(&stored.homeserver_url)
        .build()
        .await
    {
        Ok(c) => Arc::new(c),
        Err(error) => {
            abandon_restore(classify_build_error(&error));
            return;
        }
    };

    install_session_persistence(&client);
    enable_cross_process_refresh_lock(&client, MAIN_PROCESS_LOCK_HOLDER).await;

    let session = stored_to_auth_session(stored.session);
    if let Err(error) = client.restore_session(session).await {
        abandon_restore(classify_restore_error(&error));
        return;
    }

    // The room list is served from the local store, so Dart can show it as
    // soon as the session is valid even while the server is unreachable;
    // sync progress and offline mode are reported via `sync_state`.
    events::session_restored(true);

    if start_sync(client.clone()).await.is_err() {
        events::session_restored(false);
    }
}

/// A session that failed to load for a transient reason (e.g. a locked or
/// full disk) stays on disk so the next launch can restore it; only logging
/// in again from the login page replaces it.
fn abandon_restore(validity: SessionValidity) {
    if validity == SessionValidity::Invalid {
        remove_stored_session();
    }
    events::session_restored(false);
}

async fn clear_existing_session() {
    let cancel_guard = SYNC_CANCEL_TOKEN.read().await;
    if let Some(token) = cancel_guard.as_ref() {
        token.cancel();
    }
    drop(cancel_guard);
    stop_sync_service().await;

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
                error: Some(HubError::sdk("Failed to discover server", &e)),
            };
        }
    };

    let homeserver_url = client.homeserver().to_string();

    if let Err(error) = ensure_sliding_sync_supported(&client).await {
        return ProbeLoginTypesResponse {
            success: false,
            homeserver_url,
            supports_password: false,
            supports_sso: false,
            sso_oauth_aware_preferred: false,
            sso_identity_providers: vec![],
            error: Some(error),
        };
    }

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
                error: Some(HubError::sdk("Failed to get login types", &e)),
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
                error: Some(HubError::invalid(format!("Invalid homeserver URL: {e}"))),
            };
        }
    };

    let user_id = if username.starts_with('@') {
        match matrix_sdk::ruma::UserId::parse(&username) {
            Ok(id) => id,
            Err(e) => {
                return LoginResponse {
                    success: false,
                    error: Some(HubError::invalid(format!("Invalid user ID: {e}"))),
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
                    error: Some(HubError::invalid(format!("Invalid user ID: {e}"))),
                };
            }
        }
    };

    let data_path = match ensure_data_path() {
        Ok(path) => path,
        Err(e) => {
            return LoginResponse {
                success: false,
                error: Some(e.into()),
            };
        }
    };

    let client = match main_app_client_builder(&data_path)
        .homeserver_url(&homeserver_url)
        .build()
        .await
    {
        Ok(c) => Arc::new(c),
        Err(e) => {
            return LoginResponse {
                success: false,
                error: Some(HubError::sdk("Failed to build client", &e)),
            };
        }
    };

    if let Err(error) = ensure_sliding_sync_supported(&client).await {
        return LoginResponse {
            success: false,
            error: Some(error),
        };
    }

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
            error: Some(HubError::sdk("Login failed", &e)),
        };
    }

    if let Err(e) = persist_client_session(&client) {
        return LoginResponse {
            success: false,
            error: Some(format!("Failed to persist session: {e}").into()),
        };
    }

    if let Err(e) = start_sync(client.clone()).await {
        return LoginResponse {
            success: false,
            error: Some(format!("Failed to start sync: {e}").into()),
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
    stop_sync_service().await;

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
                error: Some(e.into()),
            };
        }
    };

    let client = match main_app_client_builder(&data_path)
        .server_name_or_homeserver_url(&server_name_or_url)
        .build()
        .await
    {
        Ok(c) => Arc::new(c),
        Err(e) => {
            return OAuthLoginUrlResponse {
                success: false,
                auth_url: None,
                redirect_uri: None,
                error: Some(HubError::sdk("Failed to build client", &e)),
            };
        }
    };

    if let Err(error) = ensure_sliding_sync_supported(&client).await {
        return OAuthLoginUrlResponse {
            success: false,
            auth_url: None,
            redirect_uri: None,
            error: Some(error),
        };
    }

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
                        error: Some(HubError::sdk("Failed to get redirect port", &e)),
                    };
                }
            },
            Err(e) => {
                return OAuthLoginUrlResponse {
                    success: false,
                    auth_url: None,
                    redirect_uri: None,
                    error: Some(HubError::sdk("Failed to bind for redirect port", &e)),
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
                    error: Some(HubError::sdk("Failed to parse redirect URI", &e)),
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
                    error: Some(HubError::sdk("Failed to start redirect server", &e)),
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
                    error: Some(HubError::sdk("Failed to get redirect port", &e)),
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
                    error: Some(HubError::sdk("Failed to parse redirect URI", &e)),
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
                    error: Some(HubError::sdk("Failed to parse client URI", &e)),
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
                error: Some(HubError::sdk("Failed to serialize client metadata", &e)),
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
                error: Some(HubError::sdk("Failed to start OAuth login", &e)),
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
            error: Some(format!("Failed to start sync: {e}").into()),
        });
        return;
    }

    events::login_completed(&LoginResponse {
        success: true,
        error: None,
    });
}

async fn complete_oauth_login_failed(error: impl Into<HubError>) {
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

    // Send the locally cached room list before any network work so the UI is
    // usable immediately; e2ee initialization may block on the network.
    push_room_list_update_for_client(&client).await;

    spawn_room_list_refresh_worker(client.clone(), cancel.clone());
    spawn_presence_batch_worker(cancel.clone());
    spawn_own_presence_heartbeat(client.clone(), cancel.clone());
    spawn_send_queue_resumer(client.clone(), cancel.clone());
    // Subscribed before the first sync request so a token revoked while the
    // app was closed cannot be reported before anyone listens.
    spawn_session_invalidation_listener(client.clone(), cancel.clone());
    start_sync_service(client.clone(), cancel.clone()).await?;

    spawn_recovery_state_listener(client.clone(), cancel.clone());
    spawn_ignored_users_listener(client, cancel);

    Ok(())
}

/// The SDK broadcasts `UnknownToken` once the access token is rejected and
/// could not be refreshed. When the session is truly revoked, tear it down and
/// send Dart back to the login page instead of letting the sync service retry
/// forever.
fn spawn_session_invalidation_listener(client: Arc<Client>, cancel: CancellationToken) {
    let mut changes = client.subscribe_to_session_changes();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                change = changes.recv() => match change {
                    Ok(SessionChange::UnknownToken(data)) => {
                        if !session_was_revoked(&client, &data).await {
                            continue;
                        }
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

/// A soft logout with a refresh token is also broadcast when the refresh
/// request itself failed, e.g. because the network dropped mid-refresh, so
/// retry it and only give up once the server rejects the refresh token.
/// Without a refresh token a soft logout needs a new login, which Meteor
/// does not offer separately from a full login.
async fn session_was_revoked(client: &Client, data: &UnknownTokenErrorData) -> bool {
    if !data.soft_logout {
        return true;
    }
    let has_refresh_token = client
        .session_tokens()
        .is_some_and(|tokens| tokens.refresh_token.is_some());
    if !has_refresh_token {
        return true;
    }
    match client.refresh_access_token().await {
        Ok(()) => false,
        Err(error) => classify_refresh_error(&error) == SessionValidity::Invalid,
    }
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

#[cfg(test)]
mod tests {
    use super::{
        SessionValidity, classify_build_error, classify_restore_error, main_app_client_builder,
    };
    use matrix_sdk::{
        SessionMeta, SessionTokens,
        authentication::matrix::MatrixSession,
        ruma::{owned_device_id, owned_user_id},
    };
    use std::path::PathBuf;

    /// Nothing listens on port 1, so any request fails with "connection refused".
    const UNREACHABLE_HOMESERVER: &str = "http://127.0.0.1:1";

    fn scratch_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("meteor-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    #[tokio::test]
    async fn restoring_a_session_needs_no_network() {
        let dir = scratch_dir("offline-restore");
        let client = match main_app_client_builder(&dir)
            .homeserver_url(UNREACHABLE_HOMESERVER)
            .build()
            .await
        {
            Ok(client) => client,
            Err(error) => panic!("building the client went online: {error:?}"),
        };
        let session = MatrixSession {
            meta: SessionMeta {
                user_id: owned_user_id!("@offline:localhost"),
                device_id: owned_device_id!("OFFLINE"),
            },
            tokens: SessionTokens {
                access_token: "token".to_owned(),
                refresh_token: None,
            },
        };
        let restored = client.restore_session(session).await;
        let _ = std::fs::remove_dir_all(&dir);
        if let Err(error) = restored {
            panic!("restoring the session went online: {error:?}");
        }
    }

    #[tokio::test]
    async fn a_corrupt_store_invalidates_the_session() {
        let dir = scratch_dir("corrupt-store");
        let written = std::fs::create_dir_all(&dir).and_then(|()| {
            std::fs::write(
                dir.join(matrix_sdk::STATE_STORE_DATABASE_NAME),
                [0x5a_u8; 4096],
            )
        });
        assert!(written.is_ok(), "{written:?}");
        let built = main_app_client_builder(&dir)
            .homeserver_url(UNREACHABLE_HOMESERVER)
            .build()
            .await;
        let _ = std::fs::remove_dir_all(&dir);
        let validity = match built {
            Ok(client) => {
                let session = MatrixSession {
                    meta: SessionMeta {
                        user_id: owned_user_id!("@corrupt:localhost"),
                        device_id: owned_device_id!("CORRUPT"),
                    },
                    tokens: SessionTokens {
                        access_token: "token".to_owned(),
                        refresh_token: None,
                    },
                };
                match client.restore_session(session).await {
                    Ok(()) => panic!("a corrupt store was opened"),
                    Err(error) => classify_restore_error(&error),
                }
            }
            Err(error) => classify_build_error(&error),
        };
        assert_eq!(validity, SessionValidity::Invalid);
    }
}
