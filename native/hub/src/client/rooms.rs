//! Room summaries, membership, creation, and room-list refreshes.

use super::{
    session::current_client,
    timeline::{cached_last_message, ensure_room_timeline, remove_room_timeline},
};
use crate::signals::{
    ChatMessageData, PresenceStateData, RoomListResponse, RoomMemberData, RoomMemberMembershipData,
    RoomMemberRoleData, RoomMessageBriefData, RoomSummaryData, RoomSummaryUpdateResponse,
};
use matrix_sdk::{
    Client, Room, RoomMemberships, RoomState,
    deserialized_responses::TimelineEvent,
    latest_events::LatestEventValue,
    room::RoomMemberRole,
    ruma::{
        UserId,
        api::client::{
            receipt::create_receipt::v3::ReceiptType,
            room::{
                Visibility,
                create_room::v3::{Request as MatrixCreateRoomRequest, RoomPreset},
            },
        },
        events::{
            InitialStateEvent,
            room::{encryption::RoomEncryptionEventContent, member::MembershipState},
        },
    },
};
use once_cell::sync::Lazy;
use rinf::RustSignal;
use std::sync::Arc;
use tokio::{sync::Notify, time::Duration};
use tokio_util::sync::CancellationToken;

static ROOM_LIST_REFRESH: Lazy<Notify> = Lazy::new(Notify::new);
const ROOM_LIST_REFRESH_DEBOUNCE: Duration = Duration::from_millis(250);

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

pub(super) async fn push_room_list_update_for_client(client: &Client) {
    let rooms = build_room_list(client).await;
    RoomListResponse { rooms }.send_signal_to_dart();
}

pub async fn push_room_list_update() {
    let Ok(client) = current_client().await else {
        return;
    };
    push_room_list_update_for_client(&client).await;
}

/// Requests a coalesced full room list rebuild.
///
/// Bursts of sync responses collapse into a single debounced rebuild handled by
/// the worker spawned in `spawn_room_list_refresh_worker`, avoiding a full
/// O(rooms) rebuild and resend per `sync_once`.
pub(super) fn request_room_list_refresh() {
    ROOM_LIST_REFRESH.notify_one();
}

pub(super) fn spawn_room_list_refresh_worker(client: Arc<Client>, cancel: CancellationToken) {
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
pub(super) async fn push_room_summary_update(room_id: &str) {
    let Ok(client) = current_client().await else {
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
    let latest_message = cached_last_message(room_id).await?;
    Some(RoomMessageBriefData {
        content: room_preview_from_chat_message(&latest_message),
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
    let Ok(client) = current_client().await else {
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
