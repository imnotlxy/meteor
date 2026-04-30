use std::sync::Arc;

use matrix_sdk::{
    Client, Room, authentication::matrix::MatrixSession, config::SyncSettings,
    deserialized_responses::TimelineEvent, latest_events::LatestEventValue, room::MessagesOptions,
    ruma::events::room::message::RoomMessageEventContent,
};
use once_cell::sync::Lazy;
use tokio::sync::RwLock;
use tokio_util::sync::CancellationToken;

use crate::signals::{
    LoginResponse, LogoutResponse, PresenceStateData, RoomListResponse, RoomMessageBriefData,
    RoomSummaryData, SessionRestoreResponse,
};
use rinf::RustSignal;

static CLIENT: Lazy<RwLock<Option<Arc<Client>>>> = Lazy::new(|| RwLock::new(None));
static SYNC_CANCEL_TOKEN: Lazy<RwLock<Option<CancellationToken>>> = Lazy::new(|| RwLock::new(None));

const APP_NAME: &str = "meteor";
const SESSION_FILE: &str = "meteor_session.json";

#[derive(serde::Serialize, serde::Deserialize)]
struct StoredSession {
    homeserver_url: String,
    session: MatrixSession,
}

fn app_data_dir() -> std::path::PathBuf {
    dirs::data_dir()
        .unwrap_or_else(|| std::path::PathBuf::from("."))
        .join(APP_NAME)
}

fn session_path() -> std::path::PathBuf {
    app_data_dir().join(SESSION_FILE)
}

fn data_path() -> std::path::PathBuf {
    app_data_dir().join("data")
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

    let client = match Client::builder()
        .homeserver_url(&stored.homeserver_url)
        .sqlite_store(data_path(), None)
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

    let client = match Client::builder()
        .homeserver_url(&homeserver_url)
        .sqlite_store(data_path(), None)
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

    remove_stored_session();

    LogoutResponse { success: logout_ok }
}

async fn start_sync(client: Arc<Client>) -> Result<(), String> {
    let cancel_guard = SYNC_CANCEL_TOKEN.read().await;
    if let Some(token) = cancel_guard.as_ref() {
        token.cancel();
    }
    drop(cancel_guard);

    let mut client_guard = CLIENT.write().await;
    *client_guard = Some(client.clone());
    drop(client_guard);

    let cancel = CancellationToken::new();
    let mut token_guard = SYNC_CANCEL_TOKEN.write().await;
    *token_guard = Some(cancel.clone());
    drop(token_guard);

    let _ = client.event_cache().subscribe();

    // Send initial room list before starting sync loop
    let rooms = build_room_list(&client).await;
    RoomListResponse { rooms }.send_signal_to_dart();

    tokio::spawn(async move {
        let mut next_batch: Option<String> = None;
        let mut backoff_secs = 1u64;
        loop {
            let mut settings = SyncSettings::default();
            if let Some(token) = &next_batch {
                settings = settings.token(token.clone());
            }
            tokio::select! {
                _ = cancel.cancelled() => break,
                result = client.sync_once(settings) => {
                    match result {
                        Ok(response) => {
                            next_batch = Some(response.next_batch);
                            backoff_secs = 1;
                            let rooms = build_room_list(&client).await;
                            RoomListResponse { rooms }.send_signal_to_dart();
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

    Ok(())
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

async fn build_room_summary(room: &Room) -> Option<RoomSummaryData> {
    let id = room.room_id().to_string();

    let name = room
        .cached_display_name()
        .map(|d| d.to_string())
        .or_else(|| room.name())
        .unwrap_or_else(|| id.clone());

    let avatar_url = room.avatar_url().map(|u| u.to_string());

    let is_encrypted = matches!(
        room.encryption_state(),
        matrix_sdk::EncryptionState::Encrypted
    );

    let is_pinned = room.is_favourite();

    let last_message = build_last_message(room).await;

    let unread_count = room.num_unread_notifications() as u32;
    let unread_mentions_count = room.num_unread_mentions() as u32;

    Some(RoomSummaryData {
        id,
        name,
        avatar_url,
        is_encrypted,
        is_pinned,
        last_message,
        unread_count,
        unread_mentions_count,
        presence_state: PresenceStateData::Unknown,
    })
}

async fn build_last_message(room: &Room) -> Option<RoomMessageBriefData> {
    let latest = room.latest_event();
    match latest {
        LatestEventValue::Remote(event) => extract_message(&event, room).await,
        LatestEventValue::RemoteInvite {
            inviter,
            timestamp,
            ..
        } => Some(RoomMessageBriefData {
            content: "Invited you to this room".to_string(),
            timestamp_millis: timestamp.get().into(),
            sender_name: inviter
                .map(|user_id| user_id.to_string())
                .unwrap_or_else(|| "System".to_string()),
        }),
        LatestEventValue::LocalIsSending(_)
        | LatestEventValue::LocalHasBeenSent { .. }
        | LatestEventValue::LocalCannotBeSent(_) => {
            // For local events, use the timestamp from the room helper
            let timestamp_millis = room
                .latest_event_timestamp()
                .map(|t| t.get().into())
                .unwrap_or(0);
            Some(RoomMessageBriefData {
                content: "Sending...".to_string(),
                timestamp_millis,
                sender_name: "You".to_string(),
            })
        }
        LatestEventValue::None => None,
    }
}

fn parse_message_content(event: &TimelineEvent) -> Option<(String, i64, String, Option<String>)> {
    let raw_json_str = event.raw().json().get();
    let json: serde_json::Value = serde_json::from_str(raw_json_str).ok()?;
    let content_value = json.get("content")?;
    let body = content_value
        .get("body")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let msgtype = content_value
        .get("msgtype")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let display_content = match msgtype {
        "m.text" => body,
        "m.image" => "Sent an image".to_string(),
        "m.video" => "Sent a video".to_string(),
        "m.audio" => "Sent an audio clip".to_string(),
        "m.file" => "Sent a file".to_string(),
        _ => "New message".to_string(),
    };
    let timestamp_millis = event.timestamp().map(|t| t.get().into()).unwrap_or(0);
    let sender_id = json
        .get("sender")
        .and_then(|v| v.as_str())
        .unwrap_or("Unknown")
        .to_string();
    let event_id = json
        .get("event_id")
        .and_then(|v| v.as_str())
        .map(String::from);
    Some((display_content, timestamp_millis, sender_id, event_id))
}

async fn get_sender_display_name(room: &Room, user_id: &str) -> Option<String> {
    let parsed_id = matrix_sdk::ruma::UserId::parse(user_id).ok()?;
    room.get_member(&parsed_id)
        .await
        .ok()
        .flatten()
        .and_then(|m| m.display_name().map(|d| d.to_owned()))
}

async fn extract_message(event: &TimelineEvent, room: &Room) -> Option<RoomMessageBriefData> {
    let (display_content, timestamp_millis, sender_id, _event_id) = parse_message_content(event)?;
    let sender_name = get_sender_display_name(room, &sender_id)
        .await
        .unwrap_or(sender_id);
    Some(RoomMessageBriefData {
        content: display_content,
        timestamp_millis,
        sender_name,
    })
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

pub async fn current_account_info() -> Option<crate::signals::AccountInfoResponse> {
    let client = {
        let guard = CLIENT.read().await;
        guard.as_ref().cloned()
    };
    let Some(client) = client else {
        return None;
    };
    let user_id = client.user_id()?.to_string();
    let display_name = client
        .account()
        .get_display_name()
        .await
        .ok()
        .flatten()
        .unwrap_or_else(|| user_id.clone());
    Some(crate::signals::AccountInfoResponse {
        matrix_id: user_id,
        display_name,
    })
}

pub async fn get_room_messages(room_id: &str) -> Vec<crate::signals::ChatMessageData> {
    let client = {
        let guard = CLIENT.read().await;
        guard.as_ref().cloned()
    };
    let Some(client) = client else {
        return Vec::new();
    };

    let room_id_parsed = match matrix_sdk::ruma::RoomId::parse(room_id) {
        Ok(id) => id,
        Err(_) => return Vec::new(),
    };

    let Some(room) = client.get_room(&room_id_parsed) else {
        return Vec::new();
    };

    let mut options = MessagesOptions::backward();
    options.limit = matrix_sdk::ruma::uint!(50);

    let messages_result = match room.messages(options).await {
        Ok(msgs) => msgs,
        Err(_) => return Vec::new(),
    };

    let current_user_id = client.user_id().map(|u| u.to_string());

    let mut result = Vec::new();
    for event in messages_result.chunk {
        if let Some(data) = timeline_event_to_chat_message(&event, &room, &current_user_id).await {
            result.push(data);
        }
    }

    result.reverse();
    result
}

pub async fn send_room_message(
    room_id: &str,
    body: String,
) -> Option<crate::signals::ChatMessageData> {
    let client = {
        let guard = CLIENT.read().await;
        guard.as_ref().cloned()
    };
    let Some(client) = client else {
        return None;
    };

    let room_id_parsed = match matrix_sdk::ruma::RoomId::parse(room_id) {
        Ok(id) => id,
        Err(_) => return None,
    };

    let Some(room) = client.get_room(&room_id_parsed) else {
        return None;
    };

    let content = RoomMessageEventContent::text_plain(&body);
    let current_user_id = client.user_id()?.to_string();
    let current_user_name = client
        .account()
        .get_display_name()
        .await
        .ok()
        .flatten()
        .unwrap_or_else(|| current_user_id.clone());

    match room.send(content).await {
        Ok(response) => {
            let event_id = response.response.event_id.to_string();
            let timestamp_millis = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis() as i64;
            Some(crate::signals::ChatMessageData {
                id: event_id,
                sender_id: current_user_id.clone(),
                sender_name: current_user_name,
                body,
                timestamp_millis,
                is_me: true,
            })
        }
        Err(_) => None,
    }
}

async fn timeline_event_to_chat_message(
    event: &TimelineEvent,
    room: &Room,
    current_user_id: &Option<String>,
) -> Option<crate::signals::ChatMessageData> {
    let (display_content, timestamp_millis, sender_id, event_id) = parse_message_content(event)?;
    let sender_name = get_sender_display_name(room, &sender_id)
        .await
        .unwrap_or(sender_id.clone());

    let is_me = current_user_id
        .as_ref()
        .map(|id| id == &sender_id)
        .unwrap_or(false);

    Some(crate::signals::ChatMessageData {
        id: event_id.unwrap_or_default(),
        sender_id,
        sender_name,
        body: display_content,
        timestamp_millis,
        is_me,
    })
}
