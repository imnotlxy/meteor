//! Session persistence, authentication, and Matrix sync lifecycle.

use crate::client::account::emoji_preferences::spawn_emoji_preferences_listener;
use crate::client::image_packs::packs::spawn_image_pack_listener;
use crate::client::search_index::close_account_index;
use crate::client::{
    account::presence::{
        clear_presence_state, spawn_own_presence_heartbeat, spawn_presence_batch_worker,
    },
    encryption::identity_warnings::spawn_identity_changes_listener,
    encryption::key_backup::spawn_key_backup_listener,
    encryption::verification::{
        clear_verification_state, register_verification_handlers, spawn_recovery_state_listener,
    },
    messages::send_queue::spawn_send_queue_resumer,
    messages::spoilers::clear_pending_media_spoilers,
    rooms::emptied_previews::spawn_preview_recovery,
    rooms::left_elsewhere::LeftElsewhereChecks,
    rooms::list::{push_room_list_update_for_client, spawn_room_list_refresh_worker},
    rooms::notification_modes::{clear_notification_settings, start_notification_settings},
    rooms::spaces::clear_space_state,
    session::card_identity,
    session::layout::{
        self, AccountCard, AccountDir, DATA_DIR, DOOMED_DATA_DIR, REPLACED_STORES_DIR,
        SESSION_FILE, SESSION_LOCK_FILE,
    },
    session::legacy_layout,
    session::legacy_password_refresh::{
        only_the_main_app_refreshes, only_the_main_app_refreshes_client,
    },
    session::registry::{self, PendingOAuthLogin, Session, inheriting_session},
    session::store_repair::rebuild_damaged_stores,
    session::sync::{
        emit_current_sync_state, ensure_sliding_sync_supported, start_running_sync,
        start_sync_service, stop_running_sync,
    },
    session::tasks::SessionTasks,
    session::validity::{
        RestoreFailure, SessionValidity, classify_build_error, classify_refresh_error,
        classify_restore_error,
    },
    timeline::clear_room_timelines,
    timeline::read_receipt_retries::spawn_read_receipt_retry_worker,
};
use crate::dto::{
    AccountSummaryData, AccountsData, LoginResponse, OAuthLoginUrlResponse,
    ProbeLoginTypesResponse, SsoIdentityProvider,
};
use crate::error::{ErrorCode, HubError, HubResult, categorize_login};
use crate::ffi::events;
use matrix_sdk::{
    Client, ClientBuildError, ClientBuilder, SessionChange, SessionMeta, SessionTokens,
    ThreadingSupport,
    authentication::{
        AuthSession,
        matrix::MatrixSession,
        oauth::{
            ClientId, ClientRegistrationData, OAuthSession, UserSession,
            registration::{ApplicationType, ClientMetadata, Localized, OAuthGrantType},
        },
    },
    config::RequestConfig,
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
    future::Future,
    path::{Path, PathBuf},
    sync::{
        Arc, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    sync::Mutex,
    time::Instant,
};
use tokio_util::sync::CancellationToken;

/// Held by every switch of the main session (login, restore and every way of
/// ending a session), which replace the current session and delete or create
/// the store.
/// Run one at a time, none of them can tear down or overwrite a session that
/// another one just installed: a switch that waited here first checks that
/// its session is still the current one, and from then on the session it
/// replaces is [`registry::current`], whichever session it was issued in.
static SESSION_SWITCH: Lazy<Mutex<()>> = Lazy::new(|| Mutex::new(()));
static SESSION_TEMPORARY_FILES: AtomicU64 = AtomicU64::new(0);
/// Process-wide: where every account's data lives, set once by Dart.
static APP_DATA_DIR: OnceLock<PathBuf> = OnceLock::new();
const APP_NAME: &str = "meteor";
/// A stalled connection must not keep the user waiting on the logout button;
/// the local sign-out goes ahead once this elapses.
const REMOTE_LOGOUT_TIMEOUT: Duration = Duration::from_secs(10);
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

impl StoredAuthSession {
    fn meta(&self) -> &SessionMeta {
        match self {
            StoredAuthSession::Matrix(matrix_session) => &matrix_session.meta,
            StoredAuthSession::OAuth { user_session, .. } => &user_session.meta,
        }
    }

    fn tokens(&self) -> &SessionTokens {
        match self {
            StoredAuthSession::Matrix(matrix_session) => &matrix_session.tokens,
            StoredAuthSession::OAuth { user_session, .. } => &user_session.tokens,
        }
    }

    fn set_tokens(&mut self, tokens: SessionTokens) {
        match self {
            StoredAuthSession::Matrix(matrix_session) => matrix_session.tokens = tokens,
            StoredAuthSession::OAuth { user_session, .. } => user_session.tokens = tokens,
        }
    }
}

#[derive(serde::Serialize, serde::Deserialize)]
struct StoredSession {
    homeserver_url: String,
    session: StoredAuthSession,
    /// The last tokens of this session that a write replaced with others.
    /// Every process that may refresh writes here, and the cross-process
    /// refresh lock is a lease that lapses while iOS suspends its holder: a
    /// process suspended mid-refresh can resume after the notification
    /// service extension refreshed the same token and overwrite the tokens
    /// it obtained with ones the server has since revoked. Keeping the
    /// overwritten tokens lets [`adopt_other_stored_tokens_at`] fall back to
    /// them instead of losing the session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    replaced_tokens: Option<SessionTokens>,
}

/// What became of the stored session after the server rejected a refresh
/// token.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TokenAdoption {
    /// Nothing else is stored, so the session is really over.
    NoOtherTokens,
    /// The stored session now holds tokens that may still be valid.
    Adopted,
    /// The stored session could not be read or changed, which says nothing
    /// about the session itself.
    StorageFailed,
}

/// `None` for a kind of session added to the SDK after this was written,
/// which Meteor would not know how to restore.
fn auth_session_to_stored(session: AuthSession) -> Option<StoredAuthSession> {
    match session {
        AuthSession::Matrix(matrix_session) => Some(StoredAuthSession::Matrix(matrix_session)),
        AuthSession::OAuth(oauth_session) => Some(StoredAuthSession::OAuth {
            client_id: oauth_session.client_id.as_str().to_owned(),
            user_session: oauth_session.user,
        }),
        _ => None,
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
        let restored = registry::current().client().is_some();
        events::session_restored(restored);
        if restored {
            emit_current_sync_state();
        }
        return;
    }
    let migrated = finish_layout_migration().await;
    crate::client::media::download::remove_stale_temporary_files();
    crate::client::media::cache::remove_partial_files();
    match migrated {
        Ok(()) => try_restore_session().await,
        Err(error) => {
            eprintln!("meteor: {error}");
            events::session_restored(false);
        }
    }
}

/// Must succeed before anything restores, cleans up or logs in, see
/// [`legacy_layout`]. Retried by every login, so one that failed for a
/// transient reason needs no restart.
async fn finish_layout_migration() -> HubResult<()> {
    let app_dir = app_data_dir();
    tokio::task::spawn_blocking(move || legacy_layout::migrate(&app_dir))
        .await
        .map_err(|error| HubError::sdk("Failed to move the stored account", &error))?
        .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))
}

pub(in crate::client) fn app_data_dir() -> PathBuf {
    if let Some(path) = APP_DATA_DIR.get() {
        return path.clone();
    }

    dirs::data_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(APP_NAME)
}

/// Shared by every account and removed with the last one, see [`layout`].
pub(in crate::client) fn media_cache_dir() -> PathBuf {
    layout::media_cache_dir(&app_data_dir())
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
    password_login_client_builder(data_path).handle_refresh_tokens()
}

/// A password login holds no refresh token once it is accepted, so it never
/// needs automatic refreshing. Until then nothing may refresh it: encryption
/// setup starts with the login, and a refresh during it or during the sign-out
/// of a refused login would use a token the app is about to give up.
fn password_login_client_builder(data_path: &Path) -> ClientBuilder {
    Client::builder()
        .with_encryption_settings(main_app_encryption_settings())
        .with_threading_support(MAIN_APP_THREADING_SUPPORT)
        .sliding_sync_version_builder(SlidingSyncVersionBuilder::Native)
        .sqlite_store(data_path, None)
}

fn ensure_data_path_at(dir: &Path) -> Result<PathBuf, String> {
    let path = dir.join(DATA_DIR);
    std::fs::create_dir_all(&path)
        .map_err(|e| format!("Failed to create data directory {}: {}", path.display(), e))?;
    Ok(path)
}

fn read_stored_session_at(dir: &Path) -> Option<StoredSession> {
    parse_stored_session_at(dir).ok()?.ok()
}

/// The user ID and homeserver of the session stored under `dir`.
pub(super) fn stored_identity_at(dir: &Path) -> Option<(String, String)> {
    let stored = read_stored_session_at(dir)?;
    Some((
        stored.session.meta().user_id.to_string(),
        stored.homeserver_url,
    ))
}

/// The outer error is the file not being readable, which may pass; the inner
/// one its contents, invalid encoding included, which can never be parsed.
fn parse_stored_session_at(
    dir: &Path,
) -> std::io::Result<Result<StoredSession, serde_json::Error>> {
    let contents = std::fs::read(dir.join(SESSION_FILE))?;
    Ok(serde_json::from_slice(&contents))
}

/// Unlike [`read_stored_session_at`], tells a session that is not there or
/// can never be parsed from a file that could not be read right now.
fn load_stored_session_at(dir: &Path) -> std::io::Result<Option<StoredSession>> {
    match parse_stored_session_at(dir) {
        Ok(parsed) => Ok(parsed.ok()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// Every process that shares the session file holds this across its whole
/// read, decision and write, until the returned file is dropped, or one
/// process could commit a decision made on tokens another one has just
/// replaced. The kernel releases it when its holder dies, and a suspended
/// holder keeps it: unlike the SDK's refresh lease it cannot lapse while the
/// holder is about to write. It is only held for this local file access,
/// never across a request, so nobody waits on it for long. The lock file
/// only goes with its account, under [`layout::take_layout`], as a process
/// could otherwise hold a lock on a file that the others no longer see. A
/// holder of the layout took that first, see [`layout`].
fn lock_session_file_at(dir: &Path) -> std::io::Result<std::fs::File> {
    std::fs::create_dir_all(dir)?;
    let file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(SESSION_LOCK_FILE))?;
    loop {
        match file.lock() {
            Ok(()) => return Ok(file),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
}

/// Deleting the store can take seconds for a large account, so it runs off the
/// single runtime thread; callers still await it so a login that follows
/// immediately never opens a store that is being deleted. A notification
/// process using the account finishes first, or it would write the session
/// back into a directory that is gone.
async fn remove_stored_session_at(dir: PathBuf) {
    let removal = tokio::task::spawn_blocking(move || {
        let account = AccountDir::at(dir);
        let layout = account.app_dir().map(layout::take_layout).transpose();
        if let Err(error) = &layout {
            eprintln!("meteor: locking the data directory failed: {error}");
        }
        discard_account(&account);
        drop(layout);
    });
    if let Err(error) = removal.await {
        eprintln!("meteor: removing the stored session failed: {error}");
    }
}

/// Marked first: an interruption anywhere from here on is finished by the next
/// start, which would otherwise take the account for one that lost its
/// session. Call under [`layout::take_layout`].
fn discard_account(account: &AccountDir) {
    if let Err(error) = account.mark_for_discard() {
        eprintln!("meteor: marking the account for removal failed: {error}");
    }
    let lock = lock_session_file_at(account.path());
    if let Err(error) = &lock {
        eprintln!("meteor: locking the session file failed: {error}");
    }
    let _ = std::fs::remove_file(account.session_file());
    drop(lock);
    remove_store_at(account.path());
    remove_media_cache_without_accounts(account);
    layout::remove_if_empty(account);
}

/// The media cache is shared between accounts, so it goes once the last of
/// them is gone, as it did when it lived inside the one account's store.
/// Only for directories in the app's own layout; tests pass bare ones.
fn remove_media_cache_without_accounts(account: &AccountDir) {
    let Some(app_dir) = account.app_dir() else {
        return;
    };
    if layout::account_dirs(app_dir)
        .iter()
        .any(AccountDir::has_session)
    {
        return;
    }
    remove_dir_if_present(&layout::media_cache_dir(app_dir));
}

/// The ended client's stores are closed before this runs (see
/// [`close_ended_stores`]), but a client that never got that far, or a
/// connection that outlived the close, could still recreate a database file
/// inside a directory that is being deleted in place. Moving the directory
/// away first makes such connections fail instead, so nothing can refill it.
/// Whatever is left over is removed on the next start by
/// [`settle_account`].
fn remove_store_at(dir: &Path) {
    let store = dir.join(DATA_DIR);
    let doomed = dir.join(DOOMED_DATA_DIR);
    remove_dir_if_present(&doomed);
    remove_dir_if_present(&dir.join(REPLACED_STORES_DIR));
    match std::fs::rename(&store, &doomed) {
        Ok(()) => remove_dir_if_present(&doomed),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => {
            eprintln!("meteor: moving the ended session's store away failed: {error}");
            remove_dir_if_present(&store);
        }
    }
}

fn remove_dir_if_present(path: &Path) {
    match std::fs::remove_dir_all(path) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => eprintln!("meteor: removing {} failed: {error}", path.display()),
    }
}

/// Finishes what a crash, or a file another process held open, interrupted:
/// a removal or a login, which the marker tells. Without it a missing session
/// file is an accident, and the stores may hold the only copy of the keys.
fn settle_account(account: &AccountDir) {
    remove_dir_if_present(&account.path().join(DOOMED_DATA_DIR));
    if account.is_marked_for_discard() {
        discard_account(account);
    } else if account.lost_its_session() {
        if let Err(error) = account.set_needs_sign_in(true) {
            eprintln!("meteor: marking the account as signed out failed: {error}");
        }
    } else {
        layout::remove_if_empty(account);
    }
}

/// In every account directory, removing the directories left empty. Only
/// those take the layout, so that a start with nothing to clean up never waits
/// for a notification process.
fn settle_accounts(app_dir: &Path) {
    let dirs = layout::account_dirs(app_dir);
    let _layout = if dirs.iter().all(AccountDir::is_signed_in) {
        None
    } else {
        match layout::take_layout(app_dir) {
            Ok(layout) => Some(layout),
            Err(error) => {
                eprintln!("meteor: locking the data directory failed: {error}");
                return;
            }
        }
    };
    for dir in dirs {
        settle_account(&dir);
    }
}

/// Waits for the ended client's in-flight store operations and releases its
/// database connections and file locks, so its background tasks can neither
/// keep the store from being deleted nor reopen it once the next account
/// has created a store at the same path.
async fn close_ended_stores(client: Option<Arc<Client>>) {
    let Some(client) = client else {
        return;
    };
    if let Err(error) = client.pause().await {
        eprintln!("meteor: closing the ended session's store failed: {error}");
    }
}

fn persist_client_session_at(dir: &Path, client: &Client) -> Result<(), String> {
    let session = client
        .session()
        .ok_or_else(|| "No session to persist".to_string())?;
    let Some(session) = auth_session_to_stored(session) else {
        eprintln!("meteor: not persisting a session of an unsupported kind");
        return Err("Unsupported kind of session".to_owned());
    };
    let _lock = lock_session_file_at(dir).map_err(|e| e.to_string())?;
    let replaced_tokens = replaced_tokens_after_writing(read_stored_session_at(dir), &session);
    let stored = StoredSession {
        homeserver_url: client.homeserver().to_string(),
        session,
        replaced_tokens,
    };
    write_stored_session_at(dir, &stored)
}

/// Writing the tokens already stored replaces nothing, so what they replaced
/// stays a valid fallback. A session of another account or device never
/// inherits tokens.
fn replaced_tokens_after_writing(
    previous: Option<StoredSession>,
    next: &StoredAuthSession,
) -> Option<SessionTokens> {
    let previous = previous.filter(|previous| previous.session.meta() == next.meta())?;
    if previous.session.tokens() == next.tokens() {
        previous.replaced_tokens
    } else {
        Some(previous.session.tokens().clone())
    }
}

/// The caller holds [`lock_session_file_at`].
fn write_stored_session_at(dir: &Path, stored: &StoredSession) -> Result<(), String> {
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let json = serde_json::to_string(stored).map_err(|e| e.to_string())?;
    let path = dir.join(SESSION_FILE);
    // Write-then-rename so a crash mid-write can never leave a truncated
    // session file behind, which would force a re-login.
    let tmp_path = path.with_extension(format!(
        "json.{}-{}.tmp",
        std::process::id(),
        SESSION_TEMPORARY_FILES.fetch_add(1, Ordering::Relaxed)
    ));
    let written = std::fs::write(&tmp_path, json).and_then(|()| std::fs::rename(&tmp_path, &path));
    if written.is_err() {
        let _ = std::fs::remove_file(&tmp_path);
    }
    written.map_err(|e| e.to_string())
}

fn stored_session_tokens_at(dir: &Path) -> Result<SessionTokens, String> {
    let stored = read_stored_session_at(dir).ok_or_else(|| "No stored session".to_string())?;
    Ok(stored.session.tokens().clone())
}

/// After the server rejected the refresh token of `rejected`, makes the
/// stored session hold tokens that may still be valid: tokens another
/// process stored since, or the ones a write of `rejected` replaced (see
/// [`StoredSession::replaced_tokens`]). Adopting replaced tokens consumes
/// them, so a session that is really revoked still ends.
fn adopt_other_stored_tokens_at(dir: &Path, rejected: &SessionTokens) -> TokenAdoption {
    let adopted = lock_session_file_at(dir).and_then(|_lock| {
        let Some(mut stored) = load_stored_session_at(dir)? else {
            return Ok(TokenAdoption::NoOtherTokens);
        };
        if stored.session.tokens() != rejected {
            return Ok(TokenAdoption::Adopted);
        }
        let Some(replaced) = stored.replaced_tokens.take().filter(|t| t != rejected) else {
            return Ok(TokenAdoption::NoOtherTokens);
        };
        stored.session.set_tokens(replaced);
        write_stored_session_at(dir, &stored).map_err(std::io::Error::other)?;
        Ok(TokenAdoption::Adopted)
    });
    adopted.unwrap_or_else(|error| {
        eprintln!("meteor: adopting the other stored session tokens failed: {error}");
        TokenAdoption::StorageFailed
    })
}

/// Off the runtime thread, which the session file lock could otherwise block.
async fn adopt_other_stored_tokens(dir: PathBuf, rejected: SessionTokens) -> TokenAdoption {
    tokio::task::spawn_blocking(move || adopt_other_stored_tokens_at(&dir, &rejected))
        .await
        .unwrap_or(TokenAdoption::StorageFailed)
}

/// Refresh tokens issued by OAuth 2.0 servers (e.g. MAS) are single-use: the
/// old one is revoked as soon as a new one is handed out. Persisting through
/// the SDK's synchronous save callback guarantees the new tokens hit disk
/// while the refresh lock is still held, before any request is retried. A
/// broadcast listener spawned later would miss refreshes triggered by the
/// first requests after restore and could be pre-empted by app termination,
/// leaving a revoked refresh token on disk and forcing a re-login.
///
/// The notification service extension (iOS/macOS) and the Android background
/// isolate open the same stores as the main app, so every process that may
/// refresh must also take part in the cross-process refresh lock; otherwise a
/// refresh in one process silently logs the other one out. A client that
/// could do neither must not be used at all. The lock only covers OAuth
/// sessions: password sessions have no refresh token to share, apart from
/// the ones [`only_the_main_app_refreshes`] keeps to the main app.
async fn install_session_persistence_at(
    client: &Client,
    dir: PathBuf,
    holder_name: &str,
) -> HubResult<()> {
    let reload_dir = dir.clone();
    client
        .set_session_callbacks(
            Box::new(move |_client| {
                stored_session_tokens_at(&reload_dir)
                    .map_err(|e| Box::from(e) as Box<dyn std::error::Error + Send + Sync>)
            }),
            Box::new(move |client| {
                persist_client_session_at(&dir, &client)
                    .map_err(|e| Box::from(e) as Box<dyn std::error::Error + Send + Sync>)
            }),
        )
        .map_err(|error| HubError::sdk("Failed to install session persistence", &error))?;
    client
        .oauth()
        .enable_cross_process_refresh_lock(holder_name.to_owned())
        .await
        .map_err(|error| HubError::sdk("Failed to enable the token refresh lock", &error))
}

/// Builds a client for a process other than the main app, restoring the
/// persisted session found under `dir` without starting sync. Only
/// `room_id` is loaded from the state store to keep the extension's memory
/// and startup time small.
async fn build_standalone_client(
    dir: &Path,
    holder_name: &str,
    room_id: &RoomId,
) -> Result<Client, String> {
    let stored = read_stored_session_at(dir).ok_or_else(|| "No stored session".to_owned())?;
    let data_path = dir.join(DATA_DIR);
    if !data_path.is_dir() {
        return Err("Session store is missing".to_owned());
    }

    let session = stored_to_auth_session(stored.session);
    let mut builder = Client::builder()
        .homeserver_url(&stored.homeserver_url)
        .with_encryption_settings(encryption_settings())
        .sqlite_store(data_path, None)
        .cross_process_store_config(CrossProcessLockConfig::MultiProcess {
            holder_name: holder_name.to_owned(),
        });
    if !only_the_main_app_refreshes(&session) {
        builder = builder.handle_refresh_tokens();
    }
    let client = builder
        .build()
        .await
        .map_err(|e| format!("Failed to build client: {e}"))?;

    install_session_persistence_at(&client, dir.to_path_buf(), holder_name)
        .await
        .map_err(|error| error.message)?;

    client
        .restore_session_with(session, RoomLoadSettings::One(room_id.to_owned()))
        .await
        .map_err(|e| format!("Failed to restore session: {e}"))?;

    Ok(client)
}

/// Runs `work` with a standalone client for `room_id`, giving up at
/// `deadline`. A process suspended mid-refresh may have left revoked tokens in
/// the session file and stay suspended, so every later run would restore them
/// and fail: when the server rejects the refresh token, `work` runs again once
/// on a new client with the other stored tokens of the same `dir`. The session
/// itself is only ever ended by the main app.
///
/// Every client is closed before this returns, even after the deadline, as
/// whatever it still writes must not outlive the caller's hold of the layout.
pub(super) async fn with_standalone_client<T, Work, Working>(
    dir: &Path,
    holder_name: &str,
    room_id: &RoomId,
    deadline: Instant,
    mut work: Work,
) -> Result<T, String>
where
    Work: FnMut(Client) -> Working,
    Working: Future<Output = Result<T, String>>,
{
    let client =
        before_deadline(deadline, build_standalone_client(dir, holder_name, room_id)).await?;
    let mut changes = client.subscribe_to_session_changes();
    let result = before_deadline(deadline, work(client.clone())).await;
    let rejected = if refresh_token_was_rejected(&client, &mut changes).await {
        client.session_tokens()
    } else {
        None
    };
    let adoption = match rejected {
        Some(rejected) => adopt_other_stored_tokens(dir.to_path_buf(), rejected).await,
        None => TokenAdoption::NoOtherTokens,
    };
    close_standalone_client(&client).await;
    if adoption != TokenAdoption::Adopted {
        return result;
    }
    eprintln!("meteor: refresh token rejected, retrying with the other stored tokens");
    let client =
        before_deadline(deadline, build_standalone_client(dir, holder_name, room_id)).await?;
    let result = before_deadline(deadline, work(client.clone())).await;
    close_standalone_client(&client).await;
    result
}

async fn before_deadline<T>(
    deadline: Instant,
    work: impl Future<Output = Result<T, String>>,
) -> Result<T, String> {
    tokio::time::timeout_at(deadline, work)
        .await
        .unwrap_or_else(|_| Err("Timed out fetching event".to_owned()))
}

async fn close_standalone_client(client: &Client) {
    if let Err(error) = client.pause().await {
        eprintln!("meteor: closing the standalone client's stores failed: {error}");
    }
}

/// The session change is the only trace of a rejection that the notification
/// client's fallbacks can swallow on their way to the caller. A client that
/// leaves refreshing to the main app has nothing to find out here, and
/// [`session_was_revoked`] would refresh.
async fn refresh_token_was_rejected(
    client: &Client,
    changes: &mut tokio::sync::broadcast::Receiver<SessionChange>,
) -> bool {
    use tokio::sync::broadcast::error::TryRecvError;
    if only_the_main_app_refreshes_client(client) {
        return false;
    }
    loop {
        match changes.try_recv() {
            Ok(SessionChange::UnknownToken(data)) => {
                if session_was_revoked(client, &data).await {
                    return true;
                }
            }
            Ok(SessionChange::TokensRefreshed) | Err(TryRecvError::Lagged(_)) => {}
            Err(TryRecvError::Empty | TryRecvError::Closed) => return false,
        }
    }
}

pub async fn try_restore_session() {
    let _switch = SESSION_SWITCH.lock().await;
    if check_issuing_session().is_err() {
        return;
    }
    start_main_account_in(app_data_dir()).await;
}

/// The caller holds [`SESSION_SWITCH`].
async fn start_main_account_in(app_dir: PathBuf) {
    let cleaned_dir = app_dir.clone();
    if let Err(error) = tokio::task::spawn_blocking(move || {
        settle_accounts(&cleaned_dir);
        card_identity::record_identities(&cleaned_dir);
    })
    .await
    {
        eprintln!("meteor: removing an orphaned store failed: {error}");
    }
    let account = layout::main_account_dir(&app_dir);
    // A layout from before several accounts has none recorded yet.
    if account.has_session()
        && let Err(error) = activate_account(&account)
    {
        eprintln!("meteor: {error}");
    }
    let restored = restore_stored_session_at(account.path().to_path_buf()).await;
    let lost = matches!(&restored, Err(error) if error.code == ErrorCode::NeedsSignIn);
    if lost && continue_with_any_of(other_accounts(&account)).await {
        return;
    }
    report_restore(restored);
}

/// For a restore with nothing to fall back on: Dart shows the login page,
/// which lists the accounts still signed in.
fn report_restore(restored: HubResult<()>) {
    if restored.is_err() {
        events::session_restored(false);
    }
}

/// Restores and starts the session stored under `dir`; the caller holds
/// [`SESSION_SWITCH`] and no main session is running. A success has told Dart
/// through `session_restored(true)`. A failure leaves nothing running and the
/// telling to the caller, who may have another account to go on with; Dart
/// may have heard of this session already, if it failed while starting.
async fn restore_stored_session_at(dir: PathBuf) -> HubResult<()> {
    let client = client_restored_or_repaired_at(&dir).await?;

    // Installed before Dart hears of it, so the commands Dart sends in
    // response are issued in the restored session rather than the one it
    // replaces. The room list is served from the local store, so Dart can show
    // it as soon as the session is valid even while the server is unreachable;
    // sync progress and offline mode are reported via `sync_state`.
    let account = AccountDir::at(dir.clone());
    if let Err(error) = account.set_needs_sign_in(false) {
        eprintln!("meteor: updating the account for the account switcher failed: {error}");
    }
    let (session, tasks) = install_client(&client, account).await;
    events::session_restored(true);

    if let Err(error) = run_session(client, session, &tasks, dir).await {
        // Kept on disk like any session that failed to load for a transient
        // reason, but nothing of it may keep running behind the login page.
        stop_running_sync(&registry::current()).await;
        clear_per_account_state(None, None).await;
        return Err(error);
    }
    Ok(())
}

/// A client restored from what is stored under `dir`. Stores that the server
/// can fill again are rebuilt when damaged. The account is never removed
/// here, whatever failed: after a transient failure (e.g. a locked or full
/// disk) the next attempt may succeed, and anything else leaves it waiting for
/// a new login, or for the user to remove it, with its files as they are.
async fn client_restored_or_repaired_at(dir: &Path) -> HubResult<Arc<Client>> {
    let account = AccountDir::at(dir.to_path_buf());
    let failed = match client_restored_at(dir).await {
        Ok(client) => return Ok(client),
        Err(failed) => failed,
    };
    let lost = match failed.failure {
        RestoreFailure::Transient => return Err(failed.error),
        RestoreFailure::Unrestorable => failed,
        RestoreFailure::DamagedStore(named) => {
            let rebuilt = rebuild_damaged_stores(&account, named)
                .await
                .map_err(|error| HubError::sdk("Failed to rebuild a store", &error))?;
            if !rebuilt {
                failed
            } else {
                match client_restored_at(dir).await {
                    Ok(client) => return Ok(client),
                    Err(again) if again.failure == RestoreFailure::Transient => {
                        return Err(again.error);
                    }
                    Err(again) => again,
                }
            }
        }
    };
    if let Err(error) = account.set_needs_sign_in(true) {
        eprintln!("meteor: marking the account as signed out failed: {error}");
    }
    Err(HubError::new(ErrorCode::NeedsSignIn, lost.error.message))
}

struct FailedRestore {
    failure: RestoreFailure,
    error: HubError,
}

impl FailedRestore {
    fn transient(error: HubError) -> Self {
        Self {
            failure: RestoreFailure::Transient,
            error,
        }
    }
}

/// Everything of the client is closed again when this fails, so that its
/// stores can be replaced.
async fn client_restored_at(dir: &Path) -> Result<Arc<Client>, FailedRestore> {
    let stored = match parse_stored_session_at(dir) {
        Ok(Ok(stored)) => stored,
        Ok(Err(error)) => {
            return Err(FailedRestore {
                failure: RestoreFailure::Unrestorable,
                error: HubError::sdk("Failed to read the stored session", &error),
            });
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            let lost = AccountDir::at(dir.to_path_buf()).lost_its_session();
            return Err(FailedRestore {
                failure: if lost {
                    RestoreFailure::Unrestorable
                } else {
                    RestoreFailure::Transient
                },
                error: HubError::new(ErrorCode::NotFound, "No stored session"),
            });
        }
        Err(error) => {
            return Err(FailedRestore::transient(HubError::sdk(
                "Failed to read the stored session",
                &error,
            )));
        }
    };

    let data_path = ensure_data_path_at(dir)
        .map_err(|e| FailedRestore::transient(HubError::new(ErrorCode::Unknown, e)))?;

    let client = match main_app_client_builder(&data_path)
        .homeserver_url(&stored.homeserver_url)
        .build()
        .await
    {
        Ok(client) => Arc::new(client),
        Err(error) => {
            return Err(FailedRestore {
                failure: classify_build_error(&error),
                error: HubError::sdk("Failed to open the account's store", &error),
            });
        }
    };

    install_session_persistence_at(&client, dir.to_path_buf(), MAIN_PROCESS_LOCK_HOLDER)
        .await
        .map_err(FailedRestore::transient)?;

    let session = stored_to_auth_session(stored.session);
    if let Err(error) = client.restore_session(session).await {
        close_ended_stores(Some(client)).await;
        return Err(FailedRestore {
            failure: classify_restore_error(&error),
            error: HubError::sdk("Failed to restore the session", &error),
        });
    }
    Ok(client)
}

/// Ends the session on this device: stops sync, forgets the client and every
/// piece of per-account state, and deletes the stored session and store.
async fn teardown_local_session_at(dir: PathBuf) {
    stop_running_sync(&registry::current()).await;
    forget_local_session_at(dir).await;
}

/// What remains of ending a session once its sync has stopped.
async fn forget_local_session_at(dir: PathBuf) {
    clear_per_account_state(None, None).await;
    remove_stored_session_at(dir).await;
}

/// Makes `next`, of the account in `account`, the main client and drops every
/// piece of state the ended session's account left behind; its sync must have
/// been stopped. Every switch of the main session goes through here, so a
/// login, a restore and a sign-out all leave the same state behind. When this
/// returns nothing of the ended session runs or reaches Dart any more,
/// commands still finishing aside, which only fail. Returns the session it
/// starts.
async fn clear_per_account_state(
    next: Option<Arc<Client>>,
    account: Option<AccountDir>,
) -> Arc<Session> {
    let (ended, started) = replace_client(next, account);
    // Only after the replacement, so that work of the ended session either
    // wrote before and is cleared here, or sees that its session ended.
    ended.end_spawned_tasks().await;
    forget_ended_sessions(&ended);
    clear_room_timelines(&ended).await;
    clear_space_state(&ended);
    clear_verification_state(&ended).await;
    clear_notification_settings(&ended).await;
    close_account_index(&ended).await;
    close_ended_stores(ended.client().cloned()).await;
    started
}

/// The signed-in accounts, as the account switcher shows them.
pub async fn list_accounts() -> AccountsData {
    let running = registry::current();
    tokio::task::spawn_blocking(move || {
        let accounts = layout::signed_in_account_dirs(&app_data_dir())
            .into_iter()
            .filter_map(|(dir, card)| account_summary(&dir, card, running.account_dir()))
            .collect();
        AccountsData { accounts }
    })
    .await
    .unwrap_or_default()
}

/// Whether only a new login brings `dir` back, also before any restore tried:
/// an account that does not run may have lost its session since it last did.
fn waits_for_sign_in(dir: &AccountDir, card: &AccountCard) -> bool {
    card.needs_sign_in
        || dir.lost_its_session()
        || matches!(parse_stored_session_at(dir.path()), Ok(Err(_)))
}

fn account_summary(
    dir: &AccountDir,
    card: AccountCard,
    running: Option<&AccountDir>,
) -> Option<AccountSummaryData> {
    let (user_id, homeserver_url) = stored_identity_at(dir.path())
        .or_else(|| Some((card.user_id.clone()?, card.homeserver_url.clone()?)))?;
    let needs_sign_in = waits_for_sign_in(dir, &card);
    let avatar_file = dir.avatar_file();
    let avatar_path = (card.avatar_url.is_some()
        && card.avatar_file_url == card.avatar_url
        && avatar_file.is_file())
    .then(|| avatar_file.to_string_lossy().into_owned());
    Some(AccountSummaryData {
        id: dir.id()?.to_owned(),
        user_id,
        homeserver_url,
        display_name: card.display_name,
        avatar_url: card.avatar_url,
        avatar_path,
        is_active: running == Some(dir),
        needs_sign_in,
    })
}

/// Ends the running account's session and starts `account_id`'s. Nothing
/// of the account left behind is removed: it is restored just the same when
/// switched back to. A switch to the running account does nothing. One that
/// fails goes back to the account it left, or to any other that can start.
pub async fn switch_account(account_id: String) -> HubResult<()> {
    switch_account_in(&app_data_dir(), account_id).await
}

async fn switch_account_in(app_dir: &Path, account_id: String) -> HubResult<()> {
    let _switch = SESSION_SWITCH.lock().await;
    check_issuing_session()?;
    let Some((dir, _)) = layout::signed_in_account_dirs(app_dir)
        .into_iter()
        .find(|(dir, _)| dir.id() == Some(account_id.as_str()))
    else {
        return Err(HubError::new(ErrorCode::NotFound, "No such account"));
    };
    let current = registry::current();
    let left = current.account_dir().cloned();
    if left.as_ref() == Some(&dir) {
        return Ok(());
    }
    // Before anything stops: failing here leaves the running account as it is.
    activate_account(&dir)?;
    discard_pending_oauth_login().await;
    leave_running_account(&current).await;
    let Err(error) = restore_stored_session_at(dir.path().to_path_buf()).await else {
        return Ok(());
    };
    eprintln!("meteor: switching accounts failed: {error}");
    fall_back_from(&dir, left).await;
    Err(error)
}

/// Removes `account_id`, an account waiting for a new login, with everything
/// stored of it: the user chose to give up on what its files may still hold.
/// A running account leaves by signing out instead.
pub async fn remove_account(account_id: String) -> HubResult<()> {
    remove_account_in(&app_data_dir(), account_id).await
}

async fn remove_account_in(app_dir: &Path, account_id: String) -> HubResult<()> {
    let _switch = SESSION_SWITCH.lock().await;
    check_issuing_session()?;
    let Some((dir, card)) = layout::signed_in_account_dirs(app_dir)
        .into_iter()
        .find(|(dir, _)| dir.id() == Some(account_id.as_str()))
    else {
        return Err(HubError::new(ErrorCode::NotFound, "No such account"));
    };
    if !waits_for_sign_in(&dir, &card) {
        return Err(HubError::invalid("Only an account that lost its session"));
    }
    remove_stored_session_at(dir.path().to_path_buf()).await;
    Ok(())
}

/// Ends the running session for good, once Dart can forget its account.
async fn leave_running_account(running: &Session) {
    stop_running_sync(running).await;
    clear_per_account_state(None, None).await;
    events::account_switching(false);
}

/// `failed` could not take over from `left`, the account that ran before it.
/// Nothing runs, and Dart heard that `left` ended. With nothing left behind
/// the user is on the login page, and stays there.
async fn fall_back_from(failed: &AccountDir, left: Option<AccountDir>) {
    events::account_switching(false);
    let Some(left) = left else {
        events::session_restored(false);
        return;
    };
    let mut accounts = other_accounts(failed);
    accounts.retain(|account| *account != left);
    accounts.insert(0, left);
    if !continue_with_any_of(accounts).await {
        events::session_restored(false);
    }
}

/// Starts the first of `accounts` that can start. The caller holds
/// [`SESSION_SWITCH`], nothing runs and Dart heard that the last account
/// ended. Returns whether one started.
async fn continue_with_any_of(accounts: Vec<AccountDir>) -> bool {
    for account in accounts {
        // Nothing here is left to stop for: the marker only tells the next
        // launch which account to start, and any is better than none.
        if let Err(error) = activate_account(&account) {
            eprintln!("meteor: {error}");
        }
        match restore_stored_session_at(account.path().to_path_buf()).await {
            Ok(()) => return true,
            Err(error) => {
                eprintln!("meteor: starting another account failed: {error}");
                events::account_switching(false);
            }
        }
    }
    false
}

/// The signed-in accounts other than `account` that can start, the one to go
/// on with first. Empty for a directory outside the layout, which is what
/// tests pass.
fn other_accounts(account: &AccountDir) -> Vec<AccountDir> {
    let Some(app_dir) = account.app_dir() else {
        return Vec::new();
    };
    let main = layout::main_account_dir(app_dir);
    let mut accounts: Vec<AccountDir> = layout::signed_in_account_dirs(app_dir)
        .into_iter()
        .filter(|(dir, card)| dir != account && !waits_for_sign_in(dir, card))
        .map(|(dir, _)| dir)
        .collect();
    accounts.sort_by_key(|dir| *dir != main);
    accounts
}

/// Records what the account switcher shows of the running account while it
/// does not run. Only for work of the running session.
pub(in crate::client) async fn record_account_card(
    update: impl FnOnce(&mut AccountCard) + Send + 'static,
) {
    let Some(dir) = issuing_account_dir() else {
        return;
    };
    let written = tokio::task::spawn_blocking(move || {
        let mut card = dir.card();
        let before = card.clone();
        update(&mut card);
        if card == before {
            return Ok(());
        }
        dir.write_card(&card)
    })
    .await;
    if let Ok(Err(error)) = written {
        eprintln!("meteor: recording the account for the account switcher failed: {error}");
    }
}

/// Keeps a copy of the running account's own avatar, fetched from
/// `avatar_url`, for the account switcher.
pub(in crate::client) async fn record_account_avatar(avatar_url: String, bytes: Vec<u8>) {
    let Some(dir) = issuing_account_dir() else {
        return;
    };
    let written = tokio::task::spawn_blocking(move || {
        let mut card = dir.card();
        if card.avatar_url.as_deref() != Some(avatar_url.as_str()) {
            return Ok(());
        }
        let kept_size = std::fs::metadata(dir.avatar_file()).map_or(0, |kept| kept.len());
        if card.avatar_file_url.as_deref() == Some(avatar_url.as_str())
            && kept_size >= bytes.len() as u64
        {
            return Ok(());
        }
        layout::write_atomically(&dir.avatar_file(), &bytes)?;
        card.avatar_file_url = Some(avatar_url);
        dir.write_card(&card)
    })
    .await;
    if let Ok(Err(error)) = written {
        eprintln!("meteor: keeping the account avatar failed: {error}");
    }
}

/// The account of the session the running work belongs to, `None` once that
/// session has been replaced.
fn issuing_account_dir() -> Option<AccountDir> {
    check_issuing_session().ok()?;
    registry::running().account_dir().cloned()
}

/// Why no homeserver was found at what the user entered. Whatever went wrong
/// first, the SDK ends by asking `/versions` and drops that answer, which is
/// the one that tells about a homeserver, so the address is asked again.
async fn discovery_error(input: &str, error: &ClientBuildError) -> HubError {
    const CONTEXT: &str = "Failed to discover server";
    let failure = match error {
        ClientBuildError::InvalidServerName
        | ClientBuildError::AutoDiscovery(_)
        | ClientBuildError::Http(_) => {
            let Some(url) = probed_homeserver_url(input, error) else {
                return HubError::new(
                    ErrorCode::InvalidServerAddress,
                    format!("{CONTEXT}: {error}"),
                );
            };
            versions_failure(&url, CONTEXT)
                .await
                .unwrap_or_else(|| HubError::new(ErrorCode::Unknown, format!("{CONTEXT}: {error}")))
        }
        _ => HubError::server_address(CONTEXT, error),
    };
    if failure.code == ErrorCode::Network && !host_resolves(input).await {
        return HubError::new(ErrorCode::ServerNotFound, failure.message);
    }
    failure
}

/// The URL the SDK asked `/versions` at. Only a valid server name gets as far
/// as an error other than [`ClientBuildError::InvalidServerName`], and without
/// a scheme the SDK takes such a name to be on HTTPS.
pub(super) fn probed_homeserver_url(input: &str, error: &ClientBuildError) -> Option<url::Url> {
    homeserver_url_in(input).or_else(|| {
        if matches!(error, ClientBuildError::InvalidServerName) {
            return None;
        }
        url::Url::parse(&format!("https://{}", input.trim())).ok()
    })
}

fn homeserver_url_in(input: &str) -> Option<url::Url> {
    url::Url::parse(input.trim())
        .ok()
        .filter(|url| matches!(url.scheme(), "http" | "https") && url.has_host())
}

async fn versions_failure(url: &url::Url, context: &str) -> Option<HubError> {
    let client = Client::builder()
        .homeserver_url(url.as_str())
        .build()
        .await
        .map_err(|error| HubError::server_address(context, &error));
    let client = match client {
        Ok(client) => client,
        Err(error) => return Some(error),
    };
    client
        .fetch_server_versions(Some(RequestConfig::new().disable_retry()))
        .await
        .err()
        .map(|error| HubError::server_address(context, &error))
}

/// Connection errors do not tell a name that does not resolve from a server
/// that does not answer, so the name is looked up on its own.
async fn host_resolves(input: &str) -> bool {
    let url = homeserver_url_in(input)
        .or_else(|| url::Url::parse(&format!("https://{}", input.trim())).ok());
    let Some(url) = url else {
        return true;
    };
    let (Some(url::Host::Domain(domain)), Some(port)) = (url.host(), url.port_or_known_default())
    else {
        return true;
    };
    tokio::net::lookup_host((domain, port)).await.is_ok()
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
                error: Some(discovery_error(&server_name_or_url, &e).await),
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

/// How this session appears in other clients' session lists, e.g.
/// "Meteor (Linux)".
fn device_display_name() -> String {
    format!("Meteor ({})", platform_name(std::env::consts::OS))
}

fn platform_name(os: &str) -> &str {
    match os {
        "linux" => "Linux",
        "android" => "Android",
        "ios" => "iOS",
        "macos" => "macOS",
        "windows" => "Windows",
        other => other,
    }
}

/// `expected_user_id` is the account a login must end up in, for signing in
/// again to one that lost its session.
pub async fn login(
    homeserver_url: String,
    username: String,
    password: String,
    expected_user_id: Option<String>,
) -> LoginResponse {
    login_as_device(homeserver_url, username, password, None, expected_user_id).await
}

/// Tests pick the device ID because the SDK settles concurrent verification
/// starts by comparing device IDs.
///
/// Signs in to an account of its own directory and switches to it once it
/// succeeds; the account running until then keeps running if it fails and
/// stays signed in either way.
pub(in crate::client) async fn login_as_device(
    homeserver_url: String,
    username: String,
    password: String,
    device_id: Option<&str>,
    expected_user_id: Option<String>,
) -> LoginResponse {
    let _switch = SESSION_SWITCH.lock().await;
    let result = password_login_to_new_account(
        homeserver_url,
        username,
        password,
        device_id,
        expected_user_id,
    )
    .await;
    let response = LoginResponse {
        success: result.is_ok(),
        error: result.err(),
    };
    if response.success {
        events::login_completed(&response);
    }
    response
}

async fn password_login_to_new_account(
    homeserver_url: String,
    username: String,
    password: String,
    device_id: Option<&str>,
    expected_user_id: Option<String>,
) -> HubResult<()> {
    check_issuing_session()?;
    finish_layout_migration().await?;
    url::Url::parse(&homeserver_url)
        .map_err(|e| HubError::invalid(format!("Invalid homeserver URL: {e}")))?;
    validate_login_username(&username)?;

    let dir = layout::new_login_dir(&app_data_dir());
    let client = match signed_in_password_client(
        dir.path(),
        &homeserver_url,
        &username,
        &password,
        device_id,
    )
    .await
    {
        Ok(client) => client,
        Err(error) => {
            remove_stored_session_at(dir.path().to_path_buf()).await;
            return Err(error);
        }
    };
    start_password_account(client, dir, expected_user_id).await
}

/// Refuses a login holding a refresh token. The session persistence comes only
/// after that, so that nothing a refused login still does can write a session
/// into the directory it leaves.
async fn start_password_account(
    client: Arc<Client>,
    dir: AccountDir,
    expected_user_id: Option<String>,
) -> HubResult<()> {
    let path = dir.path().to_path_buf();
    if holds_refresh_token(&client) {
        abandon_new_login(client, path).await;
        return Err(HubError::new(
            ErrorCode::RefreshTokensRequired,
            "The homeserver issued a refresh token for a password login",
        ));
    }
    if let Err(error) =
        install_session_persistence_at(&client, path.clone(), MAIN_PROCESS_LOCK_HOLDER).await
    {
        abandon_new_login(client, path).await;
        return Err(error);
    }
    start_new_account(client, dir, expected_user_id).await
}

/// A password login never asks for a refresh token, so one that comes anyway
/// means the server insists on them. Refreshing such a session is not safe:
/// the SDK has no cross-process lock for it, so the main app and a
/// notification process could spend the same token and sign the user out.
fn holds_refresh_token(client: &Client) -> bool {
    client
        .session_tokens()
        .is_some_and(|tokens| tokens.refresh_token.is_some())
}

/// A client signed in to the account in `dir`, whose session is not stored
/// yet.
async fn signed_in_password_client(
    dir: &Path,
    homeserver_url: &str,
    username: &str,
    password: &str,
    device_id: Option<&str>,
) -> HubResult<Arc<Client>> {
    let data_path = ensure_data_path_at(dir).map_err(|e| HubError::new(ErrorCode::Unknown, e))?;
    let client = password_login_client_builder(&data_path)
        .homeserver_url(homeserver_url)
        .build()
        .await
        .map(Arc::new)
        .map_err(|e| HubError::sdk("Failed to build client", &e))?;
    ensure_sliding_sync_supported(&client).await?;
    password_login(&client, username, password, device_id).await?;
    Ok(client)
}

/// Stores the session `client` just signed in to under `dir` and makes it the
/// running account. The caller holds [`SESSION_SWITCH`]. An account the app
/// is already signed in to is signed out again instead, so that it never runs
/// from two directories that would each refresh its tokens, unless the login
/// is what that account was waiting for: then it replaces that account.
async fn start_new_account(
    client: Arc<Client>,
    dir: AccountDir,
    expected_user_id: Option<String>,
) -> HubResult<()> {
    let path = dir.path().to_path_buf();
    // Only the server knows which account a username or a browser login ends
    // up in, so this can't be told before the login.
    if let Some(expected) = expected_user_id
        && client.user_id().map(|user_id| user_id.as_str()) != Some(expected.as_str())
    {
        abandon_new_login(client, path).await;
        return Err(HubError::new(
            ErrorCode::WrongAccount,
            format!("This login is not {expected}"),
        ));
    }
    let app_dir = dir.app_dir().map_or_else(app_data_dir, Path::to_path_buf);
    let same_user = client
        .user_id()
        .map(|user_id| accounts_of_user(&app_dir, user_id.as_str()))
        .unwrap_or_default();
    if same_user
        .iter()
        .any(|(account, card)| !waits_for_sign_in(account, card))
    {
        abandon_new_login(client, path).await;
        return Err(HubError::new(
            ErrorCode::AccountExists,
            "This account is already signed in",
        ));
    }
    if let Err(error) = persist_client_session_at(&path, &client) {
        drop(client);
        remove_stored_session_at(path).await;
        return Err(not_persisted(error));
    }
    let card = AccountCard {
        added_at: same_user
            .first()
            .map_or_else(layout::now_in_seconds, |(_, card)| card.added_at),
        user_id: client.user_id().map(ToString::to_string),
        homeserver_url: Some(client.homeserver().to_string()),
        ..AccountCard::default()
    };
    if let Err(error) = dir.write_card(&card) {
        eprintln!("meteor: recording the new account failed: {error}");
    }
    if let Err(error) = dir.unmark_for_discard() {
        abandon_new_login(client, path).await;
        return Err(not_persisted(error.to_string()));
    }
    // Before anything stops: failing here leaves the running account as it is.
    if let Err(error) = activate_account(&dir) {
        abandon_new_login(client, path).await;
        return Err(error);
    }
    let left = registry::current().account_dir().cloned();
    if let Err(error) = start_sync(client, dir.clone()).await {
        teardown_local_session_at(path).await;
        // Dart left the account that ran once the switch began, and only
        // hears of the next account, or of there being none, from here.
        if left.is_some() {
            fall_back_from(&dir, left).await;
        }
        return Err(error);
    }
    for (replaced, _) in same_user {
        retire_replaced_account(replaced, dir.clone()).await;
    }
    Ok(())
}

/// Ends `replaced`, whose user just signed in again as `successor`. Only its
/// session goes: its stores may hold keys found nowhere else, so they move
/// to `successor`, and the account stays as it is if that fails.
async fn retire_replaced_account(replaced: AccountDir, successor: AccountDir) {
    let moving = replaced.clone();
    let moved = tokio::task::spawn_blocking(move || {
        let _layout = moving.app_dir().map(layout::take_layout).transpose()?;
        successor.take_stores_of(&moving)
    })
    .await;
    match moved {
        Ok(Ok(())) => remove_stored_session_at(replaced.path().to_path_buf()).await,
        Ok(Err(error)) => eprintln!("meteor: keeping the replaced stores failed: {error}"),
        Err(error) => eprintln!("meteor: keeping the replaced stores failed: {error}"),
    }
}

/// Signs `client` out again and removes what its login left in `dir`.
async fn abandon_new_login(client: Arc<Client>, dir: PathBuf) {
    if let Err(error) = revoke_remote_session(client.clone()).await {
        eprintln!("meteor: signing out a login that can't go on failed: {error}");
    }
    drop(client);
    remove_stored_session_at(dir).await;
}

/// Every signed-in account of `user_id`, also one whose session file can only
/// be told from its card.
fn accounts_of_user(app_dir: &Path, user_id: &str) -> Vec<(AccountDir, AccountCard)> {
    layout::signed_in_account_dirs(app_dir)
        .into_iter()
        .filter(|(dir, card)| {
            stored_identity_at(dir.path()).map_or(card.user_id.as_deref() == Some(user_id), |id| {
                id.0 == user_id
            })
        })
        .collect()
}

/// Makes `dir` the account the next launch starts.
fn activate_account(dir: &AccountDir) -> HubResult<()> {
    let app_dir = dir.app_dir().map_or_else(app_data_dir, Path::to_path_buf);
    layout::set_active_account(&app_dir, dir)
        .map_err(|error| HubError::sdk("Failed to remember the active account", &error))
}

/// A full user ID is checked before anything touches the network; a bare
/// username is left to the homeserver.
fn validate_login_username(username: &str) -> HubResult<()> {
    if username.starts_with('@') {
        matrix_sdk::ruma::UserId::parse(username)
            .map_err(|e| HubError::invalid(format!("Invalid user ID: {e}")))?;
    }
    Ok(())
}

/// A bare username goes out as the localpart of `m.id.user`, which the
/// homeserver completes with its own server name: the client cannot know that
/// name, since the host of the client API URL often differs from it (e.g.
/// matrix.org is served from matrix-client.matrix.org).
async fn password_login(
    client: &Client,
    username: &str,
    password: &str,
    device_id: Option<&str>,
) -> HubResult<()> {
    let mut login = client
        .matrix_auth()
        .login_username(username, password)
        .initial_device_display_name(&device_display_name());
    if let Some(device_id) = device_id {
        login = login.device_id(device_id);
    }
    login.send().await.map(|_| ()).map_err(|e| HubError {
        code: categorize_login(&e),
        ..HubError::sdk("Login failed", &e)
    })
}

/// Always succeeds: once the user chose to leave this device, being signed out
/// locally is what matters. When the homeserver cannot be reached the access
/// token stays valid there until the device is removed from another session,
/// which is only worth a log line.
pub async fn logout() {
    // A logout queued behind a switch would otherwise sign out the account
    // that replaced the one the user chose to leave.
    let Ok(session) = issuing_session_slot().await else {
        return;
    };
    let Some(account) = session.account_dir() else {
        events::logged_out();
        return;
    };
    sign_out_at(
        account.path().to_path_buf(),
        session.client().cloned(),
        revoke_remote_session,
        events::logged_out,
    )
    .await;
}

async fn revoke_remote_session(client: Arc<Client>) -> Result<(), String> {
    match tokio::time::timeout(REMOTE_LOGOUT_TIMEOUT, client.logout()).await {
        Ok(result) => result.map_err(|error| error.to_string()),
        Err(_) => Err(format!("no answer within {REMOTE_LOGOUT_TIMEOUT:?}")),
    }
}

/// Ends `session`, the one that was current when the caller decided to end
/// it. A request that waited behind another switch finds that session already
/// gone, possibly replaced by a new login, and must leave things as they are:
/// it neither tears anything down nor announces a second logout.
///
/// The remote logout and the `logged_out` announcement are injected so tests
/// can simulate an unreachable homeserver without a Dart port.
async fn sign_out_at<Revoke, Revoking>(
    dir: PathBuf,
    session: Option<Arc<Client>>,
    revoke_remotely: Revoke,
    announce: fn(),
) where
    Revoke: FnOnce(Arc<Client>) -> Revoking,
    Revoking: Future<Output = Result<(), String>>,
{
    let _switch = SESSION_SWITCH.lock().await;
    let current = registry::current().client().cloned();
    let still_current = match (&session, &current) {
        (Some(session), Some(current)) => Arc::ptr_eq(session, current),
        (None, None) => true,
        _ => false,
    };
    if !still_current {
        return;
    }
    stop_running_sync(&registry::current()).await;
    if let Some(client) = current
        && let Err(error) = revoke_remotely(client).await
    {
        eprintln!("meteor: remote logout failed, signing out locally only: {error}");
    }
    forget_local_session_at(dir.clone()).await;
    let others = other_accounts(&AccountDir::at(dir));
    if others.is_empty() {
        announce();
        return;
    }
    events::account_switching(true);
    if !continue_with_any_of(others).await {
        events::session_restored(false);
    }
}

/// Drops the local session of `client` after the server has already
/// invalidated it (e.g. the account was deactivated), so there is nothing left
/// to log out remotely.
pub(in crate::client) async fn discard_invalidated_session(client: Arc<Client>) {
    if let Some(account) = registry::running().account_dir() {
        discard_invalidated_session_at(account.path().to_path_buf(), client).await;
    }
}

async fn discard_invalidated_session_at(dir: PathBuf, client: Arc<Client>) {
    sign_out_at(dir, Some(client), |_| async { Ok(()) }, events::logged_out).await;
}

/// Ends `client`'s session after the server rejected its refresh token,
/// unless the session stored under `dir` holds other tokens that may still
/// be valid (see [`StoredSession::replaced_tokens`]): then the session is
/// restarted from those, as relaunching the app would. When the storage
/// fails, nothing proves the session is over, so it stays on disk for the
/// next launch to try again.
async fn end_rejected_session_at(dir: PathBuf, client: Arc<Client>) {
    match restart_with_other_stored_tokens_at(dir.clone(), &client).await {
        TokenAdoption::NoOtherTokens => discard_invalidated_session_at(dir, client).await,
        TokenAdoption::Adopted | TokenAdoption::StorageFailed => {}
    }
}

/// A session that has already been replaced is left alone and counts as
/// [`TokenAdoption::Adopted`].
async fn restart_with_other_stored_tokens_at(dir: PathBuf, client: &Arc<Client>) -> TokenAdoption {
    let _switch = SESSION_SWITCH.lock().await;
    let still_current = registry::current()
        .client()
        .is_some_and(|current| Arc::ptr_eq(current, client));
    if !still_current {
        return TokenAdoption::Adopted;
    }
    let Some(rejected) = client.session_tokens() else {
        return TokenAdoption::NoOtherTokens;
    };
    let adoption = adopt_other_stored_tokens(dir.clone(), rejected).await;
    if adoption == TokenAdoption::Adopted {
        eprintln!("meteor: refresh token rejected, restarting from the other stored tokens");
        stop_running_sync(&registry::current()).await;
        clear_per_account_state(None, None).await;
        report_restore(restore_stored_session_at(dir).await);
    }
    adoption
}

/// Starts an OAuth login to an account of its own directory, which like a
/// password login only replaces the running account once it succeeds.
pub async fn oauth_login(
    server_name_or_url: String,
    expected_user_id: Option<String>,
) -> OAuthLoginUrlResponse {
    let _switch = SESSION_SWITCH.lock().await;
    let ready = match check_issuing_session() {
        Ok(()) => finish_layout_migration().await,
        Err(error) => Err(error),
    };
    if let Err(error) = ready {
        return OAuthLoginUrlResponse {
            success: false,
            auth_url: None,
            redirect_uri: None,
            error: Some(error),
        };
    }
    discard_pending_oauth_login().await;
    let dir = layout::new_login_dir(&app_data_dir());
    let response = start_oauth_login(server_name_or_url, &dir, expected_user_id).await;
    if !response.success {
        remove_stored_session_at(dir.path().to_path_buf()).await;
    }
    response
}

async fn start_oauth_login(
    server_name_or_url: String,
    dir: &AccountDir,
    expected_user_id: Option<String>,
) -> OAuthLoginUrlResponse {
    let data_path = match ensure_data_path_at(dir.path()) {
        Ok(path) => path,
        Err(e) => {
            return OAuthLoginUrlResponse {
                success: false,
                auth_url: None,
                redirect_uri: None,
                error: Some(HubError::new(ErrorCode::Unknown, e)),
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

    if let Err(error) =
        install_session_persistence_at(&client, dir.path().to_path_buf(), MAIN_PROCESS_LOCK_HOLDER)
            .await
    {
        return OAuthLoginUrlResponse {
            success: false,
            auth_url: None,
            redirect_uri: None,
            error: Some(error),
        };
    }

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

    let cancel = CancellationToken::new();
    let login = registry::next_oauth_login_id();
    registry::set_pending_oauth(PendingOAuthLogin {
        id: login,
        client,
        dir: dir.path().to_path_buf(),
        expected_user_id,
        state,
        cancel: cancel.clone(),
    });

    if let Some(listener) = listener {
        let redirect_base = redirect_uri.to_string();
        let redirect_base = redirect_base.trim_end_matches('/').to_owned();
        // Not one of the session's tasks: completing the login ends that
        // session, which waits for all of those.
        tokio::spawn(inheriting_session(async move {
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
                    fail_oauth_login(login, invalid_redirect()).await;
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
                fail_oauth_login(login, invalid_redirect()).await;
                return;
            };

            let full_url = format!("{}{}", redirect_base, path);

            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n<!DOCTYPE html><html><body style=\"text-align:center;font-family:sans-serif;padding:2em\"><h1>Login completed</h1><p>You can close this tab and return to Meteor.</p></body></html>";
            let _ = stream.write_all(response.as_bytes()).await;
            let _ = stream.shutdown().await;

            let parsed_url = match url::Url::parse(&full_url) {
                Ok(u) => u,
                Err(e) => {
                    fail_oauth_login(login, unparsable_redirect(&e)).await;
                    return;
                }
            };

            complete_oauth_login(login, parsed_url).await;
        }));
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

/// Finishes OAuth login `login` with the redirect the browser came back
/// with, unless that login was discarded while the redirect waited here.
async fn complete_oauth_login(login: u64, url: url::Url) {
    let _switch = SESSION_SWITCH.lock().await;
    let Some(pending) = registry::take_pending_oauth_login(login) else {
        return;
    };
    // Whatever replaced the session this login waited in reports for itself.
    if check_issuing_session().is_err() {
        discard_unfinished_login(pending).await;
        return;
    }
    if let Err(e) = pending.client.oauth().finish_login(url.into()).await {
        discard_unfinished_login(pending).await;
        report_oauth_login_failed(HubError::sdk("OAuth login failed", &e));
        return;
    }
    let PendingOAuthLogin {
        client,
        dir,
        expected_user_id,
        ..
    } = pending;

    // OAuth has no initial device name; the authorization server names the
    // device after the client, if at all. A failed rename leaves that name
    // and must not fail the login.
    if let Some(device_id) = client.device_id()
        && let Err(error) = client
            .rename_device(device_id, &device_display_name())
            .await
    {
        eprintln!("meteor: naming the new OAuth session failed: {error}");
    }

    let result = start_new_account(client, AccountDir::at(dir), expected_user_id).await;
    events::login_completed(&LoginResponse {
        success: result.is_ok(),
        error: result.err(),
    });
}

/// Ends OAuth login `login` with `error`, unless it was discarded already.
async fn fail_oauth_login(login: u64, error: HubError) {
    let _switch = SESSION_SWITCH.lock().await;
    if let Some(pending) = registry::take_pending_oauth_login(login) {
        discard_unfinished_login(pending).await;
        report_oauth_login_failed(error);
    }
}

fn report_oauth_login_failed(error: HubError) {
    events::login_completed(&LoginResponse {
        success: false,
        error: Some(error),
    });
}

fn invalid_redirect() -> HubError {
    HubError::invalid("Invalid redirect from browser")
}

fn unparsable_redirect(error: &url::ParseError) -> HubError {
    HubError::invalid(format!("Failed to parse redirect URL: {error}"))
}

/// Writing the session file failed, which only the local disk can cause.
fn not_persisted(error: String) -> HubError {
    HubError::new(
        ErrorCode::Unknown,
        format!("Failed to persist session: {error}"),
    )
}

pub async fn oauth_complete_from_redirect(redirect_url: String) {
    let Some(login) = registry::pending_oauth_id() else {
        report_oauth_login_failed(HubError::invalid("No pending OAuth login to complete"));
        return;
    };

    let parsed_url = match url::Url::parse(&redirect_url) {
        Ok(u) => u,
        Err(e) => {
            fail_oauth_login(login, unparsable_redirect(&e)).await;
            return;
        }
    };

    complete_oauth_login(login, parsed_url).await;
}

pub async fn oauth_abort_login() {
    let _switch = SESSION_SWITCH.lock().await;
    if let Some(pending) = registry::take_pending_oauth() {
        let _ = pending.client.oauth().abort_login(&pending.state).await;
        discard_unfinished_login(pending).await;
    }
}

/// Drops the OAuth login waiting for the browser, if any, with the account
/// directory it was going to sign in to.
async fn discard_pending_oauth_login() {
    if let Some(pending) = registry::take_pending_oauth() {
        discard_unfinished_login(pending).await;
    }
}

/// The caller holds [`SESSION_SWITCH`], which a redirect already on its way
/// waits for before it finds out that its login is gone.
async fn discard_unfinished_login(pending: PendingOAuthLogin) {
    let PendingOAuthLogin {
        client,
        dir,
        cancel,
        ..
    } = pending;
    cancel.cancel();
    drop(client);
    remove_stored_session_at(dir).await;
}

async fn start_sync(client: Arc<Client>, account: AccountDir) -> HubResult<()> {
    let dir = account.path().to_path_buf();
    let (session, tasks) = install_client(&client, account).await;
    run_session(client, session, &tasks, dir).await
}

/// Makes `client` the main client once the session it replaces has stopped,
/// dropping that session's state. Returns the session it starts and the
/// tasks it runs, which exist before anyone hears of the session so that
/// whatever it starts, e.g. a verification, has somewhere to run. Replacing
/// another account's session is a switch, which Dart hears of once nothing
/// of that account can follow and before anything of the new one.
async fn install_client(client: &Arc<Client>, account: AccountDir) -> (u64, SessionTasks) {
    let replaced = registry::current();
    if replaced.client().is_some() {
        leave_running_account(&replaced).await;
    } else {
        stop_running_sync(&replaced).await;
    }
    let started = clear_per_account_state(Some(client.clone()), Some(account)).await;
    (started.id(), start_running_sync(&started).await)
}

/// Starts sync and every background worker of `client`, installed as
/// `session` with `tasks`, whose session is stored under `dir`.
async fn run_session(
    client: Arc<Client>,
    session: u64,
    tasks: &SessionTasks,
    dir: PathBuf,
) -> HubResult<()> {
    let _ = client.event_cache().subscribe();
    register_verification_handlers(&client);
    start_notification_settings(&client, tasks).await;

    // Send the locally cached room list before any network work so the UI is
    // usable immediately; e2ee initialization may block on the network.
    push_room_list_update_for_client(&client).await;

    spawn_room_list_refresh_worker(client.clone(), tasks);
    spawn_presence_batch_worker(session, tasks);
    spawn_read_receipt_retry_worker(session, tasks);
    spawn_own_presence_heartbeat(client.clone(), tasks);
    let left_elsewhere = LeftElsewhereChecks::spawn(client.clone(), tasks);
    spawn_send_queue_resumer(client.clone(), session, left_elsewhere.clone(), tasks);
    // Subscribed before the first sync request so a token revoked while the
    // app was closed cannot be reported before anyone listens.
    spawn_key_backup_listener(client.clone(), tasks);
    spawn_session_invalidation_listener(client.clone(), dir, tasks);
    start_sync_service(client.clone(), left_elsewhere, tasks).await?;

    spawn_recovery_state_listener(client.clone(), tasks);
    spawn_identity_changes_listener(client.clone(), tasks);
    spawn_ignored_users_listener(client.clone(), tasks);
    spawn_preview_recovery(client.clone(), tasks);
    spawn_image_pack_listener(&client, tasks);
    spawn_emoji_preferences_listener(client, tasks);

    Ok(())
}

/// The SDK broadcasts `UnknownToken` once the access token is rejected and
/// could not be refreshed. When the session is truly revoked, tear it down and
/// send Dart back to the login page instead of letting the sync service retry
/// forever, unless the stored session still has other tokens to try.
fn spawn_session_invalidation_listener(client: Arc<Client>, dir: PathBuf, tasks: &SessionTasks) {
    let mut changes = client.subscribe_to_session_changes();
    tasks.spawn(async move {
        loop {
            match changes.recv().await {
                Ok(SessionChange::UnknownToken(data)) => {
                    if !session_was_revoked(&client, &data).await {
                        continue;
                    }
                    // Not one of the session's tasks: ending the session
                    // waits for all of those, this one included.
                    tokio::spawn(end_rejected_session_at(dir, client));
                    break;
                }
                Ok(SessionChange::TokensRefreshed) => {}
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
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
    if !holds_refresh_token(client) {
        return true;
    }
    match client.refresh_access_token().await {
        Ok(()) => false,
        Err(error) => classify_refresh_error(&error) == SessionValidity::Invalid,
    }
}

fn spawn_ignored_users_listener(client: Arc<Client>, tasks: &SessionTasks) {
    tasks.spawn(async move {
        let mut subscriber = client.subscribe_to_ignore_user_list_changes();
        while let Some(user_ids) = subscriber.next().await {
            events::ignored_users(&registry::running(), &user_ids);
        }
    });
}

/// Non-blocking peek at the main session, for entry points that run outside
/// the hub runtime (e.g. the push notification fetcher called from a
/// background isolate).
pub(in crate::client) fn running_session() -> Arc<Session> {
    registry::current()
}

/// Drops the state that work of an ended session can still be writing,
/// such as lookups and transfers it started. Runs only once the session has
/// been replaced, so that such work either wrote before and is cleared here,
/// or sees that its session ended and drops what it would have written.
fn forget_ended_sessions(ended: &Session) {
    crate::client::media::transfers::reset_for_new_session(ended, current_session());
    crate::client::image_packs::room_requests::forget_pack_connection(ended);
    clear_presence_state(ended);
    clear_pending_media_spoilers(ended);
    crate::client::timeline::read_receipt_retries::clear_failed_read_receipts(ended);
}

/// Starts a new session for `client`, returning the ended and the started one.
fn replace_client(
    client: Option<Arc<Client>>,
    account: Option<AccountDir>,
) -> (Arc<Session>, Arc<Session>) {
    let (ended, started) = registry::replace(client, account);
    crate::client::media::cache::void_media_leases_of_ended_sessions(started.id());
    registry::reissue_in(&started);
    (ended, started)
}

/// The session commands issued right now belong to. Read it synchronously
/// where the command is issued, not once it runs.
pub fn current_session() -> u64 {
    registry::current().id()
}

/// Stands in for a login or logout replacing the session, for tests of
/// commands that must not outlive the session they were issued in.
#[cfg(test)]
pub(in crate::client) fn replace_session_for_tests() {
    registry::renumber_for_tests();
}

/// Ends the running session as quitting the app does, leaving its stores on
/// disk for [`try_restore_session`].
#[cfg(test)]
pub(in crate::client) async fn stop_session_for_tests() {
    let _switch = SESSION_SWITCH.lock().await;
    leave_running_account(&registry::current()).await;
    clear_per_account_state(None, None).await;
}

/// Tests that install a main session share the registry's current session.
#[cfg(test)]
pub(crate) static MAIN_SESSION_TESTS: Lazy<Mutex<()>> = Lazy::new(|| Mutex::new(()));

/// Installs `client` as the main client like a login or logout does, without
/// touching any store, and returns the session it ended, which is left to
/// the test to tear down. Hold [`MAIN_SESSION_TESTS`] while it is installed.
#[cfg(test)]
pub(crate) async fn replace_client_for_tests(client: Option<Arc<Client>>) -> Arc<Session> {
    replace_client(client, None).0
}

/// Runs `command` as issued in `session`, which binds every
/// [`current_client`] and [`check_issuing_session`] in it to that session.
pub async fn run_in_session<F: Future>(session: u64, command: F) -> F::Output {
    registry::run_issued(session, None, command).await
}

/// Runs `command` as issued now, by the account in the main slot: it works
/// in that account's session, and fails like [`current_client`] once that
/// session has been replaced. Takes the session synchronously, where the
/// command is issued, not once it runs.
pub fn issue<F: Future>(command: F) -> impl Future<Output = F::Output> {
    let session = registry::current();
    registry::run_issued(session.id(), Some(session), command)
}

#[derive(Debug, PartialEq, Eq)]
enum ClientUnavailable {
    NotLoggedIn,
    SessionReplaced,
}

impl From<ClientUnavailable> for HubError {
    fn from(unavailable: ClientUnavailable) -> Self {
        match unavailable {
            ClientUnavailable::NotLoggedIn => {
                HubError::new(ErrorCode::SessionEnded, "Not logged in")
            }
            ClientUnavailable::SessionReplaced => HubError::new(
                ErrorCode::SessionEnded,
                "The session the command was issued in has ended",
            ),
        }
    }
}

/// The signed-in user of `client`, which only a client that was never
/// logged in lacks.
pub(in crate::client) fn own_user_id(client: &Client) -> HubResult<&matrix_sdk::ruma::UserId> {
    client
        .user_id()
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

/// The session the running command was issued in, `None` outside commands.
pub(in crate::client) fn issuing_session() -> Option<u64> {
    registry::issuing_id()
}

fn ensure_session_is(
    generation: u64,
    issuing_session: Option<u64>,
) -> Result<(), ClientUnavailable> {
    if issuing_session.is_some_and(|session| session != generation) {
        return Err(ClientUnavailable::SessionReplaced);
    }
    Ok(())
}

fn client_of_session(
    slot: &Option<Arc<Client>>,
    generation: u64,
    issuing_session: Option<u64>,
) -> Result<Arc<Client>, ClientUnavailable> {
    ensure_session_is(generation, issuing_session)?;
    slot.clone().ok_or(ClientUnavailable::NotLoggedIn)
}

/// Fails once the session the running command was issued in has been
/// replaced. Anything a command takes from a cache of session state (an
/// active verification, a timeline) must pass this after taking it, or while
/// holding the cache's lock: the next session only fills those caches once
/// it has been installed, so whatever was taken before still belongs to the
/// command's session. Work started by a session, its tasks and event handlers
/// among them, is bound to that session like a command, see
/// [`registry::inheriting_session`]; work outside any session always passes.
pub(in crate::client) fn check_issuing_session() -> HubResult<()> {
    check_session(issuing_session())
}

/// Like [`check_issuing_session`] for work that outlives the command that
/// started it, such as a download several commands wait for: fails once
/// `session` has been replaced. `None` is bound to no session.
pub(in crate::client) fn check_session(session: Option<u64>) -> HubResult<()> {
    ensure_session_is(current_session(), session).map_err(HubError::from)
}

/// The main client, as seen by the session the running command was issued
/// in: once that session has been replaced this fails instead of handing out
/// the next account's client, so a command queued by one account never acts
/// as another. The only way commands reach the client; outside commands it is
/// simply the current one.
pub(in crate::client) async fn current_client() -> HubResult<Arc<Client>> {
    let current = registry::current();
    client_of_session(&current.client().cloned(), current.id(), issuing_session())
        .map_err(HubError::from)
}

/// The session of the running command. Fails like [`current_client`] once it
/// has been replaced.
async fn issuing_session_slot() -> Result<Arc<Session>, ClientUnavailable> {
    let current = registry::current();
    ensure_session_is(current.id(), issuing_session())?;
    Ok(current)
}

/// Clients share no identity to compare, but every login gets its own device.
pub(in crate::client) fn is_same_session(client: &Client, other: &Client) -> bool {
    client
        .session_meta()
        .is_some_and(|meta| other.session_meta() == Some(meta))
}

#[cfg(test)]
#[path = "token_conflict_tests.rs"]
mod token_conflict_tests;

#[cfg(test)]
#[path = "account_switch_tests.rs"]
mod account_switch_tests;

#[cfg(test)]
#[path = "password_login_tests.rs"]
mod password_login_tests;

#[cfg(test)]
#[path = "legacy_password_refresh_tests.rs"]
mod legacy_password_refresh_tests;

#[cfg(test)]
#[path = "store_damage_tests.rs"]
mod store_damage_tests;

#[cfg(test)]
mod tests {
    use super::{
        ClientUnavailable, DATA_DIR, DOOMED_DATA_DIR, MAIN_SESSION_TESTS, RestoreFailure,
        SESSION_FILE, SESSION_SWITCH, classify_build_error, classify_restore_error,
        client_of_session, configure_app_data_dir, current_session, install_client,
        install_session_persistence_at, list_accounts, login, logout, main_app_client_builder,
        password_login, platform_name, replace_client, replace_client_for_tests,
        replace_session_for_tests, run_in_session, settle_account, sign_out_at, start_running_sync,
        stop_running_sync, switch_account, teardown_local_session_at, validate_login_username,
    };
    use crate::client::session::{layout::AccountDir, registry};
    use crate::client::{
        rooms::notification_modes::{
            notification_settings_installed_for_tests, start_notification_settings,
        },
        session::tasks::SessionTasks,
        testing::{
            homeserver::{ROOM_ID, read_request, routed_client},
            scratch_dir,
        },
    };
    use crate::error::{ErrorCode, HubError};
    use matrix_sdk::{
        Client, SessionMeta, SessionTokens,
        authentication::matrix::MatrixSession,
        ruma::{UserId, owned_device_id, owned_user_id},
    };
    use serde_json::{Value, json};
    use std::{
        path::Path,
        sync::{
            Arc,
            atomic::{AtomicBool, AtomicUsize, Ordering},
        },
        time::Duration,
    };
    use tokio::{io::AsyncWriteExt, net::TcpListener, sync::Notify};

    /// Nothing listens on port 1, so any request fails with "connection refused".
    const UNREACHABLE_HOMESERVER: &str = "http://127.0.0.1:1";

    fn leave_store_files(dir: &std::path::Path, store: &str) {
        let database = dir.join(store).join("matrix-sdk-crypto.sqlite3");
        let created = database
            .parent()
            .map(std::fs::create_dir_all)
            .and_then(Result::ok)
            .and_then(|()| std::fs::write(&database, "old account").ok());
        assert!(created.is_some(), "could not create {}", database.display());
    }

    /// A removal interrupted after the session file was deleted, e.g. by a
    /// crash, left the old account's store behind, marked as meant to go.
    #[test]
    fn an_interrupted_store_removal_is_finished_on_the_next_start() {
        let dir = scratch_dir("orphaned-store");
        leave_store_files(&dir, DATA_DIR);
        leave_store_files(&dir, DOOMED_DATA_DIR);
        let account = AccountDir::at(dir.to_path_buf());
        let marked = account.mark_for_discard();
        assert!(marked.is_ok(), "{marked:?}");

        settle_account(&account);

        let left = (
            dir.join(DATA_DIR).exists(),
            dir.join(DOOMED_DATA_DIR).exists(),
        );
        assert_eq!(left, (false, false));
    }

    #[test]
    fn the_store_of_a_stored_session_survives_the_start() {
        let dir = scratch_dir("owned-store");
        leave_store_files(&dir, DATA_DIR);
        leave_store_files(&dir, DOOMED_DATA_DIR);
        let written = std::fs::write(dir.join(SESSION_FILE), "{}");
        assert!(written.is_ok(), "{written:?}");

        settle_account(&AccountDir::at(dir.to_path_buf()));

        let left = (
            dir.join(DATA_DIR).exists(),
            dir.join(DOOMED_DATA_DIR).exists(),
        );
        assert_eq!(left, (true, false));
    }

    /// A login or restore replacing a session leaves the same state behind
    /// as signing out of it.
    #[tokio::test]
    async fn a_conflicting_migration_blocks_restore_cleanup_and_login() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let dir = scratch_dir("conflict");
        let foreign_store = dir.join("accounts").join("migrated").join(DATA_DIR);
        let created = std::fs::create_dir_all(&foreign_store)
            .and_then(|()| std::fs::create_dir_all(dir.join(DATA_DIR)))
            .and_then(|()| std::fs::write(dir.join(SESSION_FILE), "{}"));
        assert!(created.is_ok(), "{created:?}");

        configure_app_data_dir(dir.to_string_lossy().into_owned()).await;
        let response = login(
            "http://localhost".to_owned(),
            "user".to_owned(),
            "pw".to_owned(),
            None,
        )
        .await;

        assert!(!response.success);
        assert!(registry::current().client().is_none());
        assert!(foreign_store.is_dir());
        assert!(dir.join(SESSION_FILE).is_file());
        assert!(dir.join(DATA_DIR).is_dir());
    }

    #[tokio::test]
    async fn a_login_issued_in_a_replaced_session_is_rejected_and_replaces_nothing() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let issued_in = current_session();
        replace_client_for_tests(None).await;
        let running = start_running_sync(&registry::current()).await;
        let installed = current_session();

        let response = run_in_session(
            issued_in,
            login(
                "not a url".to_owned(),
                "user".to_owned(),
                "pw".to_owned(),
                None,
            ),
        )
        .await;

        assert_eq!(
            response.error.map(|error| error.code),
            Some(ErrorCode::SessionEnded)
        );
        assert_eq!(current_session(), installed);
        assert!(!running.is_ended());
        stop_running_sync(&registry::current()).await;
    }

    #[tokio::test]
    async fn ending_the_current_session_stops_its_tasks_from_a_command_of_an_older_one() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let older = registry::current();
        replace_client_for_tests(None).await;
        let running = start_running_sync(&registry::current()).await;
        let dir = scratch_dir("teardown");

        registry::run_in(older, teardown_local_session_at(dir.to_path_buf())).await;

        assert!(running.is_ended());
    }

    #[tokio::test]
    async fn installing_a_client_drops_the_same_account_state_as_signing_out() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        for installs_next in [true, false] {
            let (ended, _) = routed_client(ROOM_ID, |_| None).await;
            let ended = Arc::new(ended);
            replace_client_for_tests(Some(ended.clone())).await;
            let tasks = SessionTasks::new();
            start_notification_settings(&ended, &tasks).await;
            assert!(notification_settings_installed_for_tests().await);

            if installs_next {
                let (next, _) = routed_client(ROOM_ID, |_| None).await;
                let dir = scratch_dir("next-account");
                install_client(&Arc::new(next), AccountDir::at(dir.to_path_buf())).await;
            } else {
                let dir = scratch_dir("per-account-state");
                teardown_local_session_at(dir.to_path_buf()).await;
            }

            assert!(
                !notification_settings_installed_for_tests().await,
                "kept by {}",
                if installs_next {
                    "installing"
                } else {
                    "signing out"
                }
            );
            tasks.end().await;
        }
        replace_client_for_tests(None).await;
    }

    #[tokio::test]
    async fn a_command_gets_no_client_once_its_session_was_replaced() {
        let client = match Client::builder()
            .homeserver_url(UNREACHABLE_HOMESERVER)
            .build()
            .await
        {
            Ok(client) => Some(Arc::new(client)),
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        assert!(client_of_session(&client, 5, Some(5)).is_ok());
        assert!(client_of_session(&client, 5, None).is_ok());
        assert_eq!(
            client_of_session(&client, 6, Some(5)).err(),
            Some(ClientUnavailable::SessionReplaced)
        );
        assert_eq!(
            client_of_session(&None, 5, Some(5)).err(),
            Some(ClientUnavailable::NotLoggedIn)
        );
    }

    #[tokio::test]
    async fn commands_carry_the_session_they_were_issued_in() {
        let issued = current_session();
        replace_session_for_tests();
        assert!(current_session() > issued);
        let seen = run_in_session(issued, async {
            tokio::task::yield_now().await;
            super::issuing_session()
        })
        .await;
        assert_eq!(seen, Some(issued));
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
        if let Err(error) = restored {
            panic!("restoring the session went online: {error:?}");
        }
    }

    #[tokio::test]
    async fn a_corrupt_store_is_told_from_a_failure_that_may_pass() {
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
        let failure = match built {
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
        assert_eq!(failure, RestoreFailure::DamagedStore(None));
    }

    /// Builds a signed-in client whose store lives in `dir`'s data directory.
    async fn signed_in_client(dir: &Path, user: &str) -> Arc<Client> {
        let client = match main_app_client_builder(&dir.join(DATA_DIR))
            .homeserver_url(UNREACHABLE_HOMESERVER)
            .build()
            .await
        {
            Ok(client) => Arc::new(client),
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        let session = MatrixSession {
            meta: SessionMeta {
                user_id: match UserId::parse(format!("@{user}:localhost")) {
                    Ok(user_id) => user_id,
                    Err(error) => panic!("invalid user id: {error:?}"),
                },
                device_id: owned_device_id!("DEVICE"),
            },
            tokens: SessionTokens {
                access_token: "token".to_owned(),
                refresh_token: None,
            },
        };
        if let Err(error) = client.restore_session(session).await {
            panic!("restoring the session failed: {error:?}");
        }
        client
    }

    static LOGGED_OUT_ANNOUNCEMENTS: AtomicUsize = AtomicUsize::new(0);

    fn record_logged_out() {
        LOGGED_OUT_ANNOUNCEMENTS.fetch_add(1, Ordering::SeqCst);
    }

    #[tokio::test]
    async fn signing_out_finishes_locally_when_the_homeserver_rejects_the_logout() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let dir = scratch_dir("sign-out");
        let store = dir.join(DATA_DIR);
        let client = signed_in_client(&dir, "leaving").await;
        let written = std::fs::write(dir.join(SESSION_FILE), "{}");
        assert!(written.is_ok(), "{written:?}");
        replace_client(Some(client.clone()), None);
        let signed_in_session = current_session();

        let remote_logout_attempted = Arc::new(AtomicBool::new(false));
        let attempted = remote_logout_attempted.clone();
        sign_out_at(
            dir.to_path_buf(),
            Some(client),
            move |_client| async move {
                attempted.store(true, Ordering::SeqCst);
                Err("connection refused".to_owned())
            },
            record_logged_out,
        )
        .await;

        let session_file_left = dir.join(SESSION_FILE).exists();
        let store_left = store.exists() || dir.join(DOOMED_DATA_DIR).exists();
        assert!(remote_logout_attempted.load(Ordering::SeqCst));
        assert!(registry::current().client().is_none());
        assert!(current_session() > signed_in_session);
        assert!(!session_file_left);
        assert!(!store_left);
        assert_eq!(LOGGED_OUT_ANNOUNCEMENTS.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn removing_the_store_removes_the_search_index() {
        let dir = scratch_dir("store-with-search-index");
        let index = AccountDir::at(dir.to_path_buf()).search_index();
        let written = std::fs::create_dir_all(&index)
            .and_then(|()| std::fs::write(index.join("meta.json"), b"{}"));
        assert!(written.is_ok());

        super::remove_store_at(&dir);

        assert!(!index.exists());
        assert!(!dir.join(DOOMED_DATA_DIR).exists());
    }

    static REPEATED_LOGOUT_ANNOUNCEMENTS: AtomicUsize = AtomicUsize::new(0);

    fn record_repeated_logout() {
        REPEATED_LOGOUT_ANNOUNCEMENTS.fetch_add(1, Ordering::SeqCst);
    }

    /// A second tap on "log out" while the first is still waiting for the
    /// homeserver, then a login as soon as the login page shows up.
    #[tokio::test]
    async fn a_repeated_logout_leaves_the_next_login_alone() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let dir = scratch_dir("repeated-sign-out");
        let leaving = signed_in_client(&dir, "leaving").await;
        let written = std::fs::write(dir.join(SESSION_FILE), "{}");
        assert!(written.is_ok(), "{written:?}");
        replace_client(Some(leaving.clone()), None);

        let remote_logout_started = Arc::new(Notify::new());
        let homeserver_answers = Arc::new(Notify::new());
        let first = {
            let dir = dir.to_path_buf();
            let session = Some(leaving.clone());
            let started = remote_logout_started.clone();
            let answers = homeserver_answers.clone();
            tokio::spawn(async move {
                sign_out_at(
                    dir,
                    session,
                    move |_client| async move {
                        started.notify_one();
                        answers.notified().await;
                        Ok(())
                    },
                    record_repeated_logout,
                )
                .await;
            })
        };
        remote_logout_started.notified().await;
        let second = tokio::spawn(sign_out_at(
            dir.to_path_buf(),
            Some(leaving),
            |_client| async { Ok(()) },
            record_repeated_logout,
        ));
        tokio::time::sleep(Duration::from_millis(50)).await;

        let next_dir = scratch_dir("repeated-sign-out-next");
        let next = signed_in_client(&next_dir, "arriving").await;
        let login = {
            let dir = dir.to_path_buf();
            let next = next.clone();
            tokio::spawn(async move {
                // What `login` does once its client is signed in.
                let _switch = SESSION_SWITCH.lock().await;
                let stored = std::fs::create_dir_all(dir.join(DATA_DIR))
                    .and_then(|()| std::fs::write(dir.join(SESSION_FILE), "{}"));
                assert!(stored.is_ok(), "{stored:?}");
                replace_client(Some(next), None);
            })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        homeserver_answers.notify_one();
        for task in [first, second, login] {
            assert!(task.await.is_ok());
        }

        let (ended, _) = replace_client(None, None);
        let installed = ended.client().cloned();
        let session_file_left = dir.join(SESSION_FILE).exists();
        let store_left = dir.join(DATA_DIR).exists();
        assert!(installed.is_some_and(|installed| Arc::ptr_eq(&installed, &next)));
        assert!(session_file_left);
        assert!(store_left);
        assert_eq!(REPEATED_LOGOUT_ANNOUNCEMENTS.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn device_names_spell_platforms_like_their_vendors() {
        assert_eq!(platform_name("linux"), "Linux");
        assert_eq!(platform_name("ios"), "iOS");
        assert_eq!(platform_name("macos"), "macOS");
        assert_eq!(platform_name("freebsd"), "freebsd");
    }

    const SERVER_NAME: &str = "example.org";
    const RIGHT_PASSWORD: &str = "right password";

    /// A homeserver named [`SERVER_NAME`] reached at `http://127.0.0.1:PORT`,
    /// with one account `me` that only [`RIGHT_PASSWORD`] opens. It records
    /// the identifier of every login.
    async fn delegated_homeserver() -> (String, Arc<std::sync::Mutex<Vec<Value>>>) {
        let listener = match TcpListener::bind("127.0.0.1:0").await {
            Ok(listener) => listener,
            Err(error) => panic!("binding failed: {error:?}"),
        };
        let address = match listener.local_addr() {
            Ok(address) => address,
            Err(error) => panic!("reading the address failed: {error:?}"),
        };
        let identifiers = Arc::new(std::sync::Mutex::new(Vec::new()));
        let recorded = identifiers.clone();
        tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let recorded = recorded.clone();
                tokio::spawn(async move {
                    let mut buffer = Vec::new();
                    while let Some((line, body)) = read_request(&mut stream, &mut buffer).await {
                        let body: Value = serde_json::from_slice(&body).unwrap_or_default();
                        let (status, answer) = answer_delegated(&line, &body, &recorded);
                        let answer = answer.to_string();
                        let response = format!(
                            "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{answer}",
                            answer.len()
                        );
                        if stream.write_all(response.as_bytes()).await.is_err() {
                            return;
                        }
                    }
                });
            }
        });
        (format!("http://{address}"), identifiers)
    }

    fn answer_delegated(
        line: &str,
        body: &Value,
        identifiers: &std::sync::Mutex<Vec<Value>>,
    ) -> (&'static str, Value) {
        if line.contains("/_matrix/client/versions") {
            return ("200 OK", json!({ "versions": ["v1.11"] }));
        }
        if !(line.starts_with("POST") && line.contains("/login")) {
            return (
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND", "error": "not here" }),
            );
        }
        let identifier = body["identifier"].clone();
        identifiers
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .push(identifier.clone());
        let user = identifier["user"].as_str().unwrap_or_default();
        let full_user_id = format!("@me:{SERVER_NAME}");
        let known_user = user == "me" || user == full_user_id;
        if identifier["type"] == "m.id.user" && known_user && body["password"] == RIGHT_PASSWORD {
            (
                "200 OK",
                json!({
                    "user_id": full_user_id,
                    "access_token": "token",
                    "device_id": "DEVICE",
                }),
            )
        } else {
            (
                "403 Forbidden",
                json!({ "errcode": "M_FORBIDDEN", "error": "Invalid username or password" }),
            )
        }
    }

    async fn client_for(homeserver: &str) -> Client {
        match Client::builder().homeserver_url(homeserver).build().await {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        }
    }

    #[tokio::test]
    async fn a_bare_username_logs_in_where_the_server_name_is_not_the_url_host() {
        let (homeserver, identifiers) = delegated_homeserver().await;
        let client = client_for(&homeserver).await;

        let login = password_login(&client, "me", RIGHT_PASSWORD, None).await;

        assert!(login.is_ok(), "{login:?}");
        assert_eq!(
            client.user_id().map(|user_id| user_id.to_string()),
            Some(format!("@me:{SERVER_NAME}"))
        );
        let identifiers = identifiers
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone();
        assert_eq!(
            identifiers,
            vec![json!({ "type": "m.id.user", "user": "me" })]
        );
    }

    #[tokio::test]
    async fn a_full_user_id_logs_in_as_typed() {
        let (homeserver, identifiers) = delegated_homeserver().await;
        let client = client_for(&homeserver).await;

        let login = password_login(&client, "@me:example.org", RIGHT_PASSWORD, None).await;

        assert!(login.is_ok(), "{login:?}");
        let identifiers = identifiers
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone();
        assert_eq!(
            identifiers,
            vec![json!({ "type": "m.id.user", "user": "@me:example.org" })]
        );
    }

    #[tokio::test]
    async fn a_wrong_password_is_reported_as_incorrect() {
        let (homeserver, _identifiers) = delegated_homeserver().await;
        let client = client_for(&homeserver).await;

        let login = password_login(&client, "me", "wrong password", None).await;

        match login {
            Err(error) => assert_eq!(error.code, ErrorCode::IncorrectPassword),
            Ok(()) => panic!("a wrong password logged in"),
        }
        assert!(client.user_id().is_none());
    }

    #[test]
    fn only_full_user_ids_are_checked_before_logging_in() {
        assert!(validate_login_username("me").is_ok());
        assert!(validate_login_username("@me:example.org").is_ok());
        match validate_login_username("@me") {
            Err(error) => assert_eq!(error.code, ErrorCode::Invalid),
            Ok(()) => panic!("an incomplete user ID passed"),
        }
    }

    /// Needs a homeserver whose server name is not the host it is reached at,
    /// like any `mt-hs` instance (server name `localhost`) reached at
    /// `http://127.0.0.1:PORT`:
    ///
    /// ```text
    /// mt-hs up login                   # prints HS=http://localhost:PORT
    /// METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT \
    ///     cargo nextest run -p hub --run-ignored only -E 'test(/live_bare_username/)'
    /// mt-hs down login
    /// ```
    #[tokio::test]
    #[ignore = "needs METEOR_TEST_HOMESERVER from `mt-hs up`"]
    async fn live_bare_username_logs_in_on_a_real_homeserver() {
        let homeserver = match std::env::var("METEOR_TEST_HOMESERVER") {
            Ok(url) => url,
            Err(_) => panic!("set METEOR_TEST_HOMESERVER to a private homeserver from `mt-hs up`"),
        };
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let dir = scratch_dir("bare-username-login");
        configure_app_data_dir(dir.to_string_lossy().into_owned()).await;

        let response = login(
            homeserver.clone(),
            "tpl1".to_owned(),
            "tpl1-pass".to_owned(),
            None,
        )
        .await;
        let user_id = registry::current()
            .client()
            .and_then(|client| client.user_id().map(|user_id| user_id.to_string()));
        logout().await;
        let wrong_password = login(
            homeserver,
            "tpl1".to_owned(),
            "wrong password".to_owned(),
            None,
        )
        .await;

        if let Some(error) = response.error {
            panic!("login failed: {}", error.message);
        }
        assert_eq!(user_id.as_deref(), Some("@tpl1:localhost"));
        assert_eq!(
            wrong_password.error.map(|error| error.code),
            Some(ErrorCode::Forbidden)
        );
    }

    /// Like [`live_bare_username_logs_in_on_a_real_homeserver`], with the
    /// users `tpl1` and `tpl2`.
    #[tokio::test]
    #[ignore = "needs METEOR_TEST_HOMESERVER from `mt-hs up`"]
    async fn live_accounts_sign_in_side_by_side_and_switch() {
        let homeserver = match std::env::var("METEOR_TEST_HOMESERVER") {
            Ok(url) => url,
            Err(_) => panic!("set METEOR_TEST_HOMESERVER to a private homeserver from `mt-hs up`"),
        };
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let dir = scratch_dir("accounts-side-by-side");
        configure_app_data_dir(dir.to_string_lossy().into_owned()).await;
        let running_user = || {
            registry::current()
                .client()
                .and_then(|client| client.user_id().map(|user_id| user_id.to_string()))
        };
        let listed = || async {
            list_accounts()
                .await
                .accounts
                .into_iter()
                .map(|account| (account.user_id, account.is_active))
                .collect::<Vec<_>>()
        };

        let first = login(
            homeserver.clone(),
            "tpl1".to_owned(),
            "tpl1-pass".to_owned(),
            None,
        )
        .await;
        let second = login(
            homeserver.clone(),
            "tpl2".to_owned(),
            "tpl2-pass".to_owned(),
            None,
        )
        .await;
        let after_adding = (running_user(), listed().await);
        let again = login(
            homeserver.clone(),
            "tpl1".to_owned(),
            "tpl1-pass".to_owned(),
            None,
        )
        .await;
        let after_again = (running_user(), listed().await);

        let first_id = list_accounts()
            .await
            .accounts
            .into_iter()
            .find(|account| account.user_id == "@tpl1:localhost")
            .map(|account| account.id);
        let switched = match &first_id {
            Some(id) => switch_account(id.clone()).await,
            None => Err(HubError::invalid("tpl1 is not listed")),
        };
        let after_switch = (running_user(), listed().await);

        logout().await;
        let after_first_logout = (running_user(), listed().await);
        logout().await;
        let after_last_logout = (running_user(), listed().await);

        for response in [&first, &second] {
            if let Some(error) = &response.error {
                panic!("login failed: {}", error.message);
            }
        }
        let tpl1 = "@tpl1:localhost".to_owned();
        let tpl2 = "@tpl2:localhost".to_owned();
        assert_eq!(
            after_adding,
            (
                Some(tpl2.clone()),
                vec![(tpl1.clone(), false), (tpl2.clone(), true)]
            )
        );
        assert_eq!(
            again.error.map(|error| error.code),
            Some(ErrorCode::AccountExists)
        );
        assert_eq!(after_again, after_adding, "a second login changes nothing");
        assert_eq!(switched, Ok(()));
        assert_eq!(
            after_switch,
            (
                Some(tpl1.clone()),
                vec![(tpl1, true), (tpl2.clone(), false)]
            )
        );
        assert_eq!(after_first_logout, (Some(tpl2.clone()), vec![(tpl2, true)]));
        assert_eq!(after_last_logout, (None, vec![]));
    }

    #[tokio::test]
    async fn persistence_that_cannot_be_installed_is_reported() {
        let client = match Client::builder()
            .homeserver_url(UNREACHABLE_HOMESERVER)
            .build()
            .await
        {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        let dir = scratch_dir("persistence-installed-twice");

        let first = install_session_persistence_at(&client, dir.to_path_buf(), "test").await;
        let second = install_session_persistence_at(&client, dir.to_path_buf(), "test").await;

        assert_eq!(first, Ok(()));
        assert!(second.is_err(), "the second install must not be ignored");
    }
}
