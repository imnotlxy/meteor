use std::{
    collections::{BTreeSet, HashMap},
    path::{Path, PathBuf},
    sync::{
        Arc, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
};

use eyeball_im::VectorDiff;
use futures_util::StreamExt;
use futures_util::future::{BoxFuture, FutureExt, Shared};
use matrix_sdk::{
    Client, Room, RoomMemberships, RoomState,
    attachment::{AttachmentInfo, BaseAudioInfo, BaseFileInfo, BaseImageInfo},
    authentication::matrix::MatrixSession,
    config::SyncSettings,
    deserialized_responses::TimelineEvent,
    encryption::{
        BackupDownloadStrategy, EncryptionSettings, VerificationState,
        recovery::RecoveryState,
        verification::{SasState, SasVerification, VerificationRequest},
    },
    latest_events::LatestEventValue,
    media::{MediaFormat, MediaRequestParameters, MediaThumbnailSettings},
    room::{RoomMemberRole, edit::EditedContent},
    room_directory_search::{RoomDescription, RoomDirectorySearch},
    ruma::{
        DeviceId, RoomOrAliasId, ServerName, UInt, UserId,
        api::client::{
            profile::{AvatarUrl, DisplayName},
            receipt::create_receipt::v3::ReceiptType,
            room::{
                Visibility,
                create_room::v3::{Request as MatrixCreateRoomRequest, RoomPreset},
            },
        },
        events::{
            AnyMessageLikeEventContent, InitialStateEvent, MessageLikeEventType,
            key::verification::{
                VerificationMethod, accept::SyncKeyVerificationAcceptEvent,
                key::SyncKeyVerificationKeyEvent, ready::SyncKeyVerificationReadyEvent,
                request::ToDeviceKeyVerificationRequestEvent, start::SyncKeyVerificationStartEvent,
            },
            poll::{
                start::PollKind,
                unstable_end::UnstablePollEndEventContent,
                unstable_response::UnstablePollResponseEventContent,
                unstable_start::{
                    NewUnstablePollStartEventContent, UnstablePollAnswer, UnstablePollAnswers,
                    UnstablePollStartContentBlock,
                },
            },
            room::{
                MediaSource,
                encryption::RoomEncryptionEventContent,
                member::MembershipState,
                message::{
                    FormattedBody, MessageType, RoomMessageEventContent,
                    RoomMessageEventContentWithoutRelation, SyncRoomMessageEvent,
                },
            },
        },
    },
};
use matrix_sdk_ui::timeline::{
    AttachmentConfig, AttachmentSource, EventTimelineItem, Message, Timeline, TimelineDetails,
    TimelineEventItemId, TimelineItem,
};
use once_cell::sync::Lazy;
use tokio::{
    spawn,
    sync::{Notify, RwLock},
    task::JoinHandle,
    time::{Duration, timeout},
};
use tokio_util::sync::CancellationToken;

use crate::signals::*;
use rinf::RustSignal;

static CLIENT: Lazy<RwLock<Option<Arc<Client>>>> = Lazy::new(|| RwLock::new(None));
static SYNC_CANCEL_TOKEN: Lazy<RwLock<Option<CancellationToken>>> = Lazy::new(|| RwLock::new(None));
static PENDING_SAS_REQUEST: Lazy<RwLock<Option<PendingSasVerificationRequest>>> =
    Lazy::new(|| RwLock::new(None));
static ACTIVE_SAS: Lazy<RwLock<Option<ActiveSasVerification>>> = Lazy::new(|| RwLock::new(None));
static ROOM_TIMELINES: Lazy<RwLock<HashMap<String, RoomTimelineEntry>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));
static ROOM_LIST_REFRESH: Lazy<Notify> = Lazy::new(Notify::new);
static IS_RETRYING_TIMELINE_DECRYPTION: AtomicBool = AtomicBool::new(false);
static APP_DATA_DIR: OnceLock<PathBuf> = OnceLock::new();

const APP_NAME: &str = "meteor";
const SESSION_FILE: &str = "meteor_session.json";
const MESSAGE_IMAGE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(20);
const MESSAGE_AUDIO_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60);
const ROOM_MEDIA_PAGE_BACKFILL_BATCH_SIZE: u32 = 100;
const ROOM_MEDIA_PAGE_MAX_BACKFILL_BATCHES: u8 = 12;
const MESSAGE_SEARCH_BACKFILL_BATCH_SIZE: u32 = 100;
const MESSAGE_SEARCH_MIN_BACKWARDS_LIMIT: u32 = 100;
const MESSAGE_SEARCH_MAX_BACKWARDS_LIMIT: u32 = 5000;
const ROOM_LIST_REFRESH_DEBOUNCE: Duration = Duration::from_millis(250);

#[derive(serde::Serialize, serde::Deserialize)]
struct StoredSession {
    homeserver_url: String,
    session: MatrixSession,
}

#[derive(Clone)]
struct PendingSasVerificationRequest {
    user_id: String,
    device_id: String,
    we_started: bool,
    request: VerificationRequest,
}

#[derive(Clone)]
struct ActiveSasVerification {
    user_id: String,
    device_id: String,
    sas: SasVerification,
}

#[derive(Clone, Copy)]
struct RoomMessagePermissions {
    can_redact_own: bool,
    can_redact_others: bool,
    can_send_room_message: bool,
}

struct MessageImagePreviewData {
    source: String,
    thumbnail_source: Option<String>,
    width: Option<u32>,
    height: Option<u32>,
}

struct MessageAudioPreviewData {
    source: String,
    mime_type: Option<String>,
    duration_millis: Option<u32>,
    size: Option<u64>,
    waveform: Vec<u32>,
    is_voice_message: bool,
}

struct MessageFilePreviewData {
    source: String,
    name: String,
    mime_type: Option<String>,
    size: Option<u64>,
}

#[derive(Clone)]
struct PollAnswerPreviewData {
    id: String,
    text: String,
}

#[derive(Clone)]
struct PollPreviewData {
    question: String,
    answers: Vec<PollAnswerPreviewData>,
    max_selections: u32,
}

#[derive(Default)]
struct PollResultData {
    counts_by_answer_id: HashMap<String, u32>,
    selections_by_sender: HashMap<String, Vec<String>>,
}

pub struct RoomMediaPage {
    pub items: Vec<RoomMediaItemData>,
    pub reached_boundary: bool,
}

struct RoomTimelineState {
    timeline: Arc<Timeline>,
    messages: Arc<RwLock<Vec<ChatMessageData>>>,
    unable_to_decrypt_session_ids: Arc<RwLock<Vec<String>>>,
    reached_start: AtomicBool,
    is_paginating_backwards: AtomicBool,
    subscription: JoinHandle<()>,
}

impl Drop for RoomTimelineState {
    fn drop(&mut self) {
        self.subscription.abort();
    }
}

enum RoomTimelineEntry {
    Ready(Arc<RoomTimelineState>),
    Creating(Shared<BoxFuture<'static, Option<Arc<RoomTimelineState>>>>),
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
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = None;
    drop(pending_guard);
    let mut sas_guard = ACTIVE_SAS.write().await;
    *sas_guard = None;
    drop(sas_guard);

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

    register_verification_request_handler(&client);
    register_room_verification_request_handler(&client);
    register_room_verification_ready_handler(&client);
    register_room_verification_start_handler(&client);
    register_room_verification_accept_handler(&client);
    register_room_verification_key_handler(&client);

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

fn register_verification_request_handler(client: &Client) {
    client.add_event_handler(
        |event: ToDeviceKeyVerificationRequestEvent, client: Client| async move {
            spawn(async move {
                if let Err(error) = store_incoming_sas_verification_request(client, event).await {
                    send_verification_status_error(error).await;
                }
            });
        },
    );
}

fn register_room_verification_request_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncRoomMessageEvent, _room: Room, client: Client| async move {
            spawn(async move {
                if let Err(error) =
                    store_incoming_room_sas_verification_request(client, event).await
                {
                    send_verification_status_error(error).await;
                }
            });
        },
    );
}

fn register_room_verification_ready_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncKeyVerificationReadyEvent, client: Client| async move {
            spawn(async move {
                if let Err(error) = start_ready_sas_verification(client, event).await {
                    send_verification_status_error(error).await;
                }
            });
        },
    );
}

fn register_room_verification_start_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncKeyVerificationStartEvent, client: Client| async move {
            spawn(async move {
                if let Err(error) = accept_started_room_sas_verification(client, event).await {
                    send_verification_status_error(error).await;
                }
            });
        },
    );
}

fn register_room_verification_accept_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncKeyVerificationAcceptEvent, client: Client| async move {
            spawn(async move {
                if let Some(event) = event.as_original() {
                    let user_id = event.sender.to_owned();
                    let flow_id = event.content.relates_to.event_id.as_str().to_owned();
                    let _ = activate_room_sas_from_event(client, user_id, flow_id, "accept").await;
                }
            });
        },
    );
}

fn register_room_verification_key_handler(client: &Client) {
    client.add_event_handler(
        |event: SyncKeyVerificationKeyEvent, client: Client| async move {
            spawn(async move {
                if let Some(event) = event.as_original() {
                    let user_id = event.sender.to_owned();
                    let flow_id = event.content.relates_to.event_id.as_str().to_owned();
                    let _ = activate_room_sas_from_event(client, user_id, flow_id, "key").await;
                }
            });
        },
    );
}

async fn activate_room_sas_from_event(
    client: Client,
    user_id: matrix_sdk::ruma::OwnedUserId,
    flow_id: String,
    event_type: &'static str,
) -> Result<(), String> {
    let Some(own_user_id) = client.user_id() else {
        return Ok(());
    };
    if user_id.as_str() == own_user_id.as_str() {
        return Ok(());
    }

    let sas = wait_for_sas_verification(&client, &user_id, &flow_id)
        .await
        .ok_or_else(|| {
            format!(
                "Room SAS verification for {event_type} event was not found: user={user_id} flow_id={flow_id}"
            )
        })?;

    accept_sas_if_needed(&sas).await?;

    let device_id = sas.other_device().device_id().to_string();
    set_active_sas_verification(user_id.to_string(), device_id, sas).await;
    Ok(())
}

async fn store_incoming_sas_verification_request(
    client: Client,
    event: ToDeviceKeyVerificationRequestEvent,
) -> Result<(), String> {
    let request = client
        .encryption()
        .get_verification_request(&event.sender, &event.content.transaction_id)
        .await
        .ok_or_else(|| "Incoming verification request was not found".to_string())?;

    if !request.is_self_verification() {
        return Ok(());
    }

    store_pending_sas_verification_request(
        event.sender.to_string(),
        event.content.from_device.to_string(),
        false,
        request,
    )
    .await;
    Ok(())
}

async fn store_incoming_room_sas_verification_request(
    client: Client,
    event: SyncRoomMessageEvent,
) -> Result<(), String> {
    let Some(event) = event.as_original() else {
        return Ok(());
    };
    let MessageType::VerificationRequest(content) = &event.content.msgtype else {
        return Ok(());
    };

    let Some(own_user_id) = client.user_id() else {
        return Ok(());
    };
    if content.to.as_str() != own_user_id.as_str() || event.sender.as_str() == own_user_id.as_str()
    {
        return Ok(());
    }

    let request = wait_for_verification_request(&client, &event.sender, event.event_id.as_str())
        .await
        .ok_or_else(|| "Incoming in-chat verification request was not found".to_string())?;

    store_pending_sas_verification_request(
        event.sender.to_string(),
        content.from_device.to_string(),
        false,
        request,
    )
    .await;
    Ok(())
}

async fn start_ready_sas_verification(
    client: Client,
    event: SyncKeyVerificationReadyEvent,
) -> Result<(), String> {
    let Some(event) = event.as_original() else {
        return Ok(());
    };
    let Some(own_user_id) = client.user_id() else {
        return Ok(());
    };
    if event.sender.as_str() == own_user_id.as_str() {
        return Ok(());
    }

    let flow_id = event.content.relates_to.event_id.as_str();

    let Some(request) = wait_for_verification_request(&client, &event.sender, flow_id).await else {
        return Ok(());
    };

    if !request.we_started() || !request.is_ready() || has_active_sas().await {
        return Ok(());
    }

    let sas = start_sas_verification_flow(&request).await?;
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = None;
    drop(pending_guard);

    let device_id = sas.other_device().device_id().to_string();
    set_active_sas_verification(event.sender.to_string(), device_id, sas).await;
    Ok(())
}

async fn accept_started_room_sas_verification(
    client: Client,
    event: SyncKeyVerificationStartEvent,
) -> Result<(), String> {
    let Some(event) = event.as_original() else {
        return Ok(());
    };
    let Some(own_user_id) = client.user_id() else {
        return Ok(());
    };
    if event.sender.as_str() == own_user_id.as_str() || has_active_sas().await {
        return Ok(());
    }

    let flow_id = event.content.relates_to.event_id.as_str();

    let Some(sas) = wait_for_sas_verification(&client, &event.sender, flow_id).await else {
        return Ok(());
    };
    accept_sas_if_needed(&sas).await?;

    let device_id = sas.other_device().device_id().to_string();
    set_active_sas_verification(event.sender.to_string(), device_id, sas).await;
    Ok(())
}

async fn wait_for_sas_verification(
    client: &Client,
    user_id: &UserId,
    flow_id: &str,
) -> Option<SasVerification> {
    for _ in 0..10 {
        if let Some(sas) = client
            .encryption()
            .get_verification(user_id, flow_id)
            .await
            .and_then(|verification| verification.sas())
        {
            return Some(sas);
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    None
}

async fn wait_for_verification_request(
    client: &Client,
    user_id: &UserId,
    flow_id: &str,
) -> Option<VerificationRequest> {
    for _ in 0..10 {
        if let Some(request) = client
            .encryption()
            .get_verification_request(user_id, flow_id)
            .await
        {
            return Some(request);
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    None
}

async fn store_pending_sas_verification_request(
    user_id: String,
    device_id: String,
    we_started: bool,
    request: VerificationRequest,
) {
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = Some(PendingSasVerificationRequest {
        user_id,
        device_id,
        we_started,
        request,
    });
    drop(pending_guard);

    current_verification_status().await.send_signal_to_dart();
}

fn spawn_recovery_state_listener(client: Arc<Client>, cancel: CancellationToken) {
    tokio::spawn(async move {
        let mut recovery_state_stream = client.encryption().recovery().state_stream();
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                state = recovery_state_stream.next() => {
                    let Some(state) = state else {
                        break;
                    };
                    if matches!(state, RecoveryState::Enabled) {
                        retry_active_timeline_decryption().await;
                        push_room_list_update_for_client(&client).await;
                    }
                }
            }
        }
    });
}

async fn current_client() -> Result<Arc<Client>, String> {
    let client_guard = CLIENT.read().await;
    let Some(client) = client_guard.as_ref().cloned() else {
        return Err("Not logged in".to_string());
    };
    Ok(client)
}

pub async fn discover_public_rooms(homeserver: &str, query: &str) -> Vec<DiscoverRoomData> {
    let Ok(client) = current_client().await else {
        return Vec::new();
    };

    let trimmed_query = query.trim();
    let mut rooms = Vec::new();

    if trimmed_query.starts_with('#') {
        if let Some(room) = preview_room_alias(&client, trimmed_query).await {
            rooms.push(room);
        }
    }

    let via_server = parse_directory_server(homeserver);
    let mut search = RoomDirectorySearch::new(client.as_ref().clone());
    if search
        .search(search_filter(trimmed_query), 20, via_server)
        .await
        .is_err()
    {
        return rooms;
    }

    let (results, _) = search.results();
    for room in results.iter() {
        push_unique_room(&mut rooms, room_description_data(room));
    }

    rooms
}

pub async fn join_discovered_room(room_id_or_alias: &str) -> Result<String, String> {
    let client = current_client().await?;
    let room_id_or_alias = RoomOrAliasId::parse(room_id_or_alias.trim())
        .map_err(|error| format!("Invalid room identifier: {error}"))?;
    let server_names = room_id_or_alias
        .server_name()
        .map(|server| vec![server.to_owned()])
        .unwrap_or_default();
    let room = client
        .join_room_by_id_or_alias(room_id_or_alias.as_ref(), &server_names)
        .await
        .map_err(|error| format!("Failed to join room: {error}"))?;

    push_room_list_update_for_client(&client).await;
    Ok(room.room_id().to_string())
}

pub async fn search_direct_chat_users(query: &str) -> Vec<DirectChatUserData> {
    let trimmed_query = query.trim();
    if trimmed_query.is_empty() {
        return Vec::new();
    }

    let Ok(client) = current_client().await else {
        return Vec::new();
    };

    let Ok(response) = client.search_users(trimmed_query, 20).await else {
        return Vec::new();
    };

    let users: Vec<DirectChatUserData> = response
        .results
        .into_iter()
        .map(|user| {
            let mxid = user.user_id.to_string();
            DirectChatUserData {
                display_name: user.display_name.unwrap_or_else(|| mxid.clone()),
                mxid,
                avatar_url: user.avatar_url.map(|url| url.to_string()),
            }
        })
        .collect();

    if !users.is_empty() || !trimmed_query.starts_with('@') {
        return users;
    }

    let Ok(user_id) = UserId::parse(trimmed_query) else {
        return Vec::new();
    };
    let Ok(display_name) = client
        .account()
        .fetch_profile_field_of_static::<DisplayName>(user_id.clone())
        .await
    else {
        return Vec::new();
    };
    let mxid = user_id.to_string();
    let avatar_url = client
        .account()
        .fetch_profile_field_of_static::<AvatarUrl>(user_id)
        .await
        .ok()
        .flatten()
        .map(|url| url.to_string());

    vec![DirectChatUserData {
        display_name: display_name.unwrap_or_else(|| mxid.clone()),
        mxid,
        avatar_url,
    }]
}

fn parse_directory_server(homeserver: &str) -> Option<matrix_sdk::ruma::OwnedServerName> {
    let homeserver = homeserver.trim();
    if homeserver.is_empty() {
        return None;
    }

    let server = homeserver
        .strip_prefix("https://")
        .or_else(|| homeserver.strip_prefix("http://"))
        .unwrap_or(homeserver)
        .trim_end_matches('/');
    ServerName::parse(server).ok()
}

fn search_filter(query: &str) -> Option<String> {
    let query = query.trim();
    if query.is_empty() {
        None
    } else {
        Some(query.to_owned())
    }
}

async fn preview_room_alias(client: &Client, query: &str) -> Option<DiscoverRoomData> {
    let room_or_alias = RoomOrAliasId::parse(query).ok()?;
    let via = room_or_alias
        .server_name()
        .map(|server| vec![server.to_owned()])
        .unwrap_or_default();
    let preview = client
        .get_room_preview(room_or_alias.as_ref(), via)
        .await
        .ok()?;

    let alias = preview
        .canonical_alias
        .map(|alias| alias.to_string())
        .unwrap_or_else(|| query.to_owned());
    let name = preview.name.unwrap_or_else(|| alias.clone());
    let avatar_url = preview.avatar_url.map(|url| url.to_string());
    let room_id = preview.room_id.to_string();

    Some(DiscoverRoomData {
        room_id,
        name,
        alias,
        avatar_url,
    })
}

fn room_description_data(room: &RoomDescription) -> DiscoverRoomData {
    let alias = room
        .alias
        .as_ref()
        .map(ToString::to_string)
        .unwrap_or_else(|| room.room_id.to_string());
    let name = room.name.clone().unwrap_or_else(|| alias.clone());
    let avatar_url = room.avatar_url.as_ref().map(ToString::to_string);
    let room_id = room.room_id.to_string();

    DiscoverRoomData {
        room_id,
        name,
        alias,
        avatar_url,
    }
}

fn push_unique_room(rooms: &mut Vec<DiscoverRoomData>, room: DiscoverRoomData) {
    if rooms.iter().any(|existing| existing.alias == room.alias) {
        return;
    }
    rooms.push(room);
}

pub async fn current_verification_status() -> VerificationStatusResponse {
    match build_verification_status().await {
        Ok(response) => response,
        Err(error) => VerificationStatusResponse {
            own_device_status: OwnDeviceVerificationStatusData::Unknown,
            recovery_state: RecoveryStateData::Unknown,
            devices: Vec::new(),
            pending_sas_request: None,
            active_sas: None,
            error: Some(error),
        },
    }
}

pub async fn user_verification_status(user_id: String) -> UserVerificationStatusResponse {
    match build_user_verification_status(&user_id).await {
        Ok(status) => UserVerificationStatusResponse {
            user_id,
            status,
            error: None,
        },
        Err(error) => UserVerificationStatusResponse {
            user_id,
            status: UserVerificationStatusData::Unknown,
            error: Some(error),
        },
    }
}

async fn build_user_verification_status(
    user_id: &str,
) -> Result<UserVerificationStatusData, String> {
    let client = current_client().await?;
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;

    let parsed_user_id = UserId::parse(user_id).map_err(|e| format!("Invalid user id: {e}"))?;
    let Some(identity) = client
        .encryption()
        .request_user_identity(&parsed_user_id)
        .await
        .map_err(|e| format!("Failed to load user identity: {e}"))?
    else {
        return Ok(UserVerificationStatusData::NoIdentity);
    };

    if identity.is_verified() {
        Ok(UserVerificationStatusData::Verified)
    } else {
        Ok(UserVerificationStatusData::Unverified)
    }
}

async fn build_verification_status() -> Result<VerificationStatusResponse, String> {
    let client = current_client().await?;
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;

    let own_device_status = match client.encryption().verification_state().get() {
        VerificationState::Unknown => OwnDeviceVerificationStatusData::Unknown,
        VerificationState::Verified => OwnDeviceVerificationStatusData::Verified,
        VerificationState::Unverified => OwnDeviceVerificationStatusData::Unverified,
    };

    let recovery_state = match client.encryption().recovery().state() {
        RecoveryState::Enabled => RecoveryStateData::Enabled,
        RecoveryState::Disabled => RecoveryStateData::Disabled,
        RecoveryState::Incomplete => RecoveryStateData::Incomplete,
        _ => RecoveryStateData::Unknown,
    };

    let user_id = client
        .user_id()
        .ok_or_else(|| "Missing user id".to_string())?;
    let current_device_id = client.device_id().map(|id| id.to_string());
    let user_devices = client
        .encryption()
        .get_user_devices(user_id)
        .await
        .map_err(|e| format!("Failed to load devices: {}", e))?;
    let devices = user_devices
        .devices()
        .map(|device| {
            let device_id = device.device_id().to_string();
            VerificationDeviceData {
                is_current_device: current_device_id.as_deref() == Some(device_id.as_str()),
                device_id,
                display_name: device.display_name().map(str::to_owned),
                is_verified: device.is_verified(),
                is_cross_signed: device.is_verified_with_cross_signing(),
            }
        })
        .collect();

    let pending_sas_request = current_pending_sas_request().await;
    let active_sas = current_active_sas().await;

    Ok(VerificationStatusResponse {
        own_device_status,
        recovery_state,
        devices,
        pending_sas_request,
        active_sas,
        error: None,
    })
}

pub async fn recover_with_key(recovery_key: String) -> RecoverWithKeyResponse {
    let client = match current_client().await {
        Ok(client) => client,
        Err(error) => {
            return RecoverWithKeyResponse {
                success: false,
                error: Some(error),
            };
        }
    };

    match client
        .encryption()
        .recovery()
        .recover(recovery_key.trim())
        .await
    {
        Ok(()) => {
            spawn_active_timeline_decryption_retry();
            current_verification_status().await.send_signal_to_dart();
            RecoverWithKeyResponse {
                success: true,
                error: None,
            }
        }
        Err(e) => RecoverWithKeyResponse {
            success: false,
            error: Some(format!("Recovery failed: {}", e)),
        },
    }
}

pub async fn enable_backup() -> EnableBackupResponse {
    let client = match current_client().await {
        Ok(client) => client,
        Err(error) => {
            return EnableBackupResponse {
                success: false,
                recovery_key: None,
                error: Some(error),
            };
        }
    };

    match client.encryption().recovery().enable().await {
        Ok(recovery_key) => {
            current_verification_status().await.send_signal_to_dart();
            EnableBackupResponse {
                success: true,
                recovery_key: Some(recovery_key.to_string()),
                error: None,
            }
        }
        Err(e) => EnableBackupResponse {
            success: false,
            recovery_key: None,
            error: Some(format!("Failed to enable backup: {}", e)),
        },
    }
}

pub async fn reset_backup() -> ResetBackupResponse {
    let client = match current_client().await {
        Ok(client) => client,
        Err(error) => {
            return ResetBackupResponse {
                success: false,
                recovery_key: None,
                error: Some(error),
            };
        }
    };

    match client.encryption().recovery().reset_key().await {
        Ok(recovery_key) => {
            current_verification_status().await.send_signal_to_dart();
            ResetBackupResponse {
                success: true,
                recovery_key: Some(recovery_key.to_string()),
                error: None,
            }
        }
        Err(e) => ResetBackupResponse {
            success: false,
            recovery_key: None,
            error: Some(format!("Failed to reset backup: {}", e)),
        },
    }
}

pub async fn start_sas_verification(device_id: String) -> Result<(), String> {
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = None;
    drop(pending_guard);
    let client = current_client().await?;
    let user_id = client
        .user_id()
        .ok_or_else(|| "Missing user id".to_string())?;
    let parsed_device_id = <&DeviceId>::try_from(device_id.as_str())
        .map_err(|e| format!("Invalid device id: {}", e))?;
    let Some(device) = client
        .encryption()
        .get_device(user_id, parsed_device_id)
        .await
        .map_err(|e| format!("Failed to load device: {}", e))?
    else {
        return Err("Device not found".to_string());
    };

    let request = device
        .request_verification()
        .await
        .map_err(|e| format!("Failed to request verification: {}", e))?;
    let user_id = user_id.to_string();
    spawn(async move {
        match wait_for_sas(request).await {
            Ok(sas) => {
                set_active_sas_verification(user_id, device_id, sas).await;
            }
            Err(error) => send_verification_status_error(error).await,
        }
    });

    Ok(())
}

pub async fn start_user_verification(user_id: String) -> Result<(), String> {
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = None;
    drop(pending_guard);

    let client = current_client().await?;
    let parsed_user_id =
        UserId::parse(user_id.as_str()).map_err(|e| format!("Invalid user id: {e}"))?;
    let Some(identity) = client
        .encryption()
        .request_user_identity(&parsed_user_id)
        .await
        .map_err(|e| format!("Failed to load user identity: {e}"))?
    else {
        return Err("This user does not have an encryption identity".to_string());
    };

    let request = identity
        .request_verification_with_methods(vec![VerificationMethod::SasV1])
        .await
        .map_err(|e| format!("Failed to request verification: {e}"))?;

    store_pending_sas_verification_request(user_id.clone(), String::new(), true, request.clone())
        .await;

    spawn(async move {
        match wait_for_sas(request).await {
            Ok(sas) => {
                let device_id = sas.other_device().device_id().to_string();
                set_active_sas_verification(user_id, device_id, sas).await;
            }
            Err(error) => {
                if !has_active_sas().await {
                    send_verification_status_error(error).await;
                }
            }
        }
    });

    Ok(())
}

pub async fn accept_pending_sas_verification() -> Result<(), String> {
    let pending_request = {
        let mut pending_guard = PENDING_SAS_REQUEST.write().await;
        pending_guard.take()
    };
    let Some(pending_request) = pending_request else {
        return Err("No incoming emoji verification request".to_string());
    };

    pending_request
        .request
        .accept_with_methods(vec![VerificationMethod::SasV1])
        .await
        .map_err(|e| format!("Failed to accept verification request: {e}"))?;

    current_verification_status().await.send_signal_to_dart();

    spawn(async move {
        match wait_for_sas(pending_request.request).await {
            Ok(sas) => {
                set_active_sas_verification(
                    pending_request.user_id,
                    pending_request.device_id,
                    sas,
                )
                .await;
            }
            Err(error) => send_verification_status_error(error).await,
        }
    });

    Ok(())
}

async fn send_verification_status_error(error: String) {
    let mut status = current_verification_status().await;
    status.error = Some(error);
    status.send_signal_to_dart();
}

async fn wait_for_sas(
    request: matrix_sdk::encryption::verification::VerificationRequest,
) -> Result<SasVerification, String> {
    if let Some(sas) = sas_from_request_state(&request, request.state()).await? {
        return Ok(sas);
    }

    let mut changes = request.changes();
    while let Some(state) = changes.next().await {
        if let Some(sas) = sas_from_request_state(&request, state).await? {
            return Ok(sas);
        }
    }

    Err("Verification request ended unexpectedly".to_string())
}

async fn sas_from_request_state(
    request: &VerificationRequest,
    state: matrix_sdk::encryption::verification::VerificationRequestState,
) -> Result<Option<SasVerification>, String> {
    match state {
        matrix_sdk::encryption::verification::VerificationRequestState::Ready { .. }
            if request.we_started() =>
        {
            start_sas_verification_flow(request).await.map(Some)
        }
        matrix_sdk::encryption::verification::VerificationRequestState::Transitioned {
            verification,
        } => {
            let sas = verification.sas().ok_or_else(|| {
                "The other device chose an unsupported verification method".to_string()
            })?;
            accept_sas_if_needed(&sas).await?;
            Ok(Some(sas))
        }
        matrix_sdk::encryption::verification::VerificationRequestState::Cancelled(info) => {
            Err(format!("Verification cancelled: {}", info.reason()))
        }
        matrix_sdk::encryption::verification::VerificationRequestState::Done => {
            Err("Verification finished before emoji comparison".to_string())
        }
        _ => Ok(None),
    }
}

async fn start_sas_verification_flow(
    request: &VerificationRequest,
) -> Result<SasVerification, String> {
    request
        .start_sas()
        .await
        .map_err(|e| format!("Failed to start emoji verification: {}", e))?
        .ok_or_else(|| "Emoji verification is not available".to_string())
}

async fn accept_sas_if_needed(sas: &SasVerification) -> Result<(), String> {
    if matches!(sas.state(), SasState::Started { .. })
        || matches!(sas.state(), SasState::Created { .. }) && !sas.we_started()
    {
        sas.accept()
            .await
            .map_err(|e| format!("Failed to accept emoji verification: {e}"))?;
    }

    Ok(())
}

async fn set_active_sas_verification(user_id: String, device_id: String, sas: SasVerification) {
    let mut pending_guard = PENDING_SAS_REQUEST.write().await;
    *pending_guard = None;
    drop(pending_guard);

    let mut sas_guard = ACTIVE_SAS.write().await;
    if let Some(active_sas) = sas_guard.as_ref() {
        if active_sas.user_id == user_id
            && active_sas.device_id == device_id
            && sas_state_rank(&sas.state()) < sas_state_rank(&active_sas.sas.state())
        {
            return;
        }
    }
    *sas_guard = Some(ActiveSasVerification {
        user_id,
        device_id,
        sas: sas.clone(),
    });
    drop(sas_guard);

    spawn_sas_state_listener(sas);
    current_verification_status().await.send_signal_to_dart();
}

fn sas_state_rank(state: &SasState) -> u8 {
    match state {
        SasState::Created { .. } => 0,
        SasState::Started { .. } => 1,
        SasState::Accepted { .. } => 2,
        SasState::KeysExchanged { .. } => 3,
        SasState::Confirmed => 4,
        SasState::Done { .. } => 5,
        SasState::Cancelled(_) => 6,
    }
}

fn spawn_sas_state_listener(sas: SasVerification) {
    spawn(async move {
        let mut changes = sas.changes();
        while let Some(state) = changes.next().await {
            current_verification_status().await.send_signal_to_dart();
            if matches!(state, SasState::Done { .. } | SasState::Cancelled(_)) {
                break;
            }
        }
    });
}

pub async fn poll_sas_verification() {
    current_verification_status().await.send_signal_to_dart();
}

pub async fn confirm_sas_verification() -> Result<(), String> {
    let active_sas = {
        let sas_guard = ACTIVE_SAS.read().await;
        sas_guard.as_ref().cloned()
    };
    let Some(active_sas) = active_sas else {
        return Err("No active emoji verification".to_string());
    };

    active_sas
        .sas
        .confirm()
        .await
        .map_err(|e| format!("Failed to confirm verification: {}", e))?;

    current_verification_status().await.send_signal_to_dart();
    Ok(())
}

async fn has_active_sas() -> bool {
    let sas_guard = ACTIVE_SAS.read().await;
    sas_guard.is_some()
}

pub async fn cancel_sas_verification() {
    let pending_request = {
        let mut pending_guard = PENDING_SAS_REQUEST.write().await;
        pending_guard.take()
    };
    if let Some(pending_request) = pending_request {
        let _ = pending_request.request.cancel().await;
    }

    let active_sas = {
        let mut sas_guard = ACTIVE_SAS.write().await;
        sas_guard.take()
    };

    if let Some(active_sas) = active_sas {
        let _ = active_sas.sas.cancel().await;
    }
    current_verification_status().await.send_signal_to_dart();
}

async fn current_pending_sas_request() -> Option<PendingSasVerificationRequestData> {
    let pending_request = {
        let pending_guard = PENDING_SAS_REQUEST.read().await;
        pending_guard.as_ref().cloned()
    }?;

    if pending_request.request.is_done() || pending_request.request.is_cancelled() {
        let mut pending_guard = PENDING_SAS_REQUEST.write().await;
        *pending_guard = None;
        return None;
    }

    Some(PendingSasVerificationRequestData {
        user_id: pending_request.user_id,
        device_id: pending_request.device_id,
        we_started: pending_request.we_started,
    })
}

async fn current_active_sas() -> Option<SasVerificationData> {
    let active_sas = {
        let sas_guard = ACTIVE_SAS.read().await;
        sas_guard.as_ref().cloned()
    }?;

    let _ = accept_sas_if_needed(&active_sas.sas).await;

    let state = if active_sas.sas.is_done() {
        let mut sas_guard = ACTIVE_SAS.write().await;
        *sas_guard = None;
        spawn_active_timeline_decryption_retry();
        SasVerificationStateData::Done
    } else if active_sas.sas.is_cancelled() {
        let mut sas_guard = ACTIVE_SAS.write().await;
        *sas_guard = None;
        SasVerificationStateData::Cancelled
    } else {
        match active_sas.sas.state() {
            SasState::Created { .. } | SasState::Started { .. } => {
                SasVerificationStateData::Requested
            }
            SasState::Accepted { .. } => SasVerificationStateData::Accepted,
            SasState::KeysExchanged { .. } => SasVerificationStateData::ReadyToCompare,
            SasState::Confirmed => SasVerificationStateData::Confirmed,
            SasState::Done { .. } => SasVerificationStateData::Done,
            SasState::Cancelled(_) => SasVerificationStateData::Cancelled,
        }
    };

    let we_started = active_sas.sas.we_started();
    let is_self_verification = active_sas.sas.is_self_verification();
    let emojis = active_sas
        .sas
        .emoji()
        .map(|emojis| {
            emojis
                .iter()
                .map(|emoji| VerificationEmojiData {
                    symbol: emoji.symbol.to_owned(),
                    description: emoji.description.to_owned(),
                })
                .collect()
        })
        .unwrap_or_default();

    Some(SasVerificationData {
        user_id: active_sas.user_id,
        device_id: active_sas.device_id,
        state,
        emojis,
        we_started,
        is_self_verification,
    })
}

async fn build_room_list(client: &Client) -> Vec<RoomSummaryData> {
    let mut rooms = Vec::new();
    let latest_events = client.latest_events().await;
    for room in client.rooms() {
        let _ = latest_events.listen_to_room(room.room_id()).await;
        if let Some(summary) = build_room_summary(&room).await {
            rooms.push(summary);
        }
    }
    rooms
}

async fn push_room_list_update_for_client(client: &Client) {
    let rooms = build_room_list(client).await;
    RoomListResponse { rooms }.send_signal_to_dart();
}

pub async fn push_room_list_update() {
    let client = {
        let guard = CLIENT.read().await;
        guard.as_ref().cloned()
    };
    let Some(client) = client else {
        return;
    };

    push_room_list_update_for_client(&client).await;
}

/// Requests a coalesced full room list rebuild.
///
/// Bursts of sync responses collapse into a single debounced rebuild handled by
/// the worker spawned in `spawn_room_list_refresh_worker`, avoiding a full
/// O(rooms) rebuild and resend per `sync_once`.
fn request_room_list_refresh() {
    ROOM_LIST_REFRESH.notify_one();
}

fn spawn_room_list_refresh_worker(client: Arc<Client>, cancel: CancellationToken) {
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = ROOM_LIST_REFRESH.notified() => {}
            }
            if cancel.is_cancelled() {
                break;
            }
            tokio::time::sleep(ROOM_LIST_REFRESH_DEBOUNCE).await;
            push_room_list_update_for_client(&client).await;
        }
    });
}

/// Rebuilds and sends a single room's summary instead of the whole list.
///
/// Used for high-frequency, room-scoped events (incoming messages, read
/// receipts) so a message in one room no longer rebuilds every room's summary.
async fn push_room_summary_update(room_id: &str) {
    let client = {
        let guard = CLIENT.read().await;
        guard.as_ref().cloned()
    };
    let Some(client) = client else {
        return;
    };
    let Ok(parsed_room_id) = matrix_sdk::ruma::RoomId::parse(room_id) else {
        return;
    };
    let Some(room) = client.get_room(&parsed_room_id) else {
        request_room_list_refresh();
        return;
    };

    let latest_events = client.latest_events().await;
    let _ = latest_events.listen_to_room(room.room_id()).await;

    match build_room_summary(&room).await {
        Some(room) => RoomSummaryUpdateResponse { room }.send_signal_to_dart(),
        None => request_room_list_refresh(),
    }
}

pub async fn get_room_avatar(
    room_id: &str,
    avatar_url: &str,
    width: u32,
    height: u32,
) -> Result<Option<Vec<u8>>, String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    get_avatar_media(&client, avatar_url, width, height).await
}

pub async fn get_account_avatar(
    avatar_url: &str,
    width: u32,
    height: u32,
) -> Result<Option<Vec<u8>>, String> {
    let client = current_client().await?;
    get_avatar_media(&client, avatar_url, width, height).await
}

async fn get_avatar_media(
    client: &Client,
    avatar_url: &str,
    width: u32,
    height: u32,
) -> Result<Option<Vec<u8>>, String> {
    if avatar_url.is_empty() {
        return Ok(None);
    }

    let thumbnail_settings = MediaThumbnailSettings::new(width.max(1).into(), height.max(1).into());
    let source = MediaSource::Plain(matrix_sdk::ruma::OwnedMxcUri::from(avatar_url.to_owned()));
    let thumbnail_request = MediaRequestParameters {
        source: source.clone(),
        format: MediaFormat::Thumbnail(thumbnail_settings),
    };
    let media = client.media();

    match media.get_media_content(&thumbnail_request, true).await {
        Ok(bytes) => Ok(Some(bytes)),
        Err(thumbnail_error) => {
            let file_request = MediaRequestParameters {
                source,
                format: MediaFormat::File,
            };

            media
                .get_media_content(&file_request, true)
                .await
                .map(Some)
                .map_err(|file_error| {
                    format!(
                        "Failed to load avatar thumbnail: {thumbnail_error}; failed to load original avatar: {file_error}"
                    )
                })
        }
    }
}

pub async fn get_message_image(
    room_id: &str,
    image_source: &str,
    image_thumbnail_source: Option<&str>,
    width: u32,
    height: u32,
) -> Result<Option<Vec<u8>>, String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    let source = serde_json::from_str::<MediaSource>(image_source)
        .map_err(|error| format!("Invalid image source: {error}"))?;
    let thumbnail_source = image_thumbnail_source
        .map(serde_json::from_str::<MediaSource>)
        .transpose()
        .map_err(|error| format!("Invalid image thumbnail source: {error}"))?;
    let thumbnail_settings = MediaThumbnailSettings::new(width.max(1).into(), height.max(1).into());
    let media = client.media();

    let requests = [
        Some((
            "generated thumbnail",
            MediaRequestParameters {
                source: source.clone(),
                format: MediaFormat::Thumbnail(thumbnail_settings),
            },
        )),
        thumbnail_source.map(|source| {
            (
                "event thumbnail",
                MediaRequestParameters {
                    source,
                    format: MediaFormat::File,
                },
            )
        }),
        Some((
            "original image",
            MediaRequestParameters {
                source,
                format: MediaFormat::File,
            },
        )),
    ];
    let mut errors = Vec::new();

    for (label, request) in requests.into_iter().flatten() {
        match timeout(
            MESSAGE_IMAGE_DOWNLOAD_TIMEOUT,
            media.get_media_content(&request, true),
        )
        .await
        {
            Ok(Ok(bytes)) => return Ok(Some(bytes)),
            Ok(Err(error)) => errors.push(format!("{label}: {error}")),
            Err(_) => errors.push(format!("{label}: timed out")),
        }
    }

    Err(format!("Failed to load image: {}", errors.join("; ")))
}

pub async fn save_message_file(
    room_id: &str,
    file_source: &str,
    destination_path: &str,
    file_name: String,
    mime_type: &str,
) -> Result<(), String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    let source = serde_json::from_str::<MediaSource>(file_source)
        .map_err(|error| format!("Invalid file source: {error}"))?;
    let request = MediaRequestParameters {
        source,
        format: MediaFormat::File,
    };
    let destination = Path::new(destination_path);
    let parent = destination
        .parent()
        .ok_or_else(|| "Invalid save location".to_string())?;
    std::fs::create_dir_all(parent)
        .map_err(|error| format!("Failed to prepare save location: {error}"))?;
    let parsed_mime_type = mime_type.parse().unwrap_or(mime::APPLICATION_OCTET_STREAM);
    let media_file = client
        .media()
        .get_media_file(
            &request,
            Some(file_name),
            &parsed_mime_type,
            false,
            Some(parent.to_string_lossy().into_owned()),
        )
        .await
        .map_err(|error| format!("Failed to download file: {error}"))?;

    media_file
        .persist(destination)
        .map(|_| ())
        .map_err(|error| format!("Failed to save file: {error}"))
}

pub async fn get_message_audio(
    room_id: &str,
    audio_source: &str,
) -> Result<Option<Vec<u8>>, String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    let source = serde_json::from_str::<MediaSource>(audio_source)
        .map_err(|error| format!("Invalid audio source: {error}"))?;
    let request = MediaRequestParameters {
        source,
        format: MediaFormat::File,
    };

    match timeout(
        MESSAGE_AUDIO_DOWNLOAD_TIMEOUT,
        client.media().get_media_content(&request, true),
    )
    .await
    {
        Ok(Ok(bytes)) => Ok(Some(bytes)),
        Ok(Err(error)) => Err(format!("Failed to load audio: {error}")),
        Err(_) => Err("Failed to load audio: timed out".to_string()),
    }
}

async fn direct_chat_member(room: &Room) -> Option<matrix_sdk::room::RoomMember> {
    let members = room.members_no_sync(RoomMemberships::ACTIVE).await.ok()?;
    members.into_iter().find(|member| !member.is_account_user())
}

async fn build_room_summary(room: &Room) -> Option<RoomSummaryData> {
    let id = room.room_id().to_string();
    let room_state = room.state();
    if !matches!(room_state, RoomState::Joined | RoomState::Invited) {
        return None;
    }
    let is_invited = matches!(room_state, RoomState::Invited);

    let name = room
        .cached_display_name()
        .map(|d| d.to_string())
        .or_else(|| room.name())
        .unwrap_or_else(|| id.clone());

    let is_direct = room.is_direct().await.unwrap_or(false);
    let direct_member_avatar_url = if is_direct {
        direct_chat_member(room)
            .await
            .and_then(|member| member.avatar_url().map(|url| url.to_string()))
    } else {
        None
    };
    let avatar_url = direct_member_avatar_url.or_else(|| room.avatar_url().map(|u| u.to_string()));

    let is_encrypted = matches!(
        room.encryption_state(),
        matrix_sdk::EncryptionState::Encrypted
    );

    let is_pinned = room.is_favourite();

    let last_message = build_last_message(room, &id).await;

    let unread_count = room.num_unread_notifications() as u32;
    let unread_mentions_count = room.num_unread_mentions() as u32;

    Some(RoomSummaryData {
        id,
        name,
        avatar_url,
        is_invited,
        is_encrypted,
        is_pinned,
        last_message,
        unread_count,
        unread_mentions_count,
        presence_state: PresenceStateData::Unknown,
    })
}

async fn build_last_message(room: &Room, room_id: &str) -> Option<RoomMessageBriefData> {
    if let Some(message) = build_last_message_from_timeline_cache(room_id).await {
        return Some(message);
    }

    let latest = room.latest_event();
    match latest {
        LatestEventValue::Remote(event) => extract_latest_event(&event, room).await,
        LatestEventValue::RemoteInvite {
            inviter, timestamp, ..
        } => {
            let sender_id = inviter
                .map(|user_id| user_id.to_string())
                .unwrap_or_else(|| "System".to_string());
            Some(RoomMessageBriefData {
                content: "Invited you to this room".to_string(),
                timestamp_millis: timestamp.get().into(),
                sender_id: sender_id.clone(),
                sender_name: sender_id,
                is_own_message: false,
            })
        }
        LatestEventValue::LocalIsSending(_)
        | LatestEventValue::LocalHasBeenSent { .. }
        | LatestEventValue::LocalCannotBeSent(_) => {
            // For local events, use the timestamp from the room helper
            let timestamp_millis = room
                .latest_event_timestamp()
                .map(|t| t.get().into())
                .unwrap_or(0);
            let sender_id = room.own_user_id().to_string();
            Some(RoomMessageBriefData {
                content: "Sending...".to_string(),
                timestamp_millis,
                sender_id,
                sender_name: "You".to_string(),
                is_own_message: true,
            })
        }
        LatestEventValue::None => None,
    }
}

async fn build_last_message_from_timeline_cache(room_id: &str) -> Option<RoomMessageBriefData> {
    let timeline = {
        let timelines = ROOM_TIMELINES.read().await;
        match timelines.get(room_id) {
            Some(RoomTimelineEntry::Ready(timeline)) => Some(timeline.clone()),
            _ => None,
        }
    }?;

    let messages = timeline.messages.read().await;
    let latest_message = messages.last()?;
    Some(RoomMessageBriefData {
        content: room_preview_from_chat_message(latest_message),
        timestamp_millis: latest_message.timestamp_millis,
        sender_id: latest_message.sender_id.clone(),
        sender_name: latest_message.sender_name.clone(),
        is_own_message: latest_message.is_me,
    })
}

fn room_preview_from_chat_message(message: &ChatMessageData) -> String {
    let body = message.body.trim();
    if !body.is_empty() {
        return collapse_whitespace(room_preview_body(body, message.is_edited));
    }
    if message.image_source.is_some() {
        return "Image".to_string();
    }
    if message.audio_source.is_some() {
        return audio_preview_label(message.is_voice_message);
    }
    if let Some(file_name) = message.file_name.as_deref() {
        return format!("File: {file_name}");
    }
    if let Some(poll) = message.poll.as_ref() {
        return poll.question.clone();
    }

    "New message".to_string()
}

fn room_preview_body(body: &str, is_edited: bool) -> &str {
    if is_edited {
        return body.strip_prefix("* ").unwrap_or(body);
    }

    body
}

fn collapse_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn audio_preview_label(is_voice_message: bool) -> String {
    if is_voice_message {
        "Voice message".to_string()
    } else {
        "Audio".to_string()
    }
}

fn raw_json_value(event: &TimelineEvent) -> Option<serde_json::Value> {
    serde_json::from_str(event.raw().json().get()).ok()
}

fn parse_message_content(json: &serde_json::Value) -> Option<String> {
    let content_value = latest_message_content(json)?;
    let body = content_value
        .get("body")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    let msgtype = content_value.get("msgtype").and_then(|v| v.as_str())?;
    let display_content = match msgtype {
        "m.text" | "m.notice" | "m.emote" if !body.is_empty() => collapse_whitespace(body),
        "m.image" => "Image".to_string(),
        "m.video" => "Video".to_string(),
        "m.audio" => audio_preview_label(latest_event_is_voice_message(content_value)),
        "m.file" => "File".to_string(),
        _ => "New message".to_string(),
    };
    Some(display_content)
}

fn latest_message_content(json: &serde_json::Value) -> Option<&serde_json::Value> {
    let content = json.get("content")?;
    let is_replacement = content
        .get("m.relates_to")
        .and_then(|relates_to| relates_to.get("rel_type"))
        .and_then(|value| value.as_str())
        == Some("m.replace");

    if is_replacement {
        return content.get("m.new_content").or(Some(content));
    }

    Some(content)
}

fn latest_event_is_voice_message(content: &serde_json::Value) -> bool {
    content.get("org.matrix.msc3245.voice").is_some()
        || content.get("m.voice").is_some()
        || content.get("voice").is_some()
}

fn latest_event_timestamp_millis(event: &TimelineEvent) -> i64 {
    event.timestamp().map(|t| t.get().into()).unwrap_or(0)
}

fn latest_event_sender_id(json: &serde_json::Value) -> String {
    json.get("sender")
        .and_then(|v| v.as_str())
        .unwrap_or("Unknown")
        .to_string()
}

async fn get_sender_display_name(room: &Room, user_id: &str) -> Option<String> {
    let parsed_id = matrix_sdk::ruma::UserId::parse(user_id).ok()?;
    room.get_member(&parsed_id)
        .await
        .ok()
        .flatten()
        .and_then(|m| m.display_name().map(|d| d.to_owned()))
}

async fn extract_latest_event(event: &TimelineEvent, room: &Room) -> Option<RoomMessageBriefData> {
    let json = raw_json_value(event)?;
    let sender_id = latest_event_sender_id(&json);
    let sender_name = get_sender_display_name(room, &sender_id)
        .await
        .unwrap_or_else(|| sender_id.clone());
    let content = parse_message_content(&json)
        .or_else(|| parse_latest_system_event_content(&json, &sender_name))?;
    let is_own_message = sender_id == room.own_user_id().as_str();

    Some(RoomMessageBriefData {
        content,
        timestamp_millis: latest_event_timestamp_millis(event),
        sender_id,
        sender_name,
        is_own_message,
    })
}

fn parse_latest_system_event_content(
    json: &serde_json::Value,
    sender_name: &str,
) -> Option<String> {
    let event_type = json.get("type")?.as_str()?;
    match event_type {
        "m.room.member" => parse_latest_membership_event_content(json, sender_name),
        "m.room.name" => Some(format!("{sender_name} changed the room name")),
        "m.room.topic" => Some(format!("{sender_name} changed the room topic")),
        "m.room.avatar" => Some(format!("{sender_name} changed the room avatar")),
        "m.room.encryption" => Some("Messages in this room are now encrypted".to_string()),
        _ => None,
    }
}

fn parse_latest_membership_event_content(
    json: &serde_json::Value,
    sender_name: &str,
) -> Option<String> {
    let content = json.get("content")?;
    let membership = content.get("membership")?.as_str()?;
    let previous_content = json
        .get("unsigned")
        .and_then(|unsigned| unsigned.get("prev_content"));
    let previous_membership = previous_content
        .and_then(|content| content.get("membership"))
        .and_then(|value| value.as_str());
    let member_name = content
        .get("displayname")
        .and_then(|value| value.as_str())
        .or_else(|| json.get("state_key").and_then(|value| value.as_str()))
        .unwrap_or(sender_name);

    match (previous_membership, membership) {
        (Some("join"), "leave") => Some(format!("{member_name} left the room")),
        (Some("invite"), "join") => Some(format!("{member_name} accepted the invitation")),
        (Some("invite"), "leave") => Some(format!("{member_name} declined the invitation")),
        (_, "join") => Some(format!("{member_name} joined the room")),
        (_, "invite") => Some(format!("{member_name} was invited")),
        (_, "ban") => Some(format!("{member_name} was banned")),
        (_, "knock") => Some(format!("{member_name} requested to join the room")),
        (_, "leave") => Some(format!("{member_name} left the room")),
        _ => None,
    }
}

pub async fn current_room_list() -> Vec<RoomSummaryData> {
    let client = {
        let guard = CLIENT.read().await;
        guard.as_ref().cloned()
    };
    let Some(client) = client else {
        return Vec::new();
    };
    build_room_list(&client).await
}

pub async fn mark_room_as_read(room_id: &str) -> bool {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return false;
    };

    let marked_as_read = room_timeline.timeline.mark_as_read(ReceiptType::Read).await;
    if marked_as_read.is_ok() {
        push_room_summary_update(room_id).await;
        return true;
    }

    false
}

pub async fn accept_room_invite(room_id: &str) -> Result<(), String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Invited) {
        return Err("Room is not in invited state".to_string());
    }

    room.join()
        .await
        .map_err(|error| format!("Failed to accept invite: {error}"))?;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn reject_room_invite(room_id: &str) -> Result<(), String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Invited) {
        return Err("Room is not in invited state".to_string());
    }

    room.leave()
        .await
        .map_err(|error| format!("Failed to reject invite: {error}"))?;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn leave_joined_room(room_id: &str) -> Result<(), String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Joined) {
        return Err("Room is not in joined state".to_string());
    }

    room.leave()
        .await
        .map_err(|error| format!("Failed to leave room: {error}"))?;
    remove_room_timeline(room_id).await;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn set_room_pinned(room_id: &str, is_pinned: bool) -> Result<(), String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Joined) {
        return Err("Room is not in joined state".to_string());
    }

    room.set_is_favourite(is_pinned, None)
        .await
        .map_err(|error| format!("Failed to update room favourite tag: {error}"))?;
    Ok(())
}

pub async fn create_direct_chat(user_id: String) -> Result<String, String> {
    let user_id =
        UserId::parse(user_id.trim()).map_err(|error| format!("Invalid user id: {error}"))?;
    let client = current_client().await?;

    if client.user_id() == Some(user_id.as_ref()) {
        return Err("Cannot create a direct chat with yourself".to_string());
    }

    if let Some(room) = client.get_dm_room(user_id.as_ref()) {
        push_room_list_update_for_client(&client).await;
        return Ok(room.room_id().to_string());
    }

    let room = client
        .create_dm(user_id.as_ref())
        .await
        .map_err(|error| format!("Failed to create direct chat: {error}"))?;
    push_room_list_update_for_client(&client).await;
    Ok(room.room_id().to_string())
}

pub async fn create_group_room(
    name: String,
    topic: Option<String>,
    room_alias_name: Option<String>,
    invite_user_ids: Vec<String>,
    is_public: bool,
    is_encrypted: bool,
) -> Result<String, String> {
    let name = name.trim();
    if name.is_empty() {
        return Err("Room name cannot be empty".to_string());
    }

    let client = current_client().await?;
    let mut request = MatrixCreateRoomRequest::new();
    request.name = Some(name.to_string());
    request.topic = non_empty_string(topic);
    request.room_alias_name = non_empty_string(room_alias_name).and_then(normalize_room_alias_name);
    request.invite = invite_user_ids
        .into_iter()
        .map(|user_id| {
            UserId::parse(user_id.trim())
                .map_err(|error| format!("Invalid invitee user id: {error}"))
        })
        .collect::<Result<Vec<_>, _>>()?;
    request.is_direct = false;
    request.preset = Some(if is_public {
        RoomPreset::PublicChat
    } else {
        RoomPreset::PrivateChat
    });
    request.visibility = if is_public {
        Visibility::Public
    } else {
        Visibility::Private
    };
    if is_encrypted {
        request.initial_state.push(
            InitialStateEvent::with_empty_state_key(
                RoomEncryptionEventContent::with_recommended_defaults(),
            )
            .to_raw_any(),
        );
    }

    let room = client
        .create_room(request)
        .await
        .map_err(|error| format!("Failed to create room: {error}"))?;
    push_room_list_update_for_client(&client).await;
    Ok(room.room_id().to_string())
}

pub async fn invite_user_to_room(room_id: &str, user_id: &str) -> Result<(), String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    let user_id_parsed =
        UserId::parse(user_id.trim()).map_err(|error| format!("Invalid user id: {error}"))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Joined) {
        return Err("You must be joined to the room to invite users".to_string());
    }

    room.invite_user_by_id(&user_id_parsed)
        .await
        .map_err(|error| format!("Failed to invite user: {error}"))?;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn get_room_members(room_id: &str) -> Result<Vec<RoomMemberData>, String> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| format!("Invalid room id: {error}"))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Joined) {
        return Err("You must be joined to the room to view members".to_string());
    }

    let current_user_id = client.user_id().map(|user_id| user_id.to_owned());
    let mut members = room
        .members(RoomMemberships::ACTIVE)
        .await
        .map_err(|error| format!("Failed to load room members: {error}"))?
        .into_iter()
        .filter_map(|member| {
            let membership = match member.membership() {
                MembershipState::Join => RoomMemberMembershipData::Joined,
                MembershipState::Invite => RoomMemberMembershipData::Invited,
                _ => return None,
            };
            let is_current_user = current_user_id
                .as_ref()
                .is_some_and(|user_id| user_id == member.user_id());

            Some(RoomMemberData {
                user_id: member.user_id().to_string(),
                display_name: member.name().to_string(),
                avatar_url: member.avatar_url().map(|url| url.to_string()),
                membership,
                role: room_member_role_data(member.suggested_role_for_power_level()),
                is_current_user,
            })
        })
        .collect::<Vec<_>>();

    members.sort_by(|left, right| {
        let left_name = left.display_name.to_lowercase();
        let right_name = right.display_name.to_lowercase();
        (
            !left.is_current_user,
            room_member_role_sort_order(&left.role),
            room_member_membership_sort_order(&left.membership),
            left_name,
            &left.user_id,
        )
            .cmp(&(
                !right.is_current_user,
                room_member_role_sort_order(&right.role),
                room_member_membership_sort_order(&right.membership),
                right_name,
                &right.user_id,
            ))
    });

    Ok(members)
}

fn room_member_role_data(role: RoomMemberRole) -> RoomMemberRoleData {
    match role {
        RoomMemberRole::Creator => RoomMemberRoleData::Creator,
        RoomMemberRole::Administrator => RoomMemberRoleData::Administrator,
        RoomMemberRole::Moderator => RoomMemberRoleData::Moderator,
        RoomMemberRole::User => RoomMemberRoleData::User,
    }
}

fn room_member_role_sort_order(role: &RoomMemberRoleData) -> u8 {
    match role {
        RoomMemberRoleData::Creator => 0,
        RoomMemberRoleData::Administrator => 1,
        RoomMemberRoleData::Moderator => 2,
        RoomMemberRoleData::User => 3,
    }
}

fn room_member_membership_sort_order(membership: &RoomMemberMembershipData) -> u8 {
    match membership {
        RoomMemberMembershipData::Joined => 0,
        RoomMemberMembershipData::Invited => 1,
    }
}

fn non_empty_string(value: Option<String>) -> Option<String> {
    value.and_then(|text| {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            None
        } else {
            Some(trimmed.to_string())
        }
    })
}

fn normalize_room_alias_name(alias: String) -> Option<String> {
    let localpart = alias
        .trim()
        .trim_start_matches('#')
        .split(':')
        .next()
        .unwrap_or("")
        .trim();

    if localpart.is_empty() {
        None
    } else {
        Some(localpart.to_string())
    }
}

pub async fn current_account_info() -> Option<crate::signals::AccountInfoResponse> {
    let client = {
        let guard = CLIENT.read().await;
        guard.as_ref().cloned()
    };
    let Some(client) = client else {
        return None;
    };
    current_account_info_for_client(&client).await
}

pub async fn update_account_profile(
    display_name: Option<String>,
    update_avatar: bool,
    avatar_content_type: Option<String>,
    avatar_data: Vec<u8>,
) -> crate::signals::UpdateAccountProfileResponse {
    let result = async {
        let client = current_client().await?;
        let account = client.account();

        if let Some(display_name) = display_name.as_deref() {
            account
                .set_display_name(Some(display_name))
                .await
                .map_err(|error| format!("Failed to update display name: {error}"))?;
        }

        if update_avatar {
            if avatar_data.is_empty() {
                return Err("Selected avatar is empty".to_string());
            }
            let avatar_content_type = avatar_content_type
                .as_deref()
                .unwrap_or("image/jpeg")
                .parse::<mime::Mime>()
                .map_err(|error| format!("Invalid avatar content type: {error}"))?;
            account
                .upload_avatar(&avatar_content_type, avatar_data)
                .await
                .map_err(|error| format!("Failed to update avatar: {error}"))?;
        }

        current_account_info_for_client(&client)
            .await
            .ok_or_else(|| "Profile is unavailable after update".to_string())
    }
    .await;

    match result {
        Ok(profile) => crate::signals::UpdateAccountProfileResponse {
            success: true,
            error: None,
            matrix_id: profile.matrix_id,
            display_name: profile.display_name,
            avatar_url: profile.avatar_url,
        },
        Err(error) => crate::signals::UpdateAccountProfileResponse {
            success: false,
            error: Some(error),
            matrix_id: None,
            display_name: None,
            avatar_url: None,
        },
    }
}

async fn current_account_info_for_client(
    client: &Client,
) -> Option<crate::signals::AccountInfoResponse> {
    let user_id = client.user_id()?.to_string();
    let account = client.account();
    let display_name = account
        .get_display_name()
        .await
        .ok()
        .flatten()
        .unwrap_or_else(|| user_id.clone());
    let avatar_url = account
        .get_avatar_url()
        .await
        .ok()
        .flatten()
        .map(|url| url.to_string());
    Some(crate::signals::AccountInfoResponse {
        matrix_id: Some(user_id),
        display_name: Some(display_name),
        avatar_url,
    })
}

async fn clear_room_timelines() {
    let mut timelines = ROOM_TIMELINES.write().await;
    for timeline in timelines.drain().filter_map(|(_, entry)| match entry {
        RoomTimelineEntry::Ready(timeline) => Some(timeline),
        RoomTimelineEntry::Creating(_) => None,
    }) {
        timeline.subscription.abort();
    }
}

async fn remove_room_timeline(room_id: &str) {
    let entry = {
        let mut timelines = ROOM_TIMELINES.write().await;
        timelines.remove(room_id)
    };

    if let Some(RoomTimelineEntry::Ready(timeline)) = entry {
        timeline.subscription.abort();
    }
}

async fn ensure_room_timeline(room_id: &str) -> Option<Arc<RoomTimelineState>> {
    let room_id = room_id.to_owned();
    let creation = {
        let mut timelines = ROOM_TIMELINES.write().await;
        match timelines.get(&room_id) {
            Some(RoomTimelineEntry::Ready(timeline)) => return Some(timeline.clone()),
            Some(RoomTimelineEntry::Creating(creation)) => creation.clone(),
            None => {
                let creation = create_room_timeline(room_id.clone()).boxed().shared();
                timelines.insert(
                    room_id.clone(),
                    RoomTimelineEntry::Creating(creation.clone()),
                );
                creation
            }
        }
    };

    let timeline = creation.await;

    let mut timelines = ROOM_TIMELINES.write().await;
    match timelines.get(&room_id) {
        Some(RoomTimelineEntry::Ready(existing)) => Some(existing.clone()),
        Some(RoomTimelineEntry::Creating(_)) => {
            if let Some(timeline) = timeline {
                timelines.insert(room_id, RoomTimelineEntry::Ready(timeline.clone()));
                Some(timeline)
            } else {
                timelines.remove(&room_id);
                None
            }
        }
        None => timeline,
    }
}

async fn create_room_timeline(room_id: String) -> Option<Arc<RoomTimelineState>> {
    let client = {
        let guard = CLIENT.read().await;
        guard.as_ref().cloned()
    };
    let Some(client) = client else {
        return None;
    };

    let room_id_parsed = match matrix_sdk::ruma::RoomId::parse(&room_id) {
        Ok(id) => id,
        Err(_) => return None,
    };

    let Some(room) = client.get_room(&room_id_parsed) else {
        return None;
    };

    let timeline = Arc::new(
        matrix_sdk_ui::timeline::RoomExt::timeline(&room)
            .await
            .ok()?,
    );
    let (initial_items, mut timeline_stream) = timeline.subscribe().await;
    let mut items = initial_items.into_iter().collect::<Vec<_>>();
    let permissions = room_message_permissions(&room).await;
    let own_user_id = room.own_user_id().to_owned();
    let messages = Arc::new(RwLock::new(timeline_items_to_chat_messages(
        &items,
        permissions,
        &own_user_id,
    )));
    let unable_to_decrypt_session_ids = Arc::new(RwLock::new(
        timeline_items_to_unable_to_decrypt_session_ids(&items),
    ));
    let stream_messages = messages.clone();
    let stream_unable_to_decrypt_session_ids = unable_to_decrypt_session_ids.clone();
    let stream_room = room.clone();
    let stream_room_id = room_id.clone();
    let stream_own_user_id = own_user_id.clone();

    let subscription = spawn(async move {
        while let Some(diffs) = timeline_stream.next().await {
            let permissions = room_message_permissions(&stream_room).await;
            let message_diffs = {
                let mut messages = stream_messages.write().await;
                apply_timeline_diffs(
                    &stream_room_id,
                    &mut items,
                    &mut messages,
                    diffs,
                    Vec::new(),
                    permissions,
                    &stream_own_user_id,
                )
            };
            {
                let mut unable_to_decrypt_session_ids =
                    stream_unable_to_decrypt_session_ids.write().await;
                *unable_to_decrypt_session_ids =
                    timeline_items_to_unable_to_decrypt_session_ids(&items);
            }

            for diff in message_diffs {
                diff.send_signal_to_dart();
            }

            push_room_summary_update(&stream_room_id).await;
        }
    });

    Some(Arc::new(RoomTimelineState {
        timeline,
        messages,
        unable_to_decrypt_session_ids,
        reached_start: AtomicBool::new(false),
        is_paginating_backwards: AtomicBool::new(false),
        subscription,
    }))
}

/// Applies timeline diffs to both the raw `items` and the visible `messages`
/// snapshot in lock-step, returning the incremental diffs to forward to Dart.
///
/// Maintaining `messages` incrementally avoids rebuilding the entire
/// `Vec<ChatMessageData>` on every diff batch. The invariant
/// `messages.len() == visible_message_count(items)` holds because
/// `timeline_item_to_chat_message` yields `Some` exactly for items that
/// `timeline_item_is_visible_message` accepts.
fn apply_timeline_diffs(
    room_id: &str,
    items: &mut Vec<Arc<TimelineItem>>,
    messages: &mut Vec<ChatMessageData>,
    diffs: Vec<VectorDiff<Arc<TimelineItem>>>,
    typing_users: Vec<String>,
    permissions: RoomMessagePermissions,
    own_user_id: &UserId,
) -> Vec<ChatMessagesDiffResponse> {
    let mut message_diffs = Vec::new();
    let mut should_rebuild_for_poll_update = false;

    for diff in diffs {
        match diff {
            VectorDiff::Append { values } => {
                let index = messages.len() as u32;
                let appended = values
                    .iter()
                    .filter_map(|item| {
                        should_rebuild_for_poll_update |= timeline_item_is_poll_related(item);
                        timeline_item_to_chat_message(
                            item,
                            permissions,
                            own_user_id,
                            &HashMap::new(),
                        )
                    })
                    .collect::<Vec<_>>();
                items.extend(values);
                if !appended.is_empty() {
                    messages.extend(appended.iter().cloned());
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Append,
                        index,
                        0,
                        appended,
                        &typing_users,
                    ));
                }
            }
            VectorDiff::Clear => {
                if !items.is_empty() {
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Clear,
                        0,
                        0,
                        Vec::new(),
                        &typing_users,
                    ));
                }
                items.clear();
                messages.clear();
            }
            VectorDiff::PushFront { value } => {
                should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                let message = timeline_item_to_chat_message(
                    &value,
                    permissions,
                    own_user_id,
                    &HashMap::new(),
                );
                items.insert(0, value);
                if let Some(message) = message {
                    messages.insert(0, message.clone());
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Prepend,
                        0,
                        0,
                        vec![message],
                        &typing_users,
                    ));
                }
            }
            VectorDiff::PushBack { value } => {
                let index = messages.len() as u32;
                should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                let message = timeline_item_to_chat_message(
                    &value,
                    permissions,
                    own_user_id,
                    &HashMap::new(),
                );
                items.push(value);
                if let Some(message) = message {
                    messages.push(message.clone());
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Append,
                        index,
                        0,
                        vec![message],
                        &typing_users,
                    ));
                }
            }
            VectorDiff::PopFront => {
                if !items.is_empty() {
                    if timeline_item_is_visible_message(&items[0]) {
                        messages.remove(0);
                        message_diffs.push(chat_messages_diff(
                            room_id,
                            ChatMessagesDiffKind::Remove,
                            0,
                            1,
                            Vec::new(),
                            &typing_users,
                        ));
                    }
                    items.remove(0);
                }
            }
            VectorDiff::PopBack => {
                if let Some(last_item) = items.last()
                    && timeline_item_is_visible_message(last_item)
                {
                    let index = messages.len().saturating_sub(1) as u32;
                    messages.pop();
                    message_diffs.push(chat_messages_diff(
                        room_id,
                        ChatMessagesDiffKind::Remove,
                        index,
                        1,
                        Vec::new(),
                        &typing_users,
                    ));
                }
                items.pop();
            }
            VectorDiff::Insert { index, value } => {
                if index <= items.len() {
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                    let message = timeline_item_to_chat_message(
                        &value,
                        permissions,
                        own_user_id,
                        &HashMap::new(),
                    );
                    items.insert(index, value);
                    if let Some(message) = message {
                        messages.insert(message_index, message.clone());
                        message_diffs.push(chat_messages_diff(
                            room_id,
                            ChatMessagesDiffKind::Insert,
                            message_index as u32,
                            0,
                            vec![message],
                            &typing_users,
                        ));
                    }
                }
            }
            VectorDiff::Set { index, value } => {
                if index < items.len() {
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&items[index]);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                    let previous_message = timeline_item_to_chat_message(
                        &items[index],
                        permissions,
                        own_user_id,
                        &HashMap::new(),
                    );
                    let next_message = timeline_item_to_chat_message(
                        &value,
                        permissions,
                        own_user_id,
                        &HashMap::new(),
                    );
                    items[index] = value;
                    match (previous_message, next_message) {
                        (Some(previous), Some(next)) if previous != next => {
                            messages[message_index] = next.clone();
                            message_diffs.push(chat_messages_diff(
                                room_id,
                                ChatMessagesDiffKind::Set,
                                message_index as u32,
                                1,
                                vec![next],
                                &typing_users,
                            ));
                        }
                        (Some(_), None) => {
                            messages.remove(message_index);
                            message_diffs.push(chat_messages_diff(
                                room_id,
                                ChatMessagesDiffKind::Remove,
                                message_index as u32,
                                1,
                                Vec::new(),
                                &typing_users,
                            ));
                        }
                        (None, Some(next)) => {
                            messages.insert(message_index, next.clone());
                            message_diffs.push(chat_messages_diff(
                                room_id,
                                ChatMessagesDiffKind::Insert,
                                message_index as u32,
                                0,
                                vec![next],
                                &typing_users,
                            ));
                        }
                        _ => {}
                    }
                }
            }
            VectorDiff::Remove { index } => {
                if index < items.len() {
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&items[index]);
                    if timeline_item_is_visible_message(&items[index]) {
                        messages.remove(message_index);
                        message_diffs.push(chat_messages_diff(
                            room_id,
                            ChatMessagesDiffKind::Remove,
                            message_index as u32,
                            1,
                            Vec::new(),
                            &typing_users,
                        ));
                    }
                    items.remove(index);
                }
            }
            VectorDiff::Truncate { length } => {
                if length < items.len() {
                    let new_message_length = visible_message_count_before(items, length);
                    if new_message_length < messages.len() {
                        messages.truncate(new_message_length);
                        message_diffs.push(chat_messages_diff(
                            room_id,
                            ChatMessagesDiffKind::Truncate,
                            0,
                            new_message_length as u32,
                            Vec::new(),
                            &typing_users,
                        ));
                    }
                    items.truncate(length);
                }
            }
            VectorDiff::Reset { values } => {
                *items = values.into_iter().collect();
                *messages = timeline_items_to_chat_messages(items, permissions, own_user_id);
                message_diffs.push(chat_messages_diff(
                    room_id,
                    ChatMessagesDiffKind::Reset,
                    0,
                    0,
                    messages.clone(),
                    &typing_users,
                ));
            }
        }
    }

    if should_rebuild_for_poll_update {
        let rebuilt_messages = timeline_items_to_chat_messages(items, permissions, own_user_id);
        if rebuilt_messages != *messages {
            *messages = rebuilt_messages.clone();
            return vec![chat_messages_diff(
                room_id,
                ChatMessagesDiffKind::Reset,
                0,
                0,
                rebuilt_messages,
                &typing_users,
            )];
        }
    }

    message_diffs
}

fn timeline_items_to_chat_messages(
    items: &[Arc<TimelineItem>],
    permissions: RoomMessagePermissions,
    own_user_id: &UserId,
) -> Vec<ChatMessageData> {
    let poll_results = poll_results_from_timeline_items(items);
    items
        .iter()
        .filter_map(|item| {
            timeline_item_to_chat_message(item, permissions, own_user_id, &poll_results)
        })
        .collect()
}

fn visible_message_count(items: &[Arc<TimelineItem>]) -> usize {
    items
        .iter()
        .filter(|item| timeline_item_is_visible_message(item))
        .count()
}

fn visible_message_count_before(items: &[Arc<TimelineItem>], index: usize) -> usize {
    visible_message_count(&items[..index.min(items.len())])
}

fn chat_messages_diff(
    room_id: &str,
    kind: ChatMessagesDiffKind,
    index: u32,
    length: u32,
    messages: Vec<ChatMessageData>,
    typing_users: &[String],
) -> ChatMessagesDiffResponse {
    ChatMessagesDiffResponse {
        room_id: room_id.to_owned(),
        kind,
        index,
        length,
        messages,
        typing_users: typing_users.to_vec(),
    }
}

fn timeline_items_to_unable_to_decrypt_session_ids(items: &[Arc<TimelineItem>]) -> Vec<String> {
    items
        .iter()
        .filter_map(|item| {
            let event = item.as_event()?;
            if !event.content().is_unable_to_decrypt() {
                return None;
            }
            event_original_json_session_id(event)
        })
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect()
}

fn event_original_json_session_id(
    event: &matrix_sdk_ui::timeline::EventTimelineItem,
) -> Option<String> {
    let raw_json = event.original_json()?.json().get();
    let raw_event: serde_json::Value = serde_json::from_str(raw_json).ok()?;
    raw_event
        .get("content")?
        .get("session_id")?
        .as_str()
        .map(str::to_owned)
}

fn spawn_active_timeline_decryption_retry() {
    spawn(async {
        retry_active_timeline_decryption().await;
        push_room_list_update().await;
    });
}

async fn retry_active_timeline_decryption() {
    if IS_RETRYING_TIMELINE_DECRYPTION.swap(true, Ordering::AcqRel) {
        return;
    }

    let timelines = {
        let timelines = ROOM_TIMELINES.read().await;
        timelines
            .values()
            .filter_map(|entry| match entry {
                RoomTimelineEntry::Ready(timeline) => Some(timeline.clone()),
                RoomTimelineEntry::Creating(_) => None,
            })
            .collect::<Vec<_>>()
    };

    for room_timeline in timelines {
        let session_ids = room_timeline
            .unable_to_decrypt_session_ids
            .read()
            .await
            .clone();
        if session_ids.is_empty() {
            continue;
        }
        let room = room_timeline.timeline.room();
        let room_id = room.room_id();
        let backups = room.client().encryption().backups();
        for session_id in &session_ids {
            let _ = backups.download_room_key(room_id, session_id).await;
        }
        room_timeline.timeline.retry_decryption(session_ids).await;
    }

    IS_RETRYING_TIMELINE_DECRYPTION.store(false, Ordering::Release);
}

async fn room_message_permissions(room: &Room) -> RoomMessagePermissions {
    match room.power_levels().await {
        Ok(power_levels) => {
            let own_user_id = room.own_user_id();
            RoomMessagePermissions {
                can_redact_own: power_levels.user_can_redact_own_event(own_user_id),
                can_redact_others: power_levels.user_can_redact_event_of_other(own_user_id),
                can_send_room_message: power_levels
                    .user_can_send_message(own_user_id, MessageLikeEventType::RoomMessage),
            }
        }
        Err(_) => RoomMessagePermissions {
            can_redact_own: true,
            can_redact_others: false,
            can_send_room_message: true,
        },
    }
}

fn timeline_item_is_visible_message(item: &TimelineItem) -> bool {
    let Some(event) = item.as_event() else {
        return false;
    };
    let content = event.content();
    if content
        .as_message()
        .is_some_and(timeline_message_is_visible)
        || content.is_poll()
        || content.is_unable_to_decrypt()
        || poll_preview_from_event(event).is_some()
    {
        return true;
    }

    let sender_id = event.sender().to_string();
    timeline_item_to_system_message(content, &sender_id).is_some()
}

fn timeline_message_is_visible(message: &Message) -> bool {
    !matches!(message.msgtype(), MessageType::VerificationRequest(_))
}

fn timeline_item_is_poll_related(item: &TimelineItem) -> bool {
    let Some(event) = item.as_event() else {
        return false;
    };
    event.content().is_poll()
        || poll_preview_from_event(event).is_some()
        || poll_response_from_event(event).is_some()
        || poll_end_from_event(event)
}

fn timeline_item_to_chat_message(
    item: &TimelineItem,
    permissions: RoomMessagePermissions,
    own_user_id: &UserId,
    poll_results: &HashMap<String, PollResultData>,
) -> Option<ChatMessageData> {
    let event = item.as_event()?;
    let content = event.content();
    let sender_id = event.sender().to_string();
    let (sender_name, sender_avatar_url) = match event.sender_profile() {
        TimelineDetails::Ready(profile) => (
            profile
                .display_name
                .clone()
                .unwrap_or_else(|| sender_id.clone()),
            profile.avatar_url.as_ref().map(ToString::to_string),
        ),
        _ => (sender_id.clone(), None),
    };
    let poll_state = content.as_poll();
    let poll_preview = poll_preview_from_event(event);
    let (body, formatted_body, image_preview, audio_preview, file_preview, is_edited) =
        if let Some(message) = content.as_message() {
            if !timeline_message_is_visible(message) {
                return None;
            }
            message_body_and_media_previews(message)
        } else if let Some(poll_state) = poll_state {
            (
                poll_state.results().question,
                None,
                None,
                None,
                None,
                poll_state.is_edit(),
            )
        } else if let Some(poll_preview) = poll_preview.as_ref() {
            (poll_preview.question.clone(), None, None, None, None, false)
        } else if content.is_unable_to_decrypt() {
            (
                "Unable to decrypt message".to_string(),
                None,
                None,
                None,
                None,
                false,
            )
        } else if let Some(system_message) = timeline_item_to_system_message(content, &sender_name)
        {
            (system_message, None, None, None, None, false)
        } else {
            return None;
        };

    let id = event
        .event_id()
        .map(ToString::to_string)
        .or_else(|| event.transaction_id().map(ToString::to_string))
        .unwrap_or_else(|| item.unique_id().0.clone());

    let event_id = event.event_id().map(ToString::to_string);
    let reactions = content
        .reactions()
        .map(|reactions| {
            reactions
                .iter()
                .filter(|(_, by_sender)| !by_sender.is_empty())
                .map(|(key, by_sender)| ChatMessageReactionData {
                    key: key.clone(),
                    count: by_sender.len() as u32,
                    is_me: by_sender.contains_key(own_user_id),
                })
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let is_system = !content.is_message() && !content.is_poll() && !content.is_unable_to_decrypt();
    let can_delete = event_id.is_some()
        && !is_system
        && !content.is_redacted()
        && if event.is_own() {
            permissions.can_redact_own
        } else {
            permissions.can_redact_others
        };
    let is_supported_edit_type = content.as_message().is_some_and(|message| {
        matches!(
            message.msgtype(),
            MessageType::Text(_) | MessageType::Emote(_) | MessageType::Image(_)
        )
    });
    let can_edit = event_id.is_some()
        && !is_system
        && !content.is_redacted()
        && permissions.can_send_room_message
        && is_supported_edit_type
        && event.is_editable();
    let reply_to_event_id = reply_to_event_id(event);
    let poll = poll_state
        .map(|poll_state| chat_poll_data_from_state(poll_state, own_user_id))
        .or_else(|| {
            poll_preview.and_then(|poll_preview| {
                event_id.as_deref().map(|event_id| {
                    chat_poll_data(event_id, poll_preview, poll_results, own_user_id)
                })
            })
        });

    Some(ChatMessageData {
        id,
        event_id,
        is_system,
        sender_id,
        sender_name,
        sender_avatar_url,
        body,
        formatted_body,
        image_source: image_preview.as_ref().map(|image| image.source.clone()),
        image_thumbnail_source: image_preview
            .as_ref()
            .and_then(|image| image.thumbnail_source.clone()),
        image_width: image_preview.as_ref().and_then(|image| image.width),
        image_height: image_preview.and_then(|image| image.height),
        audio_source: audio_preview.as_ref().map(|audio| audio.source.clone()),
        audio_mime_type: audio_preview
            .as_ref()
            .and_then(|audio| audio.mime_type.clone()),
        audio_duration_millis: audio_preview
            .as_ref()
            .and_then(|audio| audio.duration_millis),
        audio_size: audio_preview.as_ref().and_then(|audio| audio.size),
        audio_waveform: audio_preview
            .as_ref()
            .map(|audio| audio.waveform.clone())
            .unwrap_or_default(),
        is_voice_message: audio_preview
            .as_ref()
            .is_some_and(|audio| audio.is_voice_message),
        file_source: file_preview.as_ref().map(|file| file.source.clone()),
        file_name: file_preview.as_ref().map(|file| file.name.clone()),
        file_mime_type: file_preview
            .as_ref()
            .and_then(|file| file.mime_type.clone()),
        file_size: file_preview.as_ref().and_then(|file| file.size),
        poll,
        timestamp_millis: event.timestamp().get().into(),
        is_me: event.is_own(),
        can_delete,
        can_edit,
        is_edited,
        reactions,
        reply_to_event_id,
    })
}

fn chat_poll_data_from_state(
    poll_state: &matrix_sdk_ui::timeline::PollState,
    own_user_id: &UserId,
) -> ChatPollData {
    let result = poll_state.results();
    let own_user_id = own_user_id.as_str();
    let answers = result
        .answers
        .into_iter()
        .map(|answer| {
            let voters = result.votes.get(&answer.id).cloned().unwrap_or_default();
            ChatPollAnswerData {
                id: answer.id,
                text: answer.text,
                vote_count: voters.len() as u32,
                is_selected: voters.iter().any(|user_id| user_id == own_user_id),
            }
        })
        .collect::<Vec<_>>();
    let total_votes = result
        .votes
        .values()
        .flat_map(|voters| voters.iter())
        .collect::<BTreeSet<_>>()
        .len() as u32;

    let is_closed = result.end_time.is_some();
    let results_visible = is_closed || matches!(result.kind, PollKind::Disclosed);

    ChatPollData {
        question: result.question,
        answers,
        total_votes,
        max_selections: u32::try_from(result.max_selections).unwrap_or(1),
        results_visible,
        is_closed,
    }
}

fn poll_results_from_timeline_items(
    items: &[Arc<TimelineItem>],
) -> HashMap<String, PollResultData> {
    let mut selections_by_poll_and_sender: HashMap<String, HashMap<String, Vec<String>>> =
        HashMap::new();

    for item in items {
        let Some(event) = item.as_event() else {
            continue;
        };
        let Some((poll_event_id, selections)) = poll_response_from_event(event) else {
            continue;
        };
        if selections.is_empty() {
            continue;
        }
        selections_by_poll_and_sender
            .entry(poll_event_id)
            .or_default()
            .insert(event.sender().to_string(), selections);
    }

    selections_by_poll_and_sender
        .into_iter()
        .map(|(poll_event_id, selections_by_sender)| {
            let mut counts_by_answer_id = HashMap::new();
            for selections in selections_by_sender.values() {
                for answer_id in selections {
                    *counts_by_answer_id.entry(answer_id.clone()).or_insert(0) += 1;
                }
            }
            (
                poll_event_id,
                PollResultData {
                    counts_by_answer_id,
                    selections_by_sender,
                },
            )
        })
        .collect()
}

fn chat_poll_data(
    event_id: &str,
    poll: PollPreviewData,
    poll_results: &HashMap<String, PollResultData>,
    own_user_id: &UserId,
) -> ChatPollData {
    let empty_results = PollResultData::default();
    let results = poll_results.get(event_id).unwrap_or(&empty_results);
    let own_selections = results
        .selections_by_sender
        .get(own_user_id.as_str())
        .cloned()
        .unwrap_or_default();
    let answers = poll
        .answers
        .into_iter()
        .map(|answer| ChatPollAnswerData {
            vote_count: *results.counts_by_answer_id.get(&answer.id).unwrap_or(&0),
            is_selected: own_selections
                .iter()
                .any(|selection| selection == &answer.id),
            id: answer.id,
            text: answer.text,
        })
        .collect::<Vec<_>>();
    let total_votes = results.selections_by_sender.len() as u32;

    ChatPollData {
        question: poll.question,
        answers,
        total_votes,
        max_selections: poll.max_selections,
        results_visible: true,
        is_closed: false,
    }
}

fn poll_preview_from_event(
    event: &matrix_sdk_ui::timeline::EventTimelineItem,
) -> Option<PollPreviewData> {
    let raw_json = event.original_json()?.json().get();
    let json: serde_json::Value = serde_json::from_str(raw_json).ok()?;
    let event_type = json.get("type")?.as_str()?;
    if event_type != "m.poll.start" && event_type != "org.matrix.msc3381.poll.start" {
        return None;
    }

    let content = json.get("content")?;
    let poll = content
        .get("m.poll")
        .or_else(|| content.get("poll"))
        .or_else(|| content.get("org.matrix.msc3381.poll.start"))?;
    let question = poll
        .get("question")
        .and_then(text_block_plain_text)
        .or_else(|| content.get("m.text").and_then(text_block_plain_text))
        .or_else(|| {
            content
                .get("body")
                .and_then(|value| value.as_str())
                .map(str::to_owned)
        })
        .unwrap_or_else(|| "Poll".to_string());
    let answers = poll
        .get("answers")?
        .as_array()?
        .iter()
        .filter_map(|answer| {
            let id = answer.get("id")?.as_str()?.to_string();
            let text = answer.get("text").and_then(text_block_plain_text)?;
            Some(PollAnswerPreviewData { id, text })
        })
        .collect::<Vec<_>>();
    if answers.is_empty() {
        return None;
    }
    let max_selections = poll
        .get("max_selections")
        .and_then(|value| value.as_u64())
        .and_then(|value| u32::try_from(value).ok())
        .unwrap_or(1)
        .max(1);

    Some(PollPreviewData {
        question,
        answers,
        max_selections,
    })
}

fn poll_end_from_event(event: &matrix_sdk_ui::timeline::EventTimelineItem) -> bool {
    let Some(raw_json) = event.original_json().map(|json| json.json().get()) else {
        return false;
    };
    let Ok(json) = serde_json::from_str::<serde_json::Value>(raw_json) else {
        return false;
    };
    matches!(
        json.get("type").and_then(|value| value.as_str()),
        Some("m.poll.end" | "org.matrix.msc3381.poll.end")
    )
}

fn poll_response_from_event(
    event: &matrix_sdk_ui::timeline::EventTimelineItem,
) -> Option<(String, Vec<String>)> {
    let raw_json = event.original_json()?.json().get();
    let json: serde_json::Value = serde_json::from_str(raw_json).ok()?;
    let event_type = json.get("type")?.as_str()?;
    if event_type != "m.poll.response" && event_type != "org.matrix.msc3381.poll.response" {
        return None;
    }

    let content = json.get("content")?;
    let poll_event_id = content
        .get("m.relates_to")?
        .get("event_id")?
        .as_str()?
        .to_string();
    let selections_value = content
        .get("m.selections")
        .or_else(|| content.get("selections"))
        .or_else(|| {
            content
                .get("org.matrix.msc3381.poll.response")
                .and_then(|response| response.get("answers"))
        })
        .or_else(|| {
            content
                .get("org.matrix.msc3381.poll.response")
                .and_then(|response| response.get("selections"))
        })?;
    let selections = selections_value
        .as_array()?
        .iter()
        .filter_map(|value| value.as_str().map(str::to_owned))
        .collect::<Vec<_>>();

    Some((poll_event_id, selections))
}

fn text_block_plain_text(value: &serde_json::Value) -> Option<String> {
    if let Some(text) = value.as_str() {
        return Some(text.to_string());
    }

    let representations = value.as_array()?;
    representations.iter().find_map(|representation| {
        let mimetype = representation
            .get("mimetype")
            .and_then(|value| value.as_str())
            .unwrap_or("text/plain");
        if mimetype != "text/plain" {
            return None;
        }
        representation
            .get("body")
            .and_then(|value| value.as_str())
            .map(str::to_owned)
    })
}

fn reply_to_event_id(event: &matrix_sdk_ui::timeline::EventTimelineItem) -> Option<String> {
    let raw_json_str = event.original_json()?.json().get();
    let json: serde_json::Value = serde_json::from_str(raw_json_str).ok()?;
    json.get("content")?
        .get("m.relates_to")?
        .get("m.in_reply_to")?
        .get("event_id")?
        .as_str()
        .map(String::from)
}

fn message_body_and_media_previews(
    message: &Message,
) -> (
    String,
    Option<String>,
    Option<MessageImagePreviewData>,
    Option<MessageAudioPreviewData>,
    Option<MessageFilePreviewData>,
    bool,
) {
    match message.msgtype() {
        MessageType::Image(image) => {
            let body = image.caption().unwrap_or("").to_owned();
            let formatted_body = image.formatted_caption().and_then(html_formatted_body);
            (
                body,
                formatted_body,
                image_preview_data(image),
                None,
                None,
                message.is_edited(),
            )
        }
        MessageType::Audio(audio) => {
            let body = audio.caption().unwrap_or("").to_owned();
            let formatted_body = audio.formatted_caption().and_then(html_formatted_body);
            (
                body,
                formatted_body,
                None,
                audio_preview_data(audio),
                None,
                message.is_edited(),
            )
        }
        MessageType::File(file) => (
            file.caption().unwrap_or("").to_owned(),
            file.formatted_caption().and_then(html_formatted_body),
            None,
            None,
            file_preview_data(file),
            message.is_edited(),
        ),
        MessageType::Text(text) => (
            text.body.clone(),
            text.formatted.as_ref().and_then(html_formatted_body),
            None,
            None,
            None,
            message.is_edited(),
        ),
        MessageType::Notice(notice) => (
            notice.body.clone(),
            notice.formatted.as_ref().and_then(html_formatted_body),
            None,
            None,
            None,
            message.is_edited(),
        ),
        MessageType::Emote(emote) => (
            emote.body.clone(),
            emote.formatted.as_ref().and_then(html_formatted_body),
            None,
            None,
            None,
            message.is_edited(),
        ),
        _ => (
            message.body().to_owned(),
            None,
            None,
            None,
            None,
            message.is_edited(),
        ),
    }
}

fn html_formatted_body(formatted: &FormattedBody) -> Option<String> {
    if formatted.format.as_str() == "org.matrix.custom.html" {
        Some(formatted.body.clone())
    } else {
        None
    }
}

fn image_preview_data(
    image: &matrix_sdk::ruma::events::room::message::ImageMessageEventContent,
) -> Option<MessageImagePreviewData> {
    let info = image.info.as_deref();
    let source = serde_json::to_string(&image.source).ok()?;
    let thumbnail_source = info
        .and_then(|info| info.thumbnail_source.as_ref())
        .and_then(|source| serde_json::to_string(source).ok());
    let width = info
        .and_then(|info| info.width)
        .and_then(|width| u32::try_from(width).ok());
    let height = info
        .and_then(|info| info.height)
        .and_then(|height| u32::try_from(height).ok());

    Some(MessageImagePreviewData {
        source,
        thumbnail_source,
        width,
        height,
    })
}

fn audio_preview_data(
    audio: &matrix_sdk::ruma::events::room::message::AudioMessageEventContent,
) -> Option<MessageAudioPreviewData> {
    let info = audio.info.as_deref();
    let source = serde_json::to_string(&audio.source).ok()?;
    let info_duration_millis = info
        .and_then(|info| info.duration)
        .and_then(duration_millis_u32);
    let duration_millis = audio
        .audio
        .as_ref()
        .and_then(|details| duration_millis_u32(details.duration))
        .or(info_duration_millis);
    let size = info.and_then(|info| info.size).map(u64::from);
    let waveform = audio
        .audio
        .as_ref()
        .map(|details| {
            details
                .waveform
                .iter()
                .map(|amplitude| u32::try_from(amplitude.get()).unwrap_or(0))
                .collect()
        })
        .unwrap_or_default();

    Some(MessageAudioPreviewData {
        source,
        mime_type: info.and_then(|info| info.mimetype.clone()),
        duration_millis,
        size,
        waveform,
        is_voice_message: audio.voice.is_some(),
    })
}

fn file_preview_data(
    file: &matrix_sdk::ruma::events::room::message::FileMessageEventContent,
) -> Option<MessageFilePreviewData> {
    let info = file.info.as_deref();
    Some(MessageFilePreviewData {
        source: serde_json::to_string(&file.source).ok()?,
        name: file.filename().to_owned(),
        mime_type: info.and_then(|info| info.mimetype.clone()),
        size: info.and_then(|info| info.size).map(u64::from),
    })
}

fn duration_millis_u32(duration: Duration) -> Option<u32> {
    u32::try_from(duration.as_millis()).ok()
}

fn timeline_item_to_system_message(
    content: &matrix_sdk_ui::timeline::TimelineItemContent,
    sender_name: &str,
) -> Option<String> {
    use matrix_sdk_ui::timeline::{MembershipChange, TimelineItemContent};

    match content {
        TimelineItemContent::MembershipChange(change) => {
            let member_name = change
                .display_name()
                .unwrap_or_else(|| change.user_id().to_string());
            let text = match change.change() {
                Some(MembershipChange::Joined) => format!("{member_name} joined the room"),
                Some(MembershipChange::Invited) => format!("{member_name} was invited"),
                Some(MembershipChange::Left) => format!("{member_name} left the room"),
                Some(MembershipChange::InvitationAccepted) => {
                    format!("{member_name} accepted the invitation")
                }
                Some(MembershipChange::InvitationRejected) => {
                    format!("{member_name} declined the invitation")
                }
                Some(MembershipChange::InvitationRevoked) => {
                    format!("{member_name}'s invitation was revoked")
                }
                Some(MembershipChange::Kicked) => format!("{member_name} was kicked"),
                Some(MembershipChange::Banned) => format!("{member_name} was banned"),
                Some(MembershipChange::Unbanned) => format!("{member_name} was unbanned"),
                Some(MembershipChange::KickedAndBanned) => {
                    format!("{member_name} was kicked and banned")
                }
                Some(MembershipChange::Knocked) => {
                    format!("{member_name} requested to join the room")
                }
                Some(MembershipChange::KnockAccepted) => {
                    format!("{member_name}'s join request was accepted")
                }
                Some(MembershipChange::KnockRetracted) => {
                    format!("{member_name} withdrew the join request")
                }
                Some(MembershipChange::KnockDenied) => {
                    format!("{member_name}'s join request was denied")
                }
                _ => return None,
            };
            Some(text)
        }
        TimelineItemContent::ProfileChange(change) => {
            change.displayname_change().and_then(|delta| {
                delta.new.as_ref().map(|new_name| {
                    let previous_name = delta.old.as_deref().unwrap_or(sender_name);
                    format!("{previous_name} changed their display name to {new_name}")
                })
            })
        }
        _ => None,
    }
}

pub async fn get_room_messages(room_id: &str) -> Vec<ChatMessageData> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Vec::new();
    };
    room_timeline.messages.read().await.clone()
}

pub async fn search_room_messages(
    room_id: &str,
    query: &str,
    anchor_message_id: Option<&str>,
    limit: u32,
    search_backwards_limit: u32,
) -> Result<(Vec<ChatMessageData>, bool), String> {
    let Some(search_query) = MessageSearchQuery::new(query) else {
        return Ok((Vec::new(), true));
    };
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };

    let limit = limit.clamp(1, 50) as usize;
    let search_backwards_limit = search_backwards_limit.max(limit as u32).clamp(
        MESSAGE_SEARCH_MIN_BACKWARDS_LIMIT,
        MESSAGE_SEARCH_MAX_BACKWARDS_LIMIT,
    ) as usize;

    loop {
        let messages = room_timeline.messages.read().await.clone();
        let anchor_index = message_search_anchor_index(&messages, anchor_message_id);
        let searched_messages = messages.len().min(search_backwards_limit);
        let results = room_message_search_results(
            &messages,
            anchor_index,
            &search_query,
            limit,
            search_backwards_limit,
        );
        if room_timeline.reached_start.load(Ordering::Acquire)
            || searched_messages >= search_backwards_limit
        {
            let reached_search_boundary = results.len() < limit;
            return Ok((results, reached_search_boundary));
        }

        let remaining_search_messages = search_backwards_limit - searched_messages;
        let backfill_limit = remaining_search_messages
            .min(MESSAGE_SEARCH_BACKFILL_BATCH_SIZE as usize)
            .max(1) as u32;
        let reached_start = load_previous_room_messages(room_id, backfill_limit).await?;
        tokio::task::yield_now().await;
        if reached_start {
            let messages = room_timeline.messages.read().await.clone();
            let anchor_index = message_search_anchor_index(&messages, anchor_message_id);
            let results = room_message_search_results(
                &messages,
                anchor_index,
                &search_query,
                limit,
                search_backwards_limit,
            );
            let reached_search_boundary = results.len() < limit;
            return Ok((results, reached_search_boundary));
        }
    }
}

fn message_search_anchor_index(
    messages: &[ChatMessageData],
    anchor_message_id: Option<&str>,
) -> usize {
    anchor_message_id
        .and_then(|anchor| messages.iter().position(|message| message.id == anchor))
        .unwrap_or(messages.len())
}

fn room_message_search_results(
    messages: &[ChatMessageData],
    anchor_index: usize,
    query: &MessageSearchQuery,
    limit: usize,
    search_backwards_limit: usize,
) -> Vec<ChatMessageData> {
    let search_start_index = messages.len().saturating_sub(search_backwards_limit);
    if anchor_index <= search_start_index {
        return Vec::new();
    }

    messages[search_start_index..anchor_index]
        .iter()
        .rev()
        .filter(|message| message_is_searchable(message))
        .filter(|message| {
            query.matches(&message.body)
                || message
                    .file_name
                    .as_deref()
                    .is_some_and(|file_name| query.matches(file_name))
        })
        .take(limit)
        .cloned()
        .collect()
}

fn message_is_searchable(message: &ChatMessageData) -> bool {
    !message.is_system
        && (!message.body.trim().is_empty()
            || message
                .file_name
                .as_deref()
                .is_some_and(|file_name| !file_name.trim().is_empty()))
}

struct MessageSearchQuery {
    terms: Vec<String>,
}

impl MessageSearchQuery {
    fn new(query: &str) -> Option<Self> {
        let normalized = normalize_search_text(query);
        if normalized.is_empty() {
            return None;
        }

        let mut terms = search_terms(&normalized);
        if terms.is_empty() {
            terms.push(normalized);
        }

        Some(Self { terms })
    }

    fn matches(&self, text: &str) -> bool {
        let haystack = normalize_search_text(text);
        self.terms.iter().all(|term| haystack.contains(term))
    }
}

fn normalize_search_text(text: &str) -> String {
    text.trim().chars().flat_map(char::to_lowercase).collect()
}

fn search_terms(text: &str) -> Vec<String> {
    let mut terms = Vec::new();
    let mut current = String::new();

    for character in text.chars() {
        if is_search_token_character(character) {
            current.push(character);
            continue;
        }

        if !current.is_empty() {
            terms.push(std::mem::take(&mut current));
        }
    }

    if !current.is_empty() {
        terms.push(current);
    }

    terms
}

fn is_search_token_character(character: char) -> bool {
    character.is_alphanumeric() || is_cjk_character(character)
}

fn is_cjk_character(character: char) -> bool {
    let value = character as u32;
    matches!(
        value,
        0x1100..=0x11FF
            | 0x2E80..=0x2EFF
            | 0x2F00..=0x2FDF
            | 0x3040..=0x309F
            | 0x30A0..=0x30FF
            | 0x3130..=0x318F
            | 0x31F0..=0x31FF
            | 0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xAC00..=0xD7AF
            | 0xF900..=0xFAFF
            | 0x20000..=0x2FA1F
    )
}

pub async fn load_room_media_page(
    room_id: &str,
    anchor_message_id: Option<&str>,
    direction: RoomMediaPageDirection,
    limit: u32,
) -> Result<RoomMediaPage, String> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };
    let limit = limit.clamp(1, 100) as usize;

    match direction {
        RoomMediaPageDirection::Older => {
            for _ in 0..ROOM_MEDIA_PAGE_MAX_BACKFILL_BATCHES {
                let messages = room_timeline.messages.read().await.clone();
                let items = room_media_items_before_anchor(&messages, anchor_message_id, limit);
                if items.len() >= limit {
                    return Ok(RoomMediaPage {
                        items,
                        reached_boundary: false,
                    });
                }
                if room_timeline.reached_start.load(Ordering::Acquire) {
                    return Ok(RoomMediaPage {
                        items,
                        reached_boundary: true,
                    });
                }

                let reached_start =
                    load_previous_room_messages(room_id, ROOM_MEDIA_PAGE_BACKFILL_BATCH_SIZE)
                        .await?;
                tokio::task::yield_now().await;
                if reached_start {
                    let messages = room_timeline.messages.read().await.clone();
                    return Ok(RoomMediaPage {
                        items: room_media_items_before_anchor(&messages, anchor_message_id, limit),
                        reached_boundary: true,
                    });
                }
            }

            let messages = room_timeline.messages.read().await.clone();
            Ok(RoomMediaPage {
                items: room_media_items_before_anchor(&messages, anchor_message_id, limit),
                reached_boundary: false,
            })
        }
        RoomMediaPageDirection::Newer => {
            let messages = room_timeline.messages.read().await.clone();
            let items = room_media_items_after_anchor(&messages, anchor_message_id, limit);
            let reached_boundary = items.len() < limit;
            Ok(RoomMediaPage {
                items,
                reached_boundary,
            })
        }
    }
}

fn room_media_items_before_anchor(
    messages: &[ChatMessageData],
    anchor_message_id: Option<&str>,
    limit: usize,
) -> Vec<RoomMediaItemData> {
    let anchor_index = anchor_message_id
        .and_then(|anchor| messages.iter().position(|message| message.id == anchor))
        .unwrap_or(messages.len());
    let mut items = messages[..anchor_index]
        .iter()
        .rev()
        .filter_map(chat_message_to_room_media_item)
        .take(limit)
        .collect::<Vec<_>>();
    items.reverse();
    items
}

fn room_media_items_after_anchor(
    messages: &[ChatMessageData],
    anchor_message_id: Option<&str>,
    limit: usize,
) -> Vec<RoomMediaItemData> {
    let start_index = anchor_message_id
        .and_then(|anchor| messages.iter().position(|message| message.id == anchor))
        .map(|index| index + 1)
        .unwrap_or(0);
    messages[start_index..]
        .iter()
        .filter_map(chat_message_to_room_media_item)
        .take(limit)
        .collect()
}

fn chat_message_to_room_media_item(message: &ChatMessageData) -> Option<RoomMediaItemData> {
    Some(RoomMediaItemData {
        message_id: message.id.clone(),
        image_source: message.image_source.clone()?,
        image_thumbnail_source: message.image_thumbnail_source.clone(),
        image_width: message.image_width,
        image_height: message.image_height,
        timestamp_millis: message.timestamp_millis,
    })
}

pub async fn load_previous_room_messages(room_id: &str, limit: u32) -> Result<bool, String> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };

    if room_timeline.reached_start.load(Ordering::Acquire) {
        return Ok(true);
    }

    if room_timeline
        .is_paginating_backwards
        .swap(true, Ordering::AcqRel)
    {
        return Ok(room_timeline.reached_start.load(Ordering::Acquire));
    }

    let event_limit = limit.clamp(1, 100) as u16;
    let result = room_timeline.timeline.paginate_backwards(event_limit).await;
    room_timeline
        .is_paginating_backwards
        .store(false, Ordering::Release);

    match result {
        Ok(reached_start) => {
            if reached_start {
                room_timeline.reached_start.store(true, Ordering::Release);
            }
            Ok(reached_start)
        }
        Err(error) => Err(format!("Failed to load previous messages: {error}")),
    }
}

pub async fn send_room_message(
    room_id: &str,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
    reply_to_event_id: Option<String>,
) -> bool {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return false;
    };
    let content = build_message_content(&body, formatted_body, &mentions);
    if let Some(reply_to_event_id) = reply_to_event_id {
        let Ok(reply_to_event_id) = matrix_sdk::ruma::EventId::parse(reply_to_event_id) else {
            return false;
        };
        let content: RoomMessageEventContentWithoutRelation = content.into();
        return room_timeline
            .timeline
            .send_reply(content, reply_to_event_id)
            .await
            .is_ok();
    }
    room_timeline.timeline.send(content.into()).await.is_ok()
}

fn build_message_content(
    body: &str,
    formatted_body: Option<String>,
    mentions: &[String],
) -> RoomMessageEventContent {
    let mut content = match formatted_body {
        Some(html) => RoomMessageEventContent::text_html(body, html),
        None => RoomMessageEventContent::text_plain(body),
    };
    if !mentions.is_empty() {
        let user_ids = mentions
            .iter()
            .filter_map(|id| matrix_sdk::ruma::UserId::parse(id.as_str()).ok())
            .collect::<Vec<_>>();
        if !user_ids.is_empty() {
            content =
                content.add_mentions(matrix_sdk::ruma::events::Mentions::with_user_ids(user_ids));
        }
    }
    content
}

pub async fn send_room_image(
    room_id: &str,
    file_name: String,
    mime_type: String,
    bytes: Vec<u8>,
    width: u32,
    height: u32,
    reply_to_event_id: Option<String>,
) -> bool {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return false;
    };

    let parsed_mime_type = mime_type.parse().unwrap_or(mime::IMAGE_JPEG);
    let image_info = BaseImageInfo {
        width: positive_uint(width),
        height: positive_uint(height),
        size: UInt::new(bytes.len() as u64),
        blurhash: None,
        is_animated: None,
    };
    let Some(in_reply_to) = parse_optional_reply_to_event_id(reply_to_event_id) else {
        return false;
    };
    let config = AttachmentConfig {
        info: Some(AttachmentInfo::Image(image_info)),
        in_reply_to,
        ..Default::default()
    };
    let source = AttachmentSource::Data {
        bytes,
        filename: file_name,
    };

    room_timeline
        .timeline
        .send_attachment(source, parsed_mime_type, config)
        .await
        .is_ok()
}

pub async fn send_room_file(
    room_id: &str,
    file_name: String,
    mime_type: String,
    source_path: String,
    expected_file_size: u64,
    reply_to_event_id: Option<String>,
) -> Result<(), String> {
    let source_path = PathBuf::from(source_path);
    let metadata = std::fs::metadata(&source_path)
        .map_err(|error| format!("Could not access {file_name}: {error}"))?;
    if !metadata.is_file() {
        return Err("The selected attachment is not a file".to_string());
    }
    let file_size = metadata.len();
    if file_size == 0 {
        return Err("Cannot send an empty file".to_string());
    }
    if file_size != expected_file_size {
        return Err("The selected file changed before it could be sent".to_string());
    }

    let client = current_client().await?;
    if let Ok(max_upload_size) = client.load_or_fetch_max_upload_size().await
        && file_size > u64::from(max_upload_size)
    {
        return Err(format!(
            "File exceeds the homeserver upload limit ({})",
            format_file_size(u64::from(max_upload_size))
        ));
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is unavailable".to_string());
    };
    let parsed_mime_type = mime_type.parse().unwrap_or(mime::APPLICATION_OCTET_STREAM);
    let Some(in_reply_to) = parse_optional_reply_to_event_id(reply_to_event_id) else {
        return Err("Invalid reply event id".to_string());
    };
    let config = AttachmentConfig {
        info: Some(AttachmentInfo::File(BaseFileInfo {
            size: UInt::new(file_size),
        })),
        in_reply_to,
        ..Default::default()
    };

    room_timeline
        .timeline
        .send_attachment(
            AttachmentSource::File(source_path),
            parsed_mime_type,
            config,
        )
        .await
        .map(|_| ())
        .map_err(|error| format!("Failed to send file: {error}"))
}

fn format_file_size(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut value = bytes as f64;
    let mut unit = 0;
    while value >= 1024.0 && unit < UNITS.len() - 1 {
        value /= 1024.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{} {}", bytes, UNITS[unit])
    } else {
        format!("{value:.1} {}", UNITS[unit])
    }
}

pub async fn send_room_audio(
    room_id: &str,
    file_name: String,
    mime_type: String,
    bytes: Vec<u8>,
    duration_millis: u32,
    reply_to_event_id: Option<String>,
) -> bool {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return false;
    };

    let parsed_mime_type = mime_type.parse().unwrap_or(mime::APPLICATION_OCTET_STREAM);
    let audio_info = BaseAudioInfo {
        duration: Some(Duration::from_millis(duration_millis as u64)),
        size: UInt::new(bytes.len() as u64),
        waveform: None,
    };
    let Some(in_reply_to) = parse_optional_reply_to_event_id(reply_to_event_id) else {
        return false;
    };
    let config = AttachmentConfig {
        info: Some(AttachmentInfo::Voice(audio_info)),
        in_reply_to,
        ..Default::default()
    };
    let source = AttachmentSource::Data {
        bytes,
        filename: file_name,
    };

    room_timeline
        .timeline
        .send_attachment(source, parsed_mime_type, config)
        .await
        .is_ok()
}

fn parse_optional_reply_to_event_id(
    reply_to_event_id: Option<String>,
) -> Option<Option<matrix_sdk::ruma::OwnedEventId>> {
    match reply_to_event_id {
        Some(reply_to_event_id) => match matrix_sdk::ruma::EventId::parse(reply_to_event_id) {
            Ok(event_id) => Some(Some(event_id)),
            Err(_) => None,
        },
        None => Some(None),
    }
}

pub async fn edit_room_message(
    room_id: &str,
    event_id: &str,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
) -> Result<(), String> {
    let body = body.trim();
    if body.is_empty() {
        return Err("Edited message cannot be empty".to_string());
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| format!("Invalid event id: {error}"))?;
    let item = room_timeline
        .timeline
        .item_by_event_id(&event_id)
        .await
        .ok_or_else(|| "Message is not available in the timeline".to_string())?;
    let item_id = item.identifier();
    let edited_content = edit_content_for_timeline_item(&item, body, formatted_body, &mentions);

    room_timeline
        .timeline
        .edit(&item_id, edited_content)
        .await
        .map_err(|error| format!("Failed to edit message: {error}"))
}

fn edit_content_for_timeline_item(
    item: &EventTimelineItem,
    body: &str,
    formatted_body: Option<String>,
    mentions: &[String],
) -> EditedContent {
    let is_image_message = item
        .content()
        .as_message()
        .is_some_and(|message| matches!(message.msgtype(), MessageType::Image(_)));

    if is_image_message {
        return EditedContent::MediaCaption {
            caption: Some(body.to_string()),
            formatted_caption: None,
            mentions: None,
        };
    }

    let mut content = match formatted_body {
        Some(html) => RoomMessageEventContentWithoutRelation::text_html(body, html),
        None => RoomMessageEventContentWithoutRelation::text_plain(body),
    };
    if !mentions.is_empty() {
        let user_ids = mentions
            .iter()
            .filter_map(|id| matrix_sdk::ruma::UserId::parse(id.as_str()).ok())
            .collect::<Vec<_>>();
        if !user_ids.is_empty() {
            content =
                content.add_mentions(matrix_sdk::ruma::events::Mentions::with_user_ids(user_ids));
        }
    }
    EditedContent::RoomMessage(content)
}

fn positive_uint(value: u32) -> Option<UInt> {
    if value == 0 {
        return None;
    }

    Some(UInt::from(value))
}

pub async fn delete_room_message(room_id: &str, event_id: &str) -> Result<(), String> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| format!("Invalid event id: {error}"))?;
    let item_id = room_timeline
        .timeline
        .item_by_event_id(&event_id)
        .await
        .map(|item| item.identifier())
        .unwrap_or_else(|| TimelineEventItemId::EventId(event_id));

    room_timeline
        .timeline
        .redact(&item_id, None)
        .await
        .map_err(|error| format!("Failed to delete message: {error}"))
}

pub async fn send_room_poll(
    room_id: &str,
    question: String,
    answers: Vec<String>,
    hide_results_until_closed: bool,
) -> Result<(), String> {
    let question = question.trim();
    if question.is_empty() {
        return Err("Poll question cannot be empty".to_string());
    }

    let answers = answers
        .into_iter()
        .map(|answer| answer.trim().to_string())
        .filter(|answer| !answer.is_empty())
        .take(20)
        .enumerate()
        .map(|(index, answer)| UnstablePollAnswer::new(format!("meteor-answer-{index}"), answer))
        .collect::<Vec<_>>();
    if answers.len() < 2 {
        return Err("A poll needs at least two answers".to_string());
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };
    let fallback = poll_fallback_text(question, &answers);
    let answers = UnstablePollAnswers::try_from(answers)
        .map_err(|_| "A poll can contain between 1 and 20 answers".to_string())?;
    let mut poll = UnstablePollStartContentBlock::new(question, answers);
    poll.kind = if hide_results_until_closed {
        PollKind::Undisclosed
    } else {
        PollKind::Disclosed
    };
    let content = NewUnstablePollStartEventContent::plain_text(fallback, poll);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::UnstablePollStart(
            content.into(),
        ))
        .await
        .map_err(|error| format!("Failed to send poll: {error}"))?;
    Ok(())
}

fn poll_fallback_text(question: &str, answers: &[UnstablePollAnswer]) -> String {
    let mut text = format!("Poll: {question}");
    for (index, answer) in answers.iter().enumerate() {
        text.push_str(&format!("\n{}. {}", index + 1, answer.text));
    }
    text
}

pub async fn end_room_poll(room_id: &str, poll_event_id: &str) -> Result<(), String> {
    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };
    let poll_event_id = matrix_sdk::ruma::EventId::parse(poll_event_id)
        .map_err(|error| format!("Invalid poll event id: {error}"))?;
    let content = UnstablePollEndEventContent::new("Poll ended", poll_event_id);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::UnstablePollEnd(content))
        .await
        .map_err(|error| format!("Failed to end poll: {error}"))?;
    Ok(())
}

pub async fn send_room_poll_vote(
    room_id: &str,
    poll_event_id: &str,
    answer_id: String,
) -> Result<(), String> {
    let answer_id = answer_id.trim();
    if answer_id.is_empty() {
        return Err("Poll answer cannot be empty".to_string());
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };
    let poll_event_id = matrix_sdk::ruma::EventId::parse(poll_event_id)
        .map_err(|error| format!("Invalid poll event id: {error}"))?;
    let content = UnstablePollResponseEventContent::new(vec![answer_id.to_string()], poll_event_id);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::UnstablePollResponse(content))
        .await
        .map_err(|error| format!("Failed to send poll vote: {error}"))?;
    Ok(())
}

pub async fn forward_room_message(
    source_room_id: &str,
    source_event_id: &str,
    target_room_id: &str,
) -> Result<(), String> {
    let source_event_id = matrix_sdk::ruma::EventId::parse(source_event_id)
        .map_err(|error| format!("Invalid source event id: {error}"))?;
    let Some(source_timeline) = ensure_room_timeline(source_room_id).await else {
        return Err("Source room timeline is not available".to_string());
    };
    let source_item = source_timeline
        .timeline
        .item_by_event_id(&source_event_id)
        .await
        .ok_or_else(|| "The message is no longer available".to_string())?;

    let Some(target_timeline) = ensure_room_timeline(target_room_id).await else {
        return Err("Destination room timeline is not available".to_string());
    };

    if let Some(message) = source_item.content().as_message() {
        let content = RoomMessageEventContent::new(message.msgtype().clone());
        target_timeline
            .timeline
            .send(content.into())
            .await
            .map_err(|error| format!("Failed to forward message: {error}"))?;
        return Ok(());
    }

    if let Some(poll) = source_item.content().as_poll() {
        let content: NewUnstablePollStartEventContent = poll.clone().into();
        target_timeline
            .timeline
            .send(AnyMessageLikeEventContent::UnstablePollStart(
                content.into(),
            ))
            .await
            .map_err(|error| format!("Failed to forward poll: {error}"))?;
        return Ok(());
    }

    Err("This message type cannot be forwarded".to_string())
}

pub async fn toggle_room_message_reaction(
    room_id: &str,
    event_id: &str,
    reaction_key: &str,
) -> Result<bool, String> {
    let reaction_key = reaction_key.trim();
    if reaction_key.is_empty() {
        return Err("Reaction cannot be empty".to_string());
    }

    let Some(room_timeline) = ensure_room_timeline(room_id).await else {
        return Err("Room timeline is not available".to_string());
    };

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| format!("Invalid event id: {error}"))?;
    let item_id = room_timeline
        .timeline
        .item_by_event_id(&event_id)
        .await
        .map(|item| item.identifier())
        .unwrap_or_else(|| TimelineEventItemId::EventId(event_id));

    room_timeline
        .timeline
        .toggle_reaction(&item_id, reaction_key)
        .await
        .map_err(|error| format!("Failed to update reaction: {error}"))
}

#[cfg(test)]
mod message_search_tests {
    use super::MessageSearchQuery;

    #[test]
    fn matches_chinese_substrings_without_spaces() {
        let Some(query) = MessageSearchQuery::new("天气") else {
            panic!("query should parse");
        };

        assert!(query.matches("今天上海天气不错"));
        assert!(!query.matches("今天上海下雨"));
    }

    #[test]
    fn matches_japanese_and_korean_text() {
        let Some(japanese_query) = MessageSearchQuery::new("検索") else {
            panic!("query should parse");
        };
        let Some(korean_query) = MessageSearchQuery::new("메시지") else {
            panic!("query should parse");
        };

        assert!(japanese_query.matches("ローカル検索を追加した"));
        assert!(korean_query.matches("메시지를 로컬에서 찾기"));
    }

    #[test]
    fn matches_all_terms_across_latin_and_cjk_text() {
        let Some(query) = MessageSearchQuery::new("matrix 加密") else {
            panic!("query should parse");
        };

        assert!(query.matches("Matrix 加密消息需要本地搜索"));
        assert!(!query.matches("Matrix message search"));
    }

    #[test]
    fn falls_back_to_raw_query_for_symbols() {
        let Some(query) = MessageSearchQuery::new("🔐") else {
            panic!("query should parse");
        };

        assert!(query.matches("E2EE 🔐 enabled"));
        assert!(!query.matches("E2EE enabled"));
    }
}
