//! Room summaries, membership, creation, and room-list refreshes.

use super::{
    drafts::room_draft_preview,
    notification_modes::{effective_notification_mode, session_notification_settings},
    room_latest_message::build_last_message,
    room_profile::own_room_profile_permissions,
    session::current_client,
    spaces::{
        add_created_room_to_space, can_manage_children, push_space_list_update_for_client,
        space_parent_initial_state,
    },
    timeline::{TimelineTarget, cached_latest_event_id, remove_room_timeline, try_ensure_timeline},
    unread_marks::{forget_unread_mark_writes, write_unread_mark},
};
use crate::dto::{
    CreatedRoomData, RoomDetailsData, RoomMemberData, RoomMemberMembershipData, RoomMemberRoleData,
    RoomSummaryData,
};
use crate::error::{ErrorCode, HubError, HubResult};
use matrix_sdk::latest_events::LatestEventValue;
use matrix_sdk::{
    Client, Room, RoomMemberships, RoomState,
    deserialized_responses::MemberEvent,
    notification_settings::NotificationSettings,
    room::RoomMemberRole,
    ruma::{
        OwnedEventId, UserId,
        api::client::{
            receipt::create_receipt::v3::ReceiptType,
            room::{
                Visibility,
                create_room::v3::{Request as MatrixCreateRoomRequest, RoomPreset},
            },
        },
        events::{
            InitialStateEvent,
            receipt::{ReceiptThread, ReceiptType as ReceiptEventType},
            room::{
                encryption::RoomEncryptionEventContent,
                member::{MembershipState, RoomMemberEventContent},
            },
        },
    },
};
use once_cell::sync::Lazy;
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex},
};
use tokio::{
    sync::{Notify, RwLock, broadcast::error::RecvError},
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

static ROOM_LIST_REFRESH: Lazy<Notify> = Lazy::new(Notify::new);
const ROOM_LIST_REFRESH_DEBOUNCE: Duration = Duration::from_millis(250);
const UNBAN_SYNC_TIMEOUT: Duration = Duration::from_secs(10);

/// Latest event id per room for which a read receipt was sent locally.
///
/// The SDK's client-side unread counts only drop once our own receipt is
/// echoed back through sync. Until then the summary would still carry the
/// stale count, which the UI would surface as unread again (and notify) as soon
/// as the room is closed.
static LOCALLY_READ_EVENTS: Lazy<RwLock<HashMap<String, OwnedEventId>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

/// Rooms whose latest read receipt failed to send. They are retried as sync
/// responses arrive, so a room read while offline does not keep its unread
/// badge after the user has left it.
static FAILED_READ_RECEIPTS: Lazy<RwLock<HashSet<String>>> =
    Lazy::new(|| RwLock::new(HashSet::new()));
static LAST_READ_RECEIPT_RETRY: Mutex<Option<Instant>> = Mutex::new(None);
const READ_RECEIPT_RETRY_INTERVAL: Duration = Duration::from_secs(30);

async fn build_room_list(client: &Arc<Client>) -> Vec<RoomSummaryData> {
    let mut rooms = Vec::new();
    let latest_events = client.latest_events().await;
    let notification_settings = session_notification_settings(client).await;
    for room in client.rooms() {
        let _ = latest_events.listen_to_room(room.room_id()).await;
        if let Some(summary) = build_room_summary(&room, &notification_settings).await {
            rooms.push(summary);
        }
    }
    rooms
}

pub(super) async fn push_room_list_update_for_client(client: &Arc<Client>) {
    let rooms = build_room_list(client).await;
    crate::ffi::events::room_list(&rooms);
    push_space_list_update_for_client(client).await;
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
/// O(rooms) rebuild and resend per sync response.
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

    let notification_settings = session_notification_settings(&client).await;
    match build_room_summary(&room, &notification_settings).await {
        Some(room) => crate::ffi::events::room_summary(&room),
        None => request_room_list_refresh(),
    }
}

async fn direct_chat_member(room: &Room) -> Option<matrix_sdk::room::RoomMember> {
    let members = room.members_no_sync(RoomMemberships::ACTIVE).await.ok()?;
    members.into_iter().find(|member| !member.is_account_user())
}

async fn build_room_summary(
    room: &Room,
    notification_settings: &NotificationSettings,
) -> Option<RoomSummaryData> {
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
    let direct_member = if is_direct {
        direct_chat_member(room).await
    } else {
        None
    };
    let direct_member_avatar_url = direct_member
        .as_ref()
        .and_then(|member| member.avatar_url().map(|url| url.to_string()));
    let avatar_url = direct_member_avatar_url.or_else(|| room.avatar_url().map(|u| u.to_string()));
    let direct_user_id = direct_member.map(|member| member.user_id().to_string());

    let is_encrypted = matches!(
        room.encryption_state(),
        matrix_sdk::EncryptionState::Encrypted
    );

    let is_pinned = room.is_favourite();
    let active_members_count = u32::try_from(room.active_members_count()).unwrap_or(u32::MAX);

    let last_message = build_last_message(room, &id).await;

    let (unread_count, unread_mentions_count) = unread_counts(room, &id).await;
    let notification_mode = effective_notification_mode(notification_settings, room).await;
    let draft_preview = if is_invited {
        None
    } else {
        room_draft_preview(room).await
    };

    let aliases = room
        .canonical_alias()
        .into_iter()
        .chain(room.alt_aliases())
        .map(|alias| alias.to_string())
        .collect();
    let hero_names = room
        .heroes()
        .into_iter()
        .map(|hero| {
            hero.display_name
                .unwrap_or_else(|| hero.user_id.localpart().to_owned())
        })
        .collect();

    Some(RoomSummaryData {
        id,
        name,
        avatar_url,
        is_invited,
        is_encrypted,
        is_pinned,
        is_direct,
        is_space: room.is_space(),
        active_members_count,
        last_message,
        unread_count,
        unread_mentions_count,
        is_marked_unread: !is_invited && room.is_marked_unread(),
        direct_user_id,
        aliases,
        hero_names,
        draft_preview,
        notification_mode,
    })
}

pub async fn current_room_list() -> Vec<RoomSummaryData> {
    let Ok(client) = current_client().await else {
        return Vec::new();
    };
    build_room_list(&client).await
}

async fn unread_counts(room: &Room, room_id: &str) -> (u32, u32) {
    let unread_count = room.num_unread_notifications() as u32;
    let unread_mentions_count = room.num_unread_mentions() as u32;
    if unread_count == 0 && unread_mentions_count == 0 {
        LOCALLY_READ_EVENTS.write().await.remove(room_id);
        return (0, 0);
    }

    let Some(latest_event_id) = latest_event_id(room, room_id).await else {
        return (unread_count, unread_mentions_count);
    };

    // The SDK's counts are recomputed from the events it currently holds in
    // memory, so they can stay stale across restarts even though our own
    // receipt was persisted. The stored receipt is the durable ground truth.
    if own_read_receipt_covers(room, &latest_event_id).await {
        LOCALLY_READ_EVENTS.write().await.remove(room_id);
        return (0, 0);
    }

    let locally_read_event_id = LOCALLY_READ_EVENTS.read().await.get(room_id).cloned();
    match locally_read_event_id {
        Some(locally_read_event_id) if locally_read_event_id == latest_event_id => (0, 0),
        Some(_) => {
            LOCALLY_READ_EVENTS.write().await.remove(room_id);
            (unread_count, unread_mentions_count)
        }
        None => (unread_count, unread_mentions_count),
    }
}

async fn latest_event_id(room: &Room, room_id: &str) -> Option<OwnedEventId> {
    if let Some(event_id) = cached_latest_event_id(room_id).await {
        return Some(event_id);
    }
    match room.latest_event() {
        LatestEventValue::Remote(event) => event.event_id(),
        _ => None,
    }
}

async fn own_read_receipt_covers(room: &Room, event_id: &OwnedEventId) -> bool {
    let own_user_id = room.own_user_id();
    for receipt_type in [ReceiptEventType::Read, ReceiptEventType::ReadPrivate] {
        for thread in [ReceiptThread::Unthreaded, ReceiptThread::Main] {
            if let Ok(Some((receipt_event_id, _))) = room
                .load_user_receipt(receipt_type.clone(), thread, own_user_id)
                .await
                && receipt_event_id == *event_id
            {
                return true;
            }
        }
    }
    false
}

pub(super) async fn clear_locally_read_events() {
    LOCALLY_READ_EVENTS.write().await.clear();
    FAILED_READ_RECEIPTS.write().await.clear();
    forget_unread_mark_writes().await;
}

/// Sends a read receipt for the room's latest event. The room only counts as
/// read locally once the server accepted it; on failure it is remembered for
/// `retry_failed_read_receipts`.
pub async fn mark_room_as_read(room_id: &str) -> HubResult<()> {
    let room_timeline = try_ensure_timeline(TimelineTarget::room(room_id)).await?;

    let latest_event_id = room_timeline.timeline.latest_event_id().await;
    let room = room_timeline.timeline.room();
    if let Err(error) = room_timeline.timeline.mark_as_read(ReceiptType::Read).await {
        FAILED_READ_RECEIPTS
            .write()
            .await
            .insert(room_id.to_owned());
        return Err(HubError::sdk("Failed to send read receipt", &error));
    }
    // Receipts of the main timeline target the main thread, which the SDK
    // does not count as reading the room, so it leaves the flag set.
    if let Err(error) = write_unread_mark(room, false).await {
        FAILED_READ_RECEIPTS
            .write()
            .await
            .insert(room_id.to_owned());
        return Err(error);
    }

    FAILED_READ_RECEIPTS.write().await.remove(room_id);
    if let Some(event_id) = latest_event_id {
        LOCALLY_READ_EVENTS
            .write()
            .await
            .insert(room_id.to_owned(), event_id);
    }
    push_room_summary_update(room_id).await;
    Ok(())
}

/// Resends read receipts that failed earlier, at most every
/// `READ_RECEIPT_RETRY_INTERVAL` unless sync just recovered from a failure.
/// Rooms that fail again stay in the set for the next call.
pub(super) fn retry_failed_read_receipts(sync_recovered: bool) {
    tokio::spawn(async move {
        let room_ids = FAILED_READ_RECEIPTS
            .read()
            .await
            .iter()
            .cloned()
            .collect::<Vec<_>>();
        if room_ids.is_empty() {
            return;
        }
        {
            let mut last_retry = LAST_READ_RECEIPT_RETRY
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if !sync_recovered
                && last_retry.is_some_and(|at| at.elapsed() < READ_RECEIPT_RETRY_INTERVAL)
            {
                return;
            }
            *last_retry = Some(Instant::now());
        }
        for room_id in room_ids {
            let _ = mark_room_as_read(&room_id).await;
        }
    });
}

pub async fn accept_room_invite(room_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Invited) {
        return Err("Room is not in invited state".into());
    }

    room.join()
        .await
        .map_err(|error| HubError::sdk("Failed to accept invite", &error))?;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn reject_room_invite(room_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Invited) {
        return Err("Room is not in invited state".into());
    }

    room.leave()
        .await
        .map_err(|error| HubError::sdk("Failed to reject invite", &error))?;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn leave_joined_room(room_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Joined) {
        return Err("Room is not in joined state".into());
    }

    room.leave()
        .await
        .map_err(|error| HubError::sdk("Failed to leave room", &error))?;
    remove_room_timeline(room_id).await;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn set_room_pinned(room_id: &str, is_pinned: bool) -> HubResult<()> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Joined) {
        return Err("Room is not in joined state".into());
    }

    room.set_is_favourite(is_pinned, None)
        .await
        .map_err(|error| HubError::sdk("Failed to update room favourite tag", &error))?;
    Ok(())
}

/// Sets the room's `m.marked_unread` flag, which leaves read receipts and
/// unread counts untouched. The flag is room account data, so it persists on
/// the server per account; reading the room clears it again.
pub async fn set_room_marked_unread(room_id: &str, unread: bool) -> HubResult<()> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| HubError::not_found("Room not found"))?;
    if !matches!(room.state(), RoomState::Joined) {
        return Err(HubError::invalid("Room is not in joined state"));
    }

    // Written directly instead of through `Room::set_unread_flag`, which
    // skips the request whenever the synced flag already matches and would
    // drop a change made again before the previous one synced back.
    write_unread_mark(&room, unread).await?;
    push_room_summary_update(room_id).await;
    Ok(())
}

/// Marks or unmarks a two-person room as a direct message via `m.direct`.
///
/// Only rooms with exactly two active members qualify: the SDK marks the room
/// as a DM for every other active member, which is only meaningful one-on-one.
pub async fn set_room_direct(room_id: &str, is_direct: bool) -> HubResult<()> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Joined) {
        return Err("Room is not in joined state".into());
    }

    if is_direct && room.active_members_count() != 2 {
        return Err("Only rooms with exactly two members can be marked as direct".into());
    }

    room.set_is_direct(is_direct)
        .await
        .map_err(|error| HubError::sdk("Failed to update direct message flag", &error))?;
    Ok(())
}

pub async fn create_direct_chat(user_id: String) -> HubResult<String> {
    let user_id = UserId::parse(user_id.trim())
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))?;
    let client = current_client().await?;

    if client.user_id() == Some(user_id.as_ref()) {
        return Err("Cannot create a direct chat with yourself".into());
    }

    if let Some(room) = client.get_dm_room(user_id.as_ref()) {
        push_room_list_update_for_client(&client).await;
        return Ok(room.room_id().to_string());
    }

    let room = client
        .create_dm(user_id.as_ref())
        .await
        .map_err(|error| HubError::sdk("Failed to create direct chat", &error))?;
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
    parent_space_id: Option<String>,
) -> HubResult<CreatedRoomData> {
    let name = name.trim();
    if name.is_empty() {
        return Err("Room name cannot be empty".into());
    }
    let parent_space_id = parent_space_id
        .map(|space_id| {
            matrix_sdk::ruma::RoomId::parse(space_id)
                .map_err(|error| HubError::invalid(format!("Invalid space id: {error}")))
        })
        .transpose()?;

    let client = current_client().await?;
    if let Some(space_id) = &parent_space_id
        && !can_manage_children(&client, space_id.as_str()).await
    {
        return Err(HubError::new(
            ErrorCode::Forbidden,
            "You cannot add rooms to this space",
        ));
    }
    let mut request = MatrixCreateRoomRequest::new();
    request.name = Some(name.to_string());
    request.topic = non_empty_string(topic);
    request.room_alias_name = non_empty_string(room_alias_name).and_then(normalize_room_alias_name);
    request.invite = invite_user_ids
        .into_iter()
        .map(|user_id| {
            UserId::parse(user_id.trim())
                .map_err(|error| HubError::invalid(format!("Invalid invitee user id: {error}")))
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
    if let Some(space_id) = &parent_space_id {
        request
            .initial_state
            .push(space_parent_initial_state(&client, space_id)?);
    }

    let room = client
        .create_room(request)
        .await
        .map_err(|error| HubError::sdk("Failed to create room", &error))?;
    let added_to_space = match &parent_space_id {
        Some(space_id) => {
            match add_created_room_to_space(&client, space_id, room.room_id()).await {
                Ok(()) => true,
                Err(error) => {
                    eprintln!("meteor: the new room could not be added to its space: {error}");
                    false
                }
            }
        }
        None => true,
    };
    push_room_list_update_for_client(&client).await;
    Ok(CreatedRoomData {
        room_id: room.room_id().to_string(),
        added_to_space,
    })
}

pub async fn invite_user_to_room(room_id: &str, user_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let user_id_parsed = UserId::parse(user_id.trim())
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Joined) {
        return Err("You must be joined to the room to invite users".into());
    }

    room.invite_user_by_id(&user_id_parsed)
        .await
        .map_err(|error| HubError::sdk("Failed to invite user", &error))?;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn unban_user_from_room(room_id: &str, user_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id, "unban users")?;
    let user_id_parsed = UserId::parse(user_id.trim())
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))?;

    let mut room_updates = room.subscribe_to_updates();
    room.unban_user(&user_id_parsed, None)
        .await
        .map_err(|error| HubError::sdk("Failed to unban user", &error))?;

    // The server accepted the unban, but the local member list only changes once
    // sync delivers the new membership; wait briefly so a refresh reflects it.
    let _ = tokio::time::timeout(UNBAN_SYNC_TIMEOUT, async {
        while member_is_banned(&room, &user_id_parsed).await {
            if let Err(RecvError::Closed) = room_updates.recv().await {
                break;
            }
        }
    })
    .await;
    Ok(())
}

async fn member_is_banned(room: &Room, user_id: &UserId) -> bool {
    room.get_member_no_sync(user_id)
        .await
        .ok()
        .flatten()
        .is_some_and(|member| matches!(member.membership(), MembershipState::Ban))
}

pub async fn get_room_members(room_id: &str) -> HubResult<Vec<RoomMemberData>> {
    let client = current_client().await?;
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;

    if !matches!(room.state(), RoomState::Joined) {
        return Err("You must be joined to the room to view members".into());
    }

    let current_user_id = client.user_id().map(|user_id| user_id.to_owned());
    let power_levels = room.power_levels().await.ok();
    let mut members = room
        .members(
            RoomMemberships::JOIN
                | RoomMemberships::INVITE
                | RoomMemberships::BAN
                | RoomMemberships::LEAVE,
        )
        .await
        .map_err(|error| HubError::sdk("Failed to load room members", &error))?
        .into_iter()
        .filter_map(|member| {
            let membership = match member.membership() {
                MembershipState::Join => RoomMemberMembershipData::Joined,
                MembershipState::Invite => RoomMemberMembershipData::Invited,
                MembershipState::Ban => RoomMemberMembershipData::Banned,
                MembershipState::Leave => RoomMemberMembershipData::Left,
                _ => return None,
            };
            let is_current_user = current_user_id
                .as_ref()
                .is_some_and(|user_id| user_id == member.user_id());
            let can_unban = matches!(membership, RoomMemberMembershipData::Banned)
                && current_user_id
                    .as_ref()
                    .zip(power_levels.as_ref())
                    .is_some_and(|(own_user_id, power_levels)| {
                        power_levels.user_can_unban_user(own_user_id, member.user_id())
                    });

            Some(RoomMemberData {
                user_id: member.user_id().to_string(),
                display_name: member.name().to_string(),
                avatar_url: member.avatar_url().map(|url| url.to_string()),
                membership,
                role: room_member_role_data(member.suggested_role_for_power_level()),
                is_current_user,
                can_unban,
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

pub async fn get_room_details(room_id: &str) -> HubResult<RoomDetailsData> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id, "view room details")?;
    let id = room.room_id().to_string();

    let name = room
        .cached_display_name()
        .map(|d| d.to_string())
        .or_else(|| room.name())
        .unwrap_or_else(|| id.clone());
    let is_direct = room.is_direct().await.unwrap_or(false);
    let avatar_url = if is_direct {
        direct_chat_member(&room)
            .await
            .and_then(|member| member.avatar_url().map(|url| url.to_string()))
    } else {
        None
    }
    .or_else(|| room.avatar_url().map(|url| url.to_string()));
    let is_encrypted = matches!(
        room.encryption_state(),
        matrix_sdk::EncryptionState::Encrypted
    );

    let own_member = own_room_member(&client, &room).await?;
    let my_room_nickname = own_member
        .as_ref()
        .and_then(|member| member.display_name().map(|name| name.to_string()));
    let my_global_display_name = client
        .account()
        .get_display_name()
        .await
        .map_err(|error| HubError::sdk("Failed to load account display name", &error))?;
    let notification_settings = session_notification_settings(&client).await;
    let notification_mode = effective_notification_mode(&notification_settings, &room).await;
    let profile_permissions = own_room_profile_permissions(&room).await;

    Ok(RoomDetailsData {
        id,
        name,
        explicit_name: room.name().filter(|name| !name.trim().is_empty()),
        topic: room.topic().filter(|topic| !topic.trim().is_empty()),
        avatar_url,
        room_avatar_url: room.avatar_url().map(|url| url.to_string()),
        is_encrypted,
        is_direct,
        joined_members_count: room.joined_members_count(),
        my_room_nickname,
        my_global_display_name,
        notification_mode,
        profile_permissions,
    })
}

/// Sets the current user's `displayname` in this room's `m.room.member` state
/// (the same mechanism Element exposes as `/myroomnick`). Passing `None`
/// reverts to the account-wide display name.
pub async fn set_my_room_nickname(room_id: &str, nickname: Option<String>) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id, "change your nickname")?;
    let user_id = client
        .user_id()
        .ok_or_else(|| "Not logged in".to_string())?
        .to_owned();

    let nickname = match non_empty_string(nickname) {
        Some(nickname) => Some(nickname),
        None => client
            .account()
            .get_display_name()
            .await
            .map_err(|error| HubError::sdk("Failed to load account display name", &error))?,
    };

    let mut content = own_room_member(&client, &room)
        .await?
        .and_then(|member| match member.event().as_ref() {
            MemberEvent::Sync(event) => event.as_original().map(|event| event.content.clone()),
            MemberEvent::Stripped(_) => None,
        })
        .unwrap_or_else(|| RoomMemberEventContent::new(MembershipState::Join));
    if content.membership != MembershipState::Join {
        return Err("You must be joined to the room to change your nickname".into());
    }
    content.displayname = nickname;

    room.send_state_event_for_key(&user_id, content)
        .await
        .map_err(|error| HubError::sdk("Failed to update nickname", &error))?;
    Ok(())
}

pub(super) fn joined_room(client: &Client, room_id: &str, action: &str) -> HubResult<Room> {
    let room_id_parsed = matrix_sdk::ruma::RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id_parsed)
        .ok_or_else(|| "Room not found".to_string())?;
    if !matches!(room.state(), RoomState::Joined) {
        return Err(format!("You must be joined to the room to {action}").into());
    }
    Ok(room)
}

async fn own_room_member(
    client: &Client,
    room: &Room,
) -> HubResult<Option<matrix_sdk::room::RoomMember>> {
    let Some(user_id) = client.user_id() else {
        return Ok(None);
    };
    room.get_member(user_id)
        .await
        .map_err(|error| HubError::sdk("Failed to load your room membership", &error))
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
        RoomMemberMembershipData::Banned => 2,
        RoomMemberMembershipData::Left => 3,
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::session::{current_session, replace_session_for_tests, run_in_session};

    #[tokio::test]
    async fn a_command_from_a_replaced_session_marks_no_room_unread() {
        let issued = current_session();
        replace_session_for_tests();
        let result = run_in_session(issued, set_room_marked_unread("!room:localhost", true)).await;
        match result {
            Err(error) => assert_eq!(error.code, ErrorCode::SessionEnded),
            Ok(()) => panic!("a stale command marked a room unread"),
        }
    }

    /// A read lands in the timeline cache of whichever session opened the
    /// room last, so a stale one must not reach it and clear that account's
    /// mark.
    #[tokio::test]
    async fn a_read_from_a_replaced_session_clears_no_mark() {
        let issued = current_session();
        replace_session_for_tests();
        let result = run_in_session(issued, mark_room_as_read("!room:localhost")).await;
        match result {
            Err(error) => assert_eq!(error.code, ErrorCode::SessionEnded),
            Ok(()) => panic!("a stale read reached the room"),
        }
    }

    #[test]
    fn summaries_carry_the_unread_mark_in_camel_case() {
        let summary = RoomSummaryData {
            id: "!room:localhost".to_owned(),
            name: "Room".to_owned(),
            avatar_url: None,
            is_invited: false,
            is_encrypted: false,
            is_pinned: false,
            is_direct: false,
            is_space: false,
            active_members_count: 2,
            last_message: None,
            unread_count: 0,
            unread_mentions_count: 0,
            is_marked_unread: true,
            direct_user_id: None,
            aliases: Vec::new(),
            hero_names: Vec::new(),
            draft_preview: None,
            notification_mode: crate::dto::RoomNotificationModeData::AllMessages,
        };
        let encoded = match serde_json::to_value(&summary) {
            Ok(encoded) => encoded,
            Err(error) => panic!("serializing the summary failed: {error:?}"),
        };
        assert_eq!(encoded["isMarkedUnread"], serde_json::json!(true));
        assert_eq!(encoded["unreadCount"], serde_json::json!(0));
    }
}
