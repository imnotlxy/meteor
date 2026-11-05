//! Room summaries, membership, creation, and room-list refreshes.

use super::lookup::{joined_room, not_joined, parse_room_id, room_in_state};
use crate::client::session::lifecycle::own_user_id;
use crate::client::session::registry;
use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use crate::client::session::tasks::SessionTasks;
use crate::client::{
    account::read_receipt_privacy::read_receipt_type,
    messages::drafts::room_draft_preview,
    rooms::creation::{directory_visibility, normalize_alias_localpart, room_preset},
    rooms::favourite_orders::room_favourite_order,
    rooms::folders::room_folders,
    rooms::latest_message::build_last_message,
    rooms::notification_modes::{effective_notification_mode, session_notification_settings},
    rooms::profile::own_room_profile_permissions,
    rooms::spaces::{
        add_created_room_to_space, can_manage_children, push_space_list_update_for_client,
        space_parent_initial_state,
    },
    rooms::unread_marks::{forget_unread_mark_writes, write_unread_mark},
    rooms::upgrades::{room_upgrade_offer, room_version_links},
    session::lifecycle::current_client,
    timeline::read_receipt_retries::{forget_failed_read_receipt, remember_failed_read_receipt},
    timeline::{TimelineTarget, cached_latest_event_id, ensure_timeline, remove_room_timeline},
};
use crate::dto::{
    CreatedRoomData, InviterData, JoinRuleData, NewRoomAccessData, RoomDetailsData,
    RoomSummaryData, RoomUpgradeOfferData,
};
use crate::error::{ErrorCode, HubError, HubResult};
use matrix_sdk::latest_events::LatestEventValue;
use matrix_sdk::{
    Client, Room, RoomMemberships, RoomState,
    deserialized_responses::MemberEvent,
    notification_settings::NotificationSettings,
    ruma::{
        OwnedEventId, UserId,
        api::client::room::create_room::v3::Request as MatrixCreateRoomRequest,
        events::{
            InitialStateEvent,
            receipt::{ReceiptThread, ReceiptType as ReceiptEventType},
            room::{
                encryption::RoomEncryptionEventContent,
                join_rules::{JoinRule, RoomJoinRulesEventContent},
                member::{MembershipState, RoomMemberEventContent},
            },
        },
    },
};
use std::{collections::HashMap, sync::Arc};
use tokio::{
    sync::{Notify, RwLock},
    time::Duration,
};

static ROOM_LIST_REFRESH: SessionLocal<Notify> = SessionLocal::new(Notify::new);
const ROOM_LIST_REFRESH_DEBOUNCE: Duration = Duration::from_millis(250);

/// Latest event id per room for which a read receipt was sent locally.
///
/// The SDK's client-side unread counts only drop once our own receipt is
/// echoed back through sync. Until then the summary would still carry the
/// stale count, which the UI would surface as unread again (and notify) as soon
/// as the room is closed.
static LOCALLY_READ_EVENTS: SessionLocal<RwLock<HashMap<String, OwnedEventId>>> =
    SessionLocal::new(|| RwLock::new(HashMap::new()));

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

pub(in crate::client) async fn push_room_list_update_for_client(client: &Arc<Client>) {
    let rooms = build_room_list(client).await;
    crate::ffi::events::room_list(&registry::running(), &rooms);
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
pub(in crate::client) fn request_room_list_refresh() {
    ROOM_LIST_REFRESH.current().notify_one();
}

pub(in crate::client) fn spawn_room_list_refresh_worker(client: Arc<Client>, tasks: &SessionTasks) {
    let refresh = ROOM_LIST_REFRESH.current();
    tasks.spawn(async move {
        loop {
            refresh.notified().await;
            tokio::time::sleep(ROOM_LIST_REFRESH_DEBOUNCE).await;
            push_room_list_update_for_client(&client).await;
        }
    });
}

/// Rebuilds and sends a single room's summary instead of the whole list.
///
/// Used for high-frequency, room-scoped events (incoming messages, read
/// receipts) so a message in one room no longer rebuilds every room's summary.
pub(in crate::client) async fn push_room_summary_update(room_id: &str) {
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
        Some(room) => crate::ffi::events::room_summary(&registry::running(), &room),
        None => request_room_list_refresh(),
    }
}

async fn direct_chat_member(room: &Room) -> Option<matrix_sdk::room::RoomMember> {
    let members = room.members_no_sync(RoomMemberships::ACTIVE).await.ok()?;
    members.into_iter().find(|member| !member.is_account_user())
}

/// A room's name and avatar as the room list shows them. Room details and
/// push notifications use the same, so a direct chat carries its
/// counterpart's avatar everywhere rather than only in the list.
pub(in crate::client) struct RoomIdentity {
    pub(in crate::client) name: String,
    pub(in crate::client) avatar_url: Option<String>,
    pub(in crate::client) is_direct: bool,
    pub(in crate::client) direct_user_id: Option<String>,
}

/// The room's name, if its state names it or the SDK has computed one.
pub(in crate::client) fn known_room_name(room: &Room) -> Option<String> {
    room.cached_display_name()
        .map(|name| name.to_string())
        .or_else(|| room.name())
}

pub(in crate::client) async fn room_identity(room: &Room) -> RoomIdentity {
    let name = known_room_name(room).unwrap_or_else(|| room.room_id().to_string());
    let is_direct = room.is_direct().await.unwrap_or(false);
    let direct_member = if is_direct {
        direct_chat_member(room).await
    } else {
        None
    };
    let avatar_url = direct_member
        .as_ref()
        .and_then(|member| member.avatar_url().map(|url| url.to_string()))
        .or_else(|| room.avatar_url().map(|url| url.to_string()));
    RoomIdentity {
        name,
        avatar_url,
        is_direct,
        direct_user_id: direct_member
            .map(|member| member.user_id().to_string())
            .or_else(|| is_direct.then(|| sole_direct_target(room)).flatten()),
    }
}

/// The partner named in `m.direct`, for when the member list has not been
/// loaded yet, as sliding sync leaves it until a room is opened.
fn sole_direct_target(room: &Room) -> Option<String> {
    let mut targets = room
        .direct_targets()
        .into_iter()
        .filter_map(|target| target.into_user_id());
    let target = targets.next()?;
    targets.next().is_none().then(|| target.to_string())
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
    let RoomIdentity {
        name,
        avatar_url,
        is_direct,
        direct_user_id,
    } = room_identity(room).await;

    let is_encrypted = matches!(
        room.encryption_state(),
        matrix_sdk::EncryptionState::Encrypted
    );

    let is_pinned = room.is_favourite();
    let favourite_order = room_favourite_order(room).await;
    let folders = room_folders(room).await;
    let active_members_count = u32::try_from(room.active_members_count()).unwrap_or(u32::MAX);
    let joined_members_count = u32::try_from(room.joined_members_count()).unwrap_or(u32::MAX);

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

    let version_links = room_version_links(room);

    Some(RoomSummaryData {
        id,
        name,
        avatar_url,
        is_invited,
        is_encrypted,
        is_pinned,
        favourite_order,
        folders,
        is_direct,
        is_space: room.is_space(),
        active_members_count,
        joined_members_count,
        last_message,
        unread_count,
        unread_mentions_count,
        is_marked_unread: !is_invited && room.is_marked_unread(),
        direct_user_id,
        aliases,
        hero_names,
        draft_preview,
        notification_mode,
        inviter: if is_invited {
            inviter(room).await
        } else {
            None
        },
        successor: version_links.successor,
        predecessor: version_links.predecessor,
        is_outdated_version: version_links.is_outdated_version,
    })
}

async fn inviter(room: &Room) -> Option<InviterData> {
    let invite = room.invite_details().await.ok()?;
    let display_name = invite
        .inviter
        .as_ref()
        .and_then(|member| member.display_name().map(str::to_owned))
        .unwrap_or_else(|| invite.inviter_id.to_string());
    Some(InviterData {
        user_id: invite.inviter_id.to_string(),
        display_name,
    })
}

pub async fn current_room_list() -> Vec<RoomSummaryData> {
    let Ok(client) = current_client().await else {
        return Vec::new();
    };
    build_room_list(&client).await
}

pub(in crate::client) async fn unread_counts(room: &Room, room_id: &str) -> (u32, u32) {
    let unread_count = room.num_unread_notifications() as u32;
    let unread_mentions_count = room.num_unread_mentions() as u32;
    if unread_count == 0 && unread_mentions_count == 0 {
        LOCALLY_READ_EVENTS.current().write().await.remove(room_id);
        return (0, 0);
    }

    let Some(latest_event_id) = latest_event_id(room, room_id).await else {
        return (unread_count, unread_mentions_count);
    };

    // The SDK's counts are recomputed from the events it currently holds in
    // memory, so they can stay stale across restarts even though our own
    // receipt was persisted. The stored receipt is the durable ground truth.
    if own_read_receipt_covers(room, &latest_event_id).await {
        LOCALLY_READ_EVENTS.current().write().await.remove(room_id);
        return (0, 0);
    }

    let locally_read_event_id = LOCALLY_READ_EVENTS
        .current()
        .read()
        .await
        .get(room_id)
        .cloned();
    match locally_read_event_id {
        Some(locally_read_event_id) if locally_read_event_id == latest_event_id => (0, 0),
        Some(_) => {
            LOCALLY_READ_EVENTS.current().write().await.remove(room_id);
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

pub(in crate::client) async fn clear_locally_read_events(ended: &Session) {
    LOCALLY_READ_EVENTS.of(ended).write().await.clear();
    forget_unread_mark_writes(ended).await;
}

/// Sends a read receipt for the room's latest event. The room only counts as
/// read locally once the server accepted it; on failure it is remembered for
/// [`retry_failed_read_receipts`].
///
/// [`retry_failed_read_receipts`]: crate::client::timeline::read_receipt_retries::retry_failed_read_receipts
pub async fn mark_room_as_read(room_id: &str) -> HubResult<()> {
    let room_timeline = ensure_timeline(TimelineTarget::room(room_id)).await?;

    let latest_event_id = room_timeline.timeline.latest_event_id().await;
    let room = room_timeline.timeline.room();
    if let Err(error) = room_timeline
        .timeline
        .mark_as_read(read_receipt_type())
        .await
    {
        remember_failed_read_receipt(room_id, || room.state() == RoomState::Joined);
        return Err(HubError::sdk("Failed to send read receipt", &error));
    }
    if let Err(error) = settle_room_read(room, room_id, latest_event_id).await {
        remember_failed_read_receipt(room_id, || room.state() == RoomState::Joined);
        return Err(error);
    }
    forget_failed_read_receipt(room_id);
    Ok(())
}

/// Lets the room count as read up to `read_event_id`, whose read receipt
/// the server has just accepted, until sync echoes that receipt back.
pub(in crate::client) async fn settle_room_read(
    room: &Room,
    room_id: &str,
    read_event_id: Option<OwnedEventId>,
) -> HubResult<()> {
    // Receipts of the main timeline target the main thread, which the SDK
    // does not count as reading the room, so it leaves the flag set.
    write_unread_mark(room, false).await?;
    if let Some(event_id) = read_event_id {
        LOCALLY_READ_EVENTS
            .current()
            .write()
            .await
            .insert(room_id.to_owned(), event_id);
    }
    push_room_summary_update(room_id).await;
    Ok(())
}

pub async fn accept_room_invite(room_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room = room_in_state(&client, room_id, RoomState::Invited)?;

    room.join()
        .await
        .map_err(|error| HubError::sdk("Failed to accept invite", &error))?;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn reject_room_invite(room_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room = room_in_state(&client, room_id, RoomState::Invited)?;

    room.leave()
        .await
        .map_err(|error| HubError::sdk("Failed to reject invite", &error))?;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn leave_joined_room(room_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;

    room.leave()
        .await
        .map_err(|error| HubError::sdk("Failed to leave room", &error))?;
    remove_room_timeline(room_id).await;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

/// Sends the report without looking the room up locally: a declined invite's
/// room may already be gone from the client, and reporting needs no
/// membership.
pub async fn report_room(room_id: &str, reason: &str) -> HubResult<()> {
    let client = current_client().await?;
    let request = matrix_sdk::ruma::api::client::room::report_room::v3::Request::new(
        parse_room_id(room_id)?,
        reason.trim().to_owned(),
    );

    client
        .send(request)
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to report room", &error))
}

pub async fn set_room_pinned(room_id: &str, is_pinned: bool) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;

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
    let room = joined_room(&client, room_id)?;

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
    let room = joined_room(&client, room_id)?;

    if is_direct && room.active_members_count() != 2 {
        return Err(HubError::invalid(
            "Only rooms with exactly two members can be marked as direct",
        ));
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
        return Err(HubError::invalid(
            "Cannot create a direct chat with yourself",
        ));
    }

    if let Some(room) = live_direct_chat(&client, &user_id).await? {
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

/// The direct chat with `user_id` that was active most recently among those
/// we are in and they are still in or invited to. `m.direct` keeps listing a
/// chat they left, where nobody would read the message any more, and one we
/// have only been invited back to, where nothing can be sent yet.
///
/// Recent activity is judged like in the room list: by the latest event,
/// then by the server's recency stamp for rooms without one.
async fn live_direct_chat(client: &Client, user_id: &UserId) -> HubResult<Option<Room>> {
    let mut candidates: Vec<Room> = client
        .get_dm_rooms(user_id)
        .filter(|room| room.state() == RoomState::Joined)
        .collect();
    candidates.sort_by_key(|room| {
        let latest_event_millis: Option<u64> = room
            .latest_event_timestamp()
            .map(|timestamp| timestamp.get().into());
        let recency_stamp: Option<u64> = room.recency_stamp().map(Into::into);
        std::cmp::Reverse((latest_event_millis, recency_stamp))
    });
    for room in candidates {
        let member = room
            .get_member(user_id)
            .await
            .map_err(|error| HubError::sdk("Failed to load direct chat members", &error))?;
        let is_present = member.is_some_and(|member| {
            matches!(
                member.membership(),
                MembershipState::Join | MembershipState::Invite
            )
        });
        if is_present {
            return Ok(Some(room));
        }
    }
    Ok(None)
}

pub async fn create_group_room(
    name: String,
    topic: Option<String>,
    room_alias_name: Option<String>,
    invite_user_ids: Vec<String>,
    access: NewRoomAccessData,
    is_encrypted: bool,
    parent_space_id: Option<String>,
) -> HubResult<CreatedRoomData> {
    let NewRoomAccessData {
        join_rule,
        publish_in_directory,
    } = access;
    let knocks = match join_rule {
        JoinRuleData::Public | JoinRuleData::Invite => false,
        JoinRuleData::Knock => true,
        JoinRuleData::Restricted | JoinRuleData::KnockRestricted | JoinRuleData::Other => {
            return Err(HubError::invalid(
                "New rooms are open to anyone, invite-only, or ask to join",
            ));
        }
    };
    let name = name.trim();
    if name.is_empty() {
        return Err(HubError::invalid("Room name cannot be empty"));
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
    request.room_alias_name = room_alias_name
        .as_deref()
        .and_then(normalize_alias_localpart);
    request.invite = invite_user_ids
        .into_iter()
        .map(|user_id| {
            UserId::parse(user_id.trim())
                .map_err(|error| HubError::invalid(format!("Invalid invitee user id: {error}")))
        })
        .collect::<Result<Vec<_>, _>>()?;
    request.is_direct = false;
    request.preset = Some(room_preset(join_rule == JoinRuleData::Public));
    request.visibility = directory_visibility(publish_in_directory);
    if knocks {
        request.initial_state.push(
            InitialStateEvent::with_empty_state_key(RoomJoinRulesEventContent::new(
                JoinRule::Knock,
            ))
            .to_raw_any(),
        );
    }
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
    let user_id_parsed = UserId::parse(user_id.trim())
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))?;
    let room = joined_room(&client, room_id)?;

    room.invite_user_by_id(&user_id_parsed)
        .await
        .map_err(|error| HubError::sdk("Failed to invite user", &error))?;
    push_room_list_update_for_client(&client).await;
    Ok(())
}

pub async fn get_room_details(room_id: &str) -> HubResult<RoomDetailsData> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    let id = room.room_id().to_string();
    let RoomIdentity {
        name,
        avatar_url,
        is_direct,
        ..
    } = room_identity(&room).await;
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
    let upgrade = room_upgrade_offer(&client, &room)
        .await
        .map(|(current, target)| RoomUpgradeOfferData {
            current_version: current.to_string(),
            target_version: target.to_string(),
        });

    Ok(RoomDetailsData {
        id,
        name,
        explicit_name: room.name().filter(|name| !name.trim().is_empty()),
        canonical_alias: room.canonical_alias().map(|alias| alias.to_string()),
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
        upgrade,
    })
}

/// Sets the current user's `displayname` in this room's `m.room.member` state
/// (the same mechanism Element exposes as `/myroomnick`). Passing `None`
/// reverts to the account-wide display name.
pub async fn set_my_room_nickname(room_id: &str, nickname: Option<String>) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    let user_id = own_user_id(&client)?.to_owned();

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
        return Err(not_joined(&room));
    }
    content.displayname = nickname;

    room.send_state_event_for_key(&user_id, content)
        .await
        .map_err(|error| HubError::sdk("Failed to update nickname", &error))?;
    Ok(())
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::session::lifecycle::{
        current_session, replace_session_for_tests, run_in_session,
    };
    use crate::client::testing::homeserver::{
        direct_chat_client, direct_chats_client, invited_direct_chat_client,
    };
    use matrix_sdk::ruma::{room_id, user_id};
    use matrix_sdk_base::{RoomInfoNotableUpdateReasons, RoomRecencyStamp};

    async fn set_recency_stamp(client: &Client, room_id: &str, stamp: u64) {
        let Some(room) = client.get_room(&parse(room_id)) else {
            panic!("{room_id} is missing");
        };
        room.update_room_info(|mut info| {
            info.update_recency_stamp(RoomRecencyStamp::from(stamp));
            (info, RoomInfoNotableUpdateReasons::RECENCY_STAMP)
        })
        .await;
    }

    fn parse(room_id: &str) -> matrix_sdk::ruma::OwnedRoomId {
        match matrix_sdk::ruma::RoomId::parse(room_id) {
            Ok(room_id) => room_id,
            Err(error) => panic!("invalid room id {room_id}: {error}"),
        }
    }

    async fn chosen_direct_chat(client: &Client) -> Option<String> {
        match live_direct_chat(client, user_id!("@bob:localhost")).await {
            Ok(room) => room.map(|room| room.room_id().to_string()),
            Err(error) => panic!("choosing a direct chat failed: {error:?}"),
        }
    }

    /// `m.direct` still lists a chat the other person left; a message there
    /// would reach nobody, even when it was active more recently.
    #[tokio::test]
    async fn a_direct_chat_the_other_person_left_is_not_reused() {
        let client = direct_chats_client(
            "@bob:localhost",
            &[("!left:localhost", "leave"), ("!joined:localhost", "join")],
        )
        .await;
        set_recency_stamp(&client, "!left:localhost", 20).await;
        set_recency_stamp(&client, "!joined:localhost", 10).await;

        assert_eq!(
            chosen_direct_chat(&client).await.as_deref(),
            Some("!joined:localhost")
        );
    }

    #[tokio::test]
    async fn the_most_recently_active_live_direct_chat_is_reused() {
        let client = direct_chats_client(
            "@bob:localhost",
            &[
                ("!older:localhost", "join"),
                ("!invited:localhost", "invite"),
                ("!banned:localhost", "ban"),
            ],
        )
        .await;
        set_recency_stamp(&client, "!older:localhost", 10).await;
        set_recency_stamp(&client, "!invited:localhost", 20).await;
        set_recency_stamp(&client, "!banned:localhost", 30).await;

        assert_eq!(
            chosen_direct_chat(&client).await.as_deref(),
            Some("!invited:localhost")
        );
    }

    /// Nothing can be sent from a room we are only invited to, so opening it
    /// as the direct chat would swallow the first message.
    #[tokio::test]
    async fn a_direct_chat_we_are_only_invited_back_to_is_not_reused() {
        let member = |user: &str, membership: &str| {
            serde_json::json!({
                "type": "m.room.member",
                "state_key": user,
                "sender": "@bob:localhost",
                "content": { "membership": membership },
            })
        };
        let client = invited_direct_chat_client(
            "!invited:localhost",
            "@bob:localhost",
            vec![
                member("@bob:localhost", "join"),
                member("@example:localhost", "invite"),
            ],
        )
        .await;

        assert_eq!(chosen_direct_chat(&client).await, None);
    }

    #[tokio::test]
    async fn no_direct_chat_is_reused_when_the_other_person_left_them_all() {
        let client = direct_chats_client(
            "@bob:localhost",
            &[("!left:localhost", "leave"), ("!kicked:localhost", "leave")],
        )
        .await;

        assert_eq!(chosen_direct_chat(&client).await, None);
    }

    /// Sliding sync loads no members until a room is opened, so a fresh
    /// session still has to know whom a direct chat is with.
    #[tokio::test]
    async fn a_direct_chat_names_its_partner_before_its_members_are_loaded() {
        let room_id = room_id!("!unloaded-direct:localhost");
        let client = direct_chat_client(
            room_id.as_str(),
            "@bob:localhost",
            Vec::new(),
            Vec::new(),
            None,
        )
        .await;
        let Some(room) = client.get_room(room_id) else {
            panic!("the synced room is missing");
        };

        let identity = room_identity(&room).await;

        assert!(identity.is_direct);
        assert_eq!(identity.direct_user_id.as_deref(), Some("@bob:localhost"));
    }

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
            is_pinned: true,
            favourite_order: Some(0.25),
            folders: vec!["Work".to_owned()],
            is_direct: false,
            is_space: false,
            active_members_count: 2,
            joined_members_count: 2,
            last_message: None,
            unread_count: 0,
            unread_mentions_count: 0,
            is_marked_unread: true,
            direct_user_id: None,
            aliases: Vec::new(),
            hero_names: Vec::new(),
            draft_preview: None,
            notification_mode: crate::dto::RoomNotificationModeData::AllMessages,
            inviter: None,
            successor: None,
            predecessor: None,
            is_outdated_version: false,
        };
        let encoded = match serde_json::to_value(&summary) {
            Ok(encoded) => encoded,
            Err(error) => panic!("serializing the summary failed: {error:?}"),
        };
        assert_eq!(encoded["isMarkedUnread"], serde_json::json!(true));
        assert_eq!(encoded["unreadCount"], serde_json::json!(0));
        assert_eq!(encoded["favouriteOrder"], serde_json::json!(0.25));
        assert_eq!(encoded["folders"], serde_json::json!(["Work"]));
    }
}
