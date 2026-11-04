//! Matrix spaces, built on matrix-sdk-ui's `SpaceService`: the top-level space
//! list, per-space `/hierarchy` room lists, creating spaces, adding rooms to
//! them, joining children and leaving a space together with its rooms.

use super::lookup::{known_room, parse_room_id};
use crate::client::session::registry;
use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use crate::client::{
    rooms::creation::{avatar_mime, directory_visibility, normalize_alias_localpart, room_preset},
    rooms::discovery::is_join_refusal,
    rooms::list::push_room_list_update_for_client,
    rooms::upgrades::room_version_links,
    session::lifecycle::{check_issuing_session, current_client},
    session::sync::command_tasks,
    session::tasks::SessionTasks,
    timeline::remove_room_timeline,
};
use crate::dto::{
    AddRoomsToSpaceData, JoinSpaceRoomOutcomeData, LeaveSpaceRoomData, SpaceJoinActionData,
    SpaceJoinRuleData, SpaceRoomData, SpaceRoomListData, SpaceRoomMembershipData,
};
use crate::error::{ErrorCode, HubError, HubResult};
use futures_util::StreamExt;
use matrix_sdk::{
    Client, Room, RoomState,
    ruma::{
        Int, OwnedRoomOrAliasId, OwnedServerName, RoomId,
        api::client::room::create_room::{
            RoomPowerLevelsContentOverride,
            v3::{CreationContent, Request as CreateRoomRequest},
        },
        events::{
            AnyInitialStateEvent, InitialStateEvent, StateEventType,
            room::{
                avatar::RoomAvatarEventContent,
                history_visibility::{HistoryVisibility, RoomHistoryVisibilityEventContent},
            },
            space::{child::SpaceChildEventContent, parent::SpaceParentEventContent},
        },
        room::{JoinRuleSummary, RoomType},
        serde::Raw,
    },
};
use matrix_sdk_ui::spaces::{
    SpaceRoom, SpaceRoomList, SpaceService, room_list::SpaceRoomListPaginationState,
};
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

struct ClientSpaceService {
    client: Arc<Client>,
    service: Arc<SpaceService>,
}

struct OpenSpaceRoomList {
    list: Arc<SpaceRoomList>,
    watcher: CancellationToken,
    /// The same space can be shown by several widgets at once (e.g. while the
    /// layout switches between one and two panes).
    open_count: usize,
}

static SPACE_SERVICE: SessionLocal<Mutex<Option<ClientSpaceService>>> =
    SessionLocal::new(|| Mutex::new(None));
static SPACE_ROOM_LISTS: SessionLocal<Mutex<HashMap<String, OpenSpaceRoomList>>> =
    SessionLocal::new(|| Mutex::new(HashMap::new()));

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

async fn space_service(client: &Arc<Client>) -> Arc<SpaceService> {
    if let Some(cached) = lock(&SPACE_SERVICE.current()).as_ref()
        && Arc::ptr_eq(&cached.client, client)
    {
        return cached.service.clone();
    }

    let service = Arc::new(SpaceService::new(client.as_ref().clone()).await);
    let space_service = SPACE_SERVICE.current();
    let mut cached = lock(&space_service);
    match cached.as_ref() {
        Some(existing) if Arc::ptr_eq(&existing.client, client) => existing.service.clone(),
        _ => {
            *cached = Some(ClientSpaceService {
                client: client.clone(),
                service: service.clone(),
            });
            service
        }
    }
}

/// Drops the space service and every open space room list, e.g. on logout.
pub(in crate::client) fn clear_space_state(ended: &Session) {
    lock(&SPACE_SERVICE.of(ended)).take();
    for (_, open_list) in lock(&SPACE_ROOM_LISTS.of(ended)).drain() {
        open_list.watcher.cancel();
    }
}

pub async fn current_space_list() -> HubResult<Vec<SpaceRoomData>> {
    let client = current_client().await?;
    Ok(top_level_spaces(&client).await)
}

async fn top_level_spaces(client: &Arc<Client>) -> Vec<SpaceRoomData> {
    space_service(client)
        .await
        .top_level_joined_spaces()
        .await
        .iter()
        .map(space_room_data)
        .collect()
}

pub(in crate::client) async fn push_space_list_update_for_client(client: &Arc<Client>) {
    crate::ffi::events::space_list(&registry::running(), &top_level_spaces(client).await);
}

/// Opens (or reuses) the room list of a space and starts loading its first
/// `/hierarchy` page. Changes are pushed as `space_room_list` events until
/// `close_space_room_list` is called as often as this was.
pub async fn open_space_room_list(space_id: &str) -> HubResult<SpaceRoomListData> {
    let client = current_client().await?;
    let tasks = command_tasks()?;
    let parsed_space_id = parse_room_id(space_id)?;

    if let Some(list) = retain_open_list(space_id) {
        return Ok(space_room_list_data(&client, space_id, &list).await);
    }

    let list = Arc::new(
        space_service(&client)
            .await
            .space_room_list(parsed_space_id)
            .await,
    );
    let watcher = CancellationToken::new();
    let list = {
        let space_room_lists = SPACE_ROOM_LISTS.current();
        let mut open_lists = lock(&space_room_lists);
        if let Some(existing) = open_lists.get_mut(space_id) {
            existing.open_count += 1;
            existing.list.clone()
        } else {
            open_lists.insert(
                space_id.to_owned(),
                OpenSpaceRoomList {
                    list: list.clone(),
                    watcher: watcher.clone(),
                    open_count: 1,
                },
            );
            spawn_space_room_list_watcher(
                client.clone(),
                space_id.to_owned(),
                list.clone(),
                watcher,
                &tasks,
            );
            tasks.spawn({
                let list = list.clone();
                async move {
                    let _ = list.paginate().await;
                }
            });
            list
        }
    };

    Ok(space_room_list_data(&client, space_id, &list).await)
}

fn retain_open_list(space_id: &str) -> Option<Arc<SpaceRoomList>> {
    let space_room_lists = SPACE_ROOM_LISTS.current();
    let mut open_lists = lock(&space_room_lists);
    let open_list = open_lists.get_mut(space_id)?;
    open_list.open_count += 1;
    Some(open_list.list.clone())
}

fn open_list(space_id: &str) -> HubResult<Arc<SpaceRoomList>> {
    let space_room_lists = SPACE_ROOM_LISTS.current();
    let open_lists = lock(&space_room_lists);
    check_issuing_session()?;
    open_lists
        .get(space_id)
        .map(|open_list| open_list.list.clone())
        .ok_or_else(|| HubError::not_found("Space room list is not open"))
}

pub fn close_space_room_list(space_id: &str) {
    let space_room_lists = SPACE_ROOM_LISTS.current();
    let mut open_lists = lock(&space_room_lists);
    if check_issuing_session().is_err() {
        return;
    }
    let Some(open_list) = open_lists.get_mut(space_id) else {
        return;
    };
    open_list.open_count = open_list.open_count.saturating_sub(1);
    if open_list.open_count == 0
        && let Some(open_list) = open_lists.remove(space_id)
    {
        open_list.watcher.cancel();
    }
}

pub async fn paginate_space_room_list(space_id: &str) -> HubResult<()> {
    let list = open_list(space_id)?;
    list.paginate()
        .await
        .map_err(|error| HubError::sdk("Failed to load the rooms of this space", &error))
}

/// Clears the loaded pages and fetches the hierarchy again from the start.
pub async fn reload_space_room_list(space_id: &str) -> HubResult<()> {
    let list = open_list(space_id)?;
    list.reset().await;
    paginate_space_room_list(space_id).await
}

fn spawn_space_room_list_watcher(
    client: Arc<Client>,
    space_id: String,
    list: Arc<SpaceRoomList>,
    cancel: CancellationToken,
    tasks: &SessionTasks,
) {
    tasks.spawn(async move {
        let (_, mut room_updates) = list.subscribe_to_room_updates().await;
        let mut pagination_updates = list.subscribe_to_pagination_state_updates();
        let mut space_updates = list.subscribe_to_space_updates();
        loop {
            let has_update = tokio::select! {
                _ = cancel.cancelled() => break,
                update = room_updates.next() => update.is_some(),
                update = pagination_updates.next() => update.is_some(),
                update = space_updates.next() => update.is_some(),
            };
            if !has_update {
                break;
            }
            crate::ffi::events::space_room_list(
                &registry::running(),
                &space_room_list_data(&client, &space_id, &list).await,
            );
        }
    });
}

async fn space_room_list_data(
    client: &Client,
    space_id: &str,
    list: &SpaceRoomList,
) -> SpaceRoomListData {
    let (is_loading, end_reached) = match list.pagination_state() {
        SpaceRoomListPaginationState::Loading => (true, false),
        SpaceRoomListPaginationState::Idle { end_reached } => (false, end_reached),
    };
    SpaceRoomListData {
        space_id: space_id.to_owned(),
        space: list.space().as_ref().map(space_room_data),
        rooms: list
            .rooms()
            .await
            .iter()
            .filter(|room| !is_outdated_version(client, &room.room_id))
            .map(space_room_data)
            .collect(),
        is_loading,
        end_reached,
        can_manage_children: can_manage_children(client, space_id).await,
    }
}

/// Hides a room the user has followed to its new version, as the room list
/// does.
fn is_outdated_version(client: &Client, room_id: &RoomId) -> bool {
    client
        .get_room(room_id)
        .is_some_and(|room| room_version_links(&room).is_outdated_version)
}

/// A space created moments ago has no synced power levels yet; its creator
/// may manage it, and otherwise the server rejects the change anyway.
pub(in crate::client) async fn can_manage_children(client: &Client, space_id: &str) -> bool {
    let (Ok(space_id), Some(user_id)) = (RoomId::parse(space_id), client.user_id()) else {
        return false;
    };
    let Some(space) = client.get_room(&space_id) else {
        return false;
    };
    if space.state() != RoomState::Joined {
        return false;
    }
    match space.power_levels().await {
        Ok(power_levels) => power_levels.user_can_send_state(user_id, StateEventType::SpaceChild),
        Err(_) => true,
    }
}

/// Creates a space. Its timeline is read-only for everyone but admins, as
/// spaces carry no conversation, and public spaces are world-readable so
/// their rooms can be browsed before joining.
pub async fn create_space(
    name: String,
    topic: Option<String>,
    alias_localpart: Option<String>,
    is_public: bool,
    avatar_content_type: Option<String>,
    avatar_data: Vec<u8>,
) -> HubResult<String> {
    let name = name.trim();
    if name.is_empty() {
        return Err(HubError::invalid("Space name cannot be empty"));
    }
    let client = current_client().await?;

    let mut request = CreateRoomRequest::new();
    request.name = Some(name.to_owned());
    request.topic = topic
        .map(|topic| topic.trim().to_owned())
        .filter(|topic| !topic.is_empty());
    request.room_alias_name = alias_localpart
        .filter(|_| is_public)
        .as_deref()
        .and_then(normalize_alias_localpart);
    request.preset = Some(room_preset(is_public));
    request.visibility = directory_visibility(is_public);
    let mut creation_content = CreationContent::new();
    creation_content.room_type = Some(RoomType::Space);
    request.creation_content = Some(raw(&creation_content)?);
    request.power_level_content_override = Some(space_power_levels(is_public)?);
    if is_public {
        request.initial_state.push(
            InitialStateEvent::with_empty_state_key(RoomHistoryVisibilityEventContent::new(
                HistoryVisibility::WorldReadable,
            ))
            .to_raw_any(),
        );
    }
    if !avatar_data.is_empty() {
        let content_type = avatar_mime(avatar_content_type.as_deref())?;
        let upload = client
            .media()
            .upload(&content_type, avatar_data, None)
            .await
            .map_err(|error| HubError::sdk("Failed to upload the space avatar", &error))?;
        let mut avatar = RoomAvatarEventContent::new();
        avatar.url = Some(upload.content_uri);
        request
            .initial_state
            .push(InitialStateEvent::with_empty_state_key(avatar).to_raw_any());
    }

    let space = client
        .create_room(request)
        .await
        .map_err(|error| HubError::sdk("Failed to create space", &error))?;
    push_room_list_update_for_client(&client).await;
    Ok(space.room_id().to_string())
}

fn space_power_levels(is_public: bool) -> HubResult<Raw<RoomPowerLevelsContentOverride>> {
    let mut power_levels = RoomPowerLevelsContentOverride::new();
    power_levels.events_default = Some(Int::from(100));
    power_levels.invite = Some(Int::from(if is_public { 0 } else { 50 }));
    raw(&power_levels)
}

fn raw<T: serde::Serialize>(value: &T) -> HubResult<Raw<T>> {
    Raw::new(value).map_err(|error| HubError::invalid(format!("Invalid request: {error}")))
}

/// Adds joined rooms (or subspaces) to a space as `m.space.child`, and points
/// each child back with `m.space.parent` where the user may set it.
pub async fn add_rooms_to_space(
    space_id: &str,
    room_ids: Vec<String>,
) -> HubResult<AddRoomsToSpaceData> {
    let client = current_client().await?;
    let result = add_rooms_to_space_with(&client, space_id, room_ids).await;
    refresh_space_after_change(&client, space_id).await;
    result
}

/// A room that cannot be added, even for an invalid id, does not keep the
/// others out: each child is a state event of its own, so there is nothing
/// to roll back, and the user only has to retry the ones that failed.
async fn add_rooms_to_space_with(
    client: &Client,
    space_id: &str,
    room_ids: Vec<String>,
) -> HubResult<AddRoomsToSpaceData> {
    let space = known_room(client, space_id)?;

    let mut first_error: Option<HubError> = None;
    let mut added_room_ids = Vec::new();
    let mut failed_room_ids = Vec::new();
    for room_id in room_ids {
        let added = match parse_room_id(&room_id) {
            Ok(child_id) => add_existing_child(client, &space, &child_id).await,
            Err(error) => Err(error),
        };
        match added {
            Ok(()) => added_room_ids.push(room_id),
            Err(error) => {
                first_error.get_or_insert(error);
                failed_room_ids.push(room_id);
            }
        }
    }

    Ok(AddRoomsToSpaceData {
        added_room_ids,
        failed_room_ids,
        error_code: first_error.as_ref().map(|error| error.code),
        error_details: first_error.map(|error| error.message),
    })
}

async fn add_existing_child(client: &Client, space: &Room, child_id: &RoomId) -> HubResult<()> {
    let child = known_room(client, child_id.as_str())?;
    space
        .send_state_event_for_key(
            child_id,
            SpaceChildEventContent::new(routing_servers(client, &child).await?),
        )
        .await
        .map_err(|error| HubError::sdk("Failed to add the room to the space", &error))?;

    // The parent link is optional in the spec and the child is already listed
    // in the space, so failing to set it is not worth failing the whole add.
    if can_send_state(client, &child, StateEventType::SpaceParent).await {
        let parent = SpaceParentEventContent::new(routing_servers(client, space).await?);
        let _ = child
            .send_state_event_for_key(space.room_id(), parent)
            .await;
    }
    Ok(())
}

/// Servers to route through to `room`. The own server always leads: the SDK's
/// route comes up empty while members are lazy-loaded, and a child without
/// `via` is ignored by `/hierarchy`.
async fn routing_servers(client: &Client, room: &Room) -> HubResult<Vec<OwnedServerName>> {
    let mut via = own_server(client)?;
    for server in room.route().await.unwrap_or_default() {
        if !via.contains(&server) {
            via.push(server);
        }
    }
    Ok(via)
}

async fn can_send_state(client: &Client, room: &Room, event_type: StateEventType) -> bool {
    let Some(user_id) = client.user_id() else {
        return false;
    };
    room.power_levels()
        .await
        .is_ok_and(|power_levels| power_levels.user_can_send_state(user_id, event_type))
}

/// The `m.space.parent` of a room created inside a space. It goes into the
/// creation request, since the new room's power levels are not synced yet.
pub(in crate::client) fn space_parent_initial_state(
    client: &Client,
    space_id: &RoomId,
) -> HubResult<Raw<AnyInitialStateEvent>> {
    let mut parent = SpaceParentEventContent::new(own_server(client)?);
    parent.canonical = true;
    Ok(InitialStateEvent::new(space_id.to_owned(), parent).to_raw_any())
}

pub(in crate::client) async fn add_created_room_to_space(
    client: &Arc<Client>,
    space_id: &RoomId,
    child_id: &RoomId,
) -> HubResult<()> {
    let space = known_room(client, space_id.as_str())?;
    space
        .send_state_event_for_key(child_id, SpaceChildEventContent::new(own_server(client)?))
        .await
        .map_err(|error| HubError::sdk("Failed to add the room to the space", &error))?;
    refresh_space_after_change(client, space_id.as_str()).await;
    Ok(())
}

fn own_server(client: &Client) -> HubResult<Vec<OwnedServerName>> {
    client
        .user_id()
        .map(|user_id| vec![user_id.server_name().to_owned()])
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

/// `/hierarchy` is not part of sync, so an open space reloads to show its new
/// children.
async fn refresh_space_after_change(client: &Arc<Client>, space_id: &str) {
    if let Ok(tasks) = command_tasks()
        && let Some(list) = lock(&SPACE_ROOM_LISTS.current())
            .get(space_id)
            .map(|open_list| open_list.list.clone())
    {
        tasks.spawn(async move {
            list.reset().await;
            let _ = list.paginate().await;
        });
    }
    push_room_list_update_for_client(client).await;
}

/// Joins a room or space found in a space hierarchy, knocking instead when its
/// join rule only allows asking for an invite.
pub async fn join_space_room(
    room_id: &str,
    via: Vec<String>,
    action: SpaceJoinActionData,
) -> HubResult<JoinSpaceRoomOutcomeData> {
    let client = current_client().await?;
    let outcome = join_space_room_with(&client, room_id, via, action).await?;
    push_room_list_update_for_client(&client).await;
    Ok(outcome)
}

async fn join_space_room_with(
    client: &Client,
    room_id: &str,
    via: Vec<String>,
    action: SpaceJoinActionData,
) -> HubResult<JoinSpaceRoomOutcomeData> {
    let parsed_room_id = parse_room_id(room_id)?;
    let via = via
        .iter()
        .filter_map(|server| OwnedServerName::try_from(server.as_str()).ok())
        .collect::<Vec<_>>();
    let room_or_alias: OwnedRoomOrAliasId = parsed_room_id.into();

    let join = || client.join_room_by_id_or_alias(&room_or_alias, &via);
    let knock = || client.knock(room_or_alias.clone(), None, via.clone());
    let outcome = match action {
        SpaceJoinActionData::Join => join()
            .await
            .map(|_| JoinSpaceRoomOutcomeData::Joined)
            .map_err(|error| HubError::sdk("Failed to join", &error))?,
        SpaceJoinActionData::Knock => knock()
            .await
            .map(|_| JoinSpaceRoomOutcomeData::Knocked)
            .map_err(|error| HubError::sdk("Failed to request to join", &error))?,
        SpaceJoinActionData::JoinOrKnock => match join().await {
            Ok(_) => JoinSpaceRoomOutcomeData::Joined,
            Err(error) if !is_join_refusal(&error) => {
                return Err(HubError::sdk("Failed to join", &error));
            }
            Err(_) => knock()
                .await
                .map(|_| JoinSpaceRoomOutcomeData::Knocked)
                .map_err(|error| HubError::sdk("Failed to request to join", &error))?,
        },
        SpaceJoinActionData::Unavailable => {
            return Err(HubError::new(
                ErrorCode::Forbidden,
                "You need an invite to join this room",
            ));
        }
    };
    Ok(outcome)
}

/// Lists the joined rooms that `leave_space` could leave: the space itself and
/// every joined room or subspace below it.
pub async fn leave_space_preview(space_id: &str) -> HubResult<Vec<LeaveSpaceRoomData>> {
    let client = current_client().await?;
    let parsed_space_id = parse_room_id(space_id)?;
    let handle = space_service(&client)
        .await
        .leave_space(&parsed_space_id)
        .await
        .map_err(|error| HubError::sdk("Failed to prepare leaving the space", &error))?;
    Ok(handle
        .rooms()
        .iter()
        .map(|room| LeaveSpaceRoomData {
            room: space_room_data(&room.space_room),
            is_last_owner: room.is_last_owner,
        })
        .collect())
}

/// Leaves the space and the selected rooms below it. Rooms are left bottom-up
/// so the space is left last and can still be retried if a room fails.
pub async fn leave_space(space_id: &str, room_ids: Vec<String>) -> HubResult<()> {
    let client = current_client().await?;
    let parsed_space_id = parse_room_id(space_id)?;
    let handle = space_service(&client)
        .await
        .leave_space(&parsed_space_id)
        .await
        .map_err(|error| HubError::sdk("Failed to prepare leaving the space", &error))?;

    let rooms_to_leave = rooms_to_leave(space_id, room_ids);
    let result = handle
        .leave(|room| rooms_to_leave.contains(room.space_room.room_id.as_str()))
        .await;

    for room_id in &rooms_to_leave {
        remove_room_timeline(room_id).await;
    }
    push_room_list_update_for_client(&client).await;
    result.map_err(|error| HubError::sdk("Failed to leave the space", &error))
}

fn rooms_to_leave(space_id: &str, selected_room_ids: Vec<String>) -> HashSet<String> {
    let mut room_ids = selected_room_ids.into_iter().collect::<HashSet<_>>();
    room_ids.insert(space_id.to_owned());
    room_ids
}

fn space_room_data(room: &SpaceRoom) -> SpaceRoomData {
    let join_rule = room
        .join_rule
        .as_ref()
        .map_or(SpaceJoinRuleData::Unknown, join_rule_data);
    SpaceRoomData {
        room_id: room.room_id.to_string(),
        name: room.display_name.clone(),
        canonical_alias: room.canonical_alias.as_ref().map(ToString::to_string),
        topic: room.topic.clone().filter(|topic| !topic.trim().is_empty()),
        avatar_url: room.avatar_url.as_ref().map(ToString::to_string),
        is_space: room.room_type == Some(RoomType::Space),
        joined_members_count: room.num_joined_members,
        children_count: room.children_count,
        membership: membership_data(room.state),
        join_rule,
        join_action: join_action(join_rule),
        suggested: room.suggested,
        via: room.via.iter().map(ToString::to_string).collect(),
    }
}

pub(in crate::client) fn membership_data(state: Option<RoomState>) -> SpaceRoomMembershipData {
    match state {
        Some(RoomState::Joined) => SpaceRoomMembershipData::Joined,
        Some(RoomState::Invited) => SpaceRoomMembershipData::Invited,
        Some(RoomState::Knocked) => SpaceRoomMembershipData::Knocked,
        Some(RoomState::Left) => SpaceRoomMembershipData::Left,
        Some(RoomState::Banned) => SpaceRoomMembershipData::Banned,
        None => SpaceRoomMembershipData::None,
    }
}

pub(in crate::client) fn join_rule_data(join_rule: &JoinRuleSummary) -> SpaceJoinRuleData {
    match join_rule {
        JoinRuleSummary::Public => SpaceJoinRuleData::Public,
        JoinRuleSummary::Invite => SpaceJoinRuleData::Invite,
        JoinRuleSummary::Knock => SpaceJoinRuleData::Knock,
        JoinRuleSummary::Restricted(_) => SpaceJoinRuleData::Restricted,
        JoinRuleSummary::KnockRestricted(_) => SpaceJoinRuleData::KnockRestricted,
        JoinRuleSummary::Private => SpaceJoinRuleData::Private,
        _ => SpaceJoinRuleData::Unknown,
    }
}

/// Restricted rooms are joinable when the user is in one of the allowed rooms
/// (usually the parent space), which only the server can check; a failed join
/// surfaces its error instead of hiding the button.
pub(in crate::client) fn join_action(join_rule: SpaceJoinRuleData) -> SpaceJoinActionData {
    match join_rule {
        SpaceJoinRuleData::Public | SpaceJoinRuleData::Restricted | SpaceJoinRuleData::Unknown => {
            SpaceJoinActionData::Join
        }
        SpaceJoinRuleData::Knock => SpaceJoinActionData::Knock,
        SpaceJoinRuleData::KnockRestricted => SpaceJoinActionData::JoinOrKnock,
        SpaceJoinRuleData::Invite | SpaceJoinRuleData::Private => SpaceJoinActionData::Unavailable,
    }
}

#[cfg(test)]
mod tests {
    use super::{
        add_rooms_to_space_with, clear_space_state, join_action, join_rule_data,
        join_space_room_with, membership_data, open_space_room_list, rooms_to_leave,
        space_power_levels, space_room_data,
    };
    use crate::client::{
        session::lifecycle::{MAIN_SESSION_TESTS, replace_client_for_tests},
        session::sync::{start_running_sync, stop_running_sync},
        testing::homeserver::{RECORDED_ROOM_ID, ROOM_ID, Route, recorded_client, routed_client},
    };
    use crate::dto::{
        JoinSpaceRoomOutcomeData, SpaceJoinActionData, SpaceJoinRuleData, SpaceRoomMembershipData,
    };
    use matrix_sdk::{
        RoomState,
        ruma::{
            owned_room_id, owned_server_name,
            room::{JoinRuleSummary, RestrictedSummary, RoomType},
        },
    };
    use matrix_sdk_ui::spaces::SpaceRoom;
    use serde_json::json;
    use std::sync::Arc;
    use std::time::Duration;

    /// Its watcher and first page load hold the session's client, so they
    /// must not outlive the session.
    #[tokio::test]
    async fn an_open_space_room_list_ends_with_its_session() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, _) = routed_client(ROOM_ID, |_| None).await;
        replace_client_for_tests(Some(Arc::new(client))).await;
        let tasks = start_running_sync(&crate::client::session::registry::current()).await;

        if let Err(error) = open_space_room_list("!space:localhost").await {
            panic!("opening the space failed: {error:?}");
        }
        assert!(tasks.running_tasks() > 0);
        stop_running_sync(&crate::client::session::registry::current()).await;
        assert_eq!(tasks.running_tasks(), 0);
        clear_space_state(&crate::client::session::registry::current());
        replace_client_for_tests(None).await;
    }

    fn space_room() -> SpaceRoom {
        SpaceRoom {
            room_id: owned_room_id!("!design:localhost"),
            canonical_alias: None,
            name: Some("Design".to_owned()),
            display_name: "Design".to_owned(),
            topic: Some("  ".to_owned()),
            avatar_url: None,
            room_type: Some(RoomType::Space),
            num_joined_members: 3,
            join_rule: Some(JoinRuleSummary::KnockRestricted(RestrictedSummary::new(
                vec![],
            ))),
            world_readable: None,
            guest_can_join: false,
            is_direct: None,
            children_count: 2,
            state: None,
            heroes: None,
            via: vec![owned_server_name!("localhost")],
            suggested: true,
            is_dm: None,
        }
    }

    #[test]
    fn space_room_data_maps_hierarchy_entries() {
        let data = space_room_data(&space_room());

        assert_eq!(data.room_id, "!design:localhost");
        assert!(data.is_space);
        assert_eq!(data.topic, None);
        assert_eq!(data.membership, SpaceRoomMembershipData::None);
        assert_eq!(data.join_rule, SpaceJoinRuleData::KnockRestricted);
        assert_eq!(data.join_action, SpaceJoinActionData::JoinOrKnock);
        assert_eq!(data.via, vec!["localhost".to_owned()]);
        assert_eq!(data.children_count, 2);
    }

    #[test]
    fn join_action_follows_the_join_rule() {
        let action = |rule: JoinRuleSummary| join_action(join_rule_data(&rule));

        assert_eq!(action(JoinRuleSummary::Public), SpaceJoinActionData::Join);
        assert_eq!(
            action(JoinRuleSummary::Restricted(RestrictedSummary::new(vec![]))),
            SpaceJoinActionData::Join
        );
        assert_eq!(action(JoinRuleSummary::Knock), SpaceJoinActionData::Knock);
        assert_eq!(
            action(JoinRuleSummary::Invite),
            SpaceJoinActionData::Unavailable
        );
        assert_eq!(
            action(JoinRuleSummary::Private),
            SpaceJoinActionData::Unavailable
        );
    }

    #[test]
    fn membership_distinguishes_unknown_rooms() {
        assert_eq!(membership_data(None), SpaceRoomMembershipData::None);
        assert_eq!(
            membership_data(Some(RoomState::Joined)),
            SpaceRoomMembershipData::Joined
        );
        assert_eq!(
            membership_data(Some(RoomState::Left)),
            SpaceRoomMembershipData::Left
        );
    }

    #[test]
    fn leaving_always_includes_the_space() {
        let rooms = rooms_to_leave("!space:localhost", vec!["!room:localhost".to_owned()]);

        assert!(rooms.contains("!space:localhost"));
        assert!(rooms.contains("!room:localhost"));
        assert_eq!(rooms.len(), 2);
    }

    fn power_levels_json(is_public: bool) -> serde_json::Value {
        space_power_levels(is_public)
            .ok()
            .and_then(|raw| raw.deserialize_as_unchecked().ok())
            .unwrap_or_default()
    }

    #[test]
    fn space_timeline_is_read_only() {
        let private = power_levels_json(false);
        assert_eq!(private["events_default"], 100);
        assert_eq!(private["invite"], 50);

        assert_eq!(power_levels_json(true)["invite"], 0);
    }

    fn matrix_error(status: &'static str, errcode: &str) -> Route {
        Route {
            status,
            body: json!({ "errcode": errcode, "error": errcode }).to_string(),
            delay: Duration::ZERO,
        }
    }

    const KNOCKED_ROOM_ID: &str = "!knocked:localhost";

    async fn join_or_knock_after_join_fails_with(
        status: &'static str,
        errcode: &'static str,
    ) -> (
        crate::error::HubResult<JoinSpaceRoomOutcomeData>,
        Vec<String>,
    ) {
        let (client, requests) = routed_client(ROOM_ID, move |line| {
            if line.contains("/join/") {
                Some(matrix_error(status, errcode))
            } else if line.contains("/knock/") {
                Some(Route::ok(json!({ "room_id": KNOCKED_ROOM_ID })))
            } else {
                None
            }
        })
        .await;
        let outcome = join_space_room_with(
            &client,
            KNOCKED_ROOM_ID,
            Vec::new(),
            SpaceJoinActionData::JoinOrKnock,
        )
        .await;
        (outcome, requests.beyond_sync())
    }

    #[tokio::test]
    async fn a_refused_join_asks_to_join_instead() {
        let (outcome, requests) =
            join_or_knock_after_join_fails_with("403 Forbidden", "M_FORBIDDEN").await;

        assert_eq!(outcome, Ok(JoinSpaceRoomOutcomeData::Knocked));
        assert!(requests.iter().any(|line| line.contains("/knock/")));
    }

    #[tokio::test]
    async fn a_join_that_failed_for_another_reason_does_not_knock() {
        let (outcome, requests) =
            join_or_knock_after_join_fails_with("404 Not Found", "M_NOT_FOUND").await;

        assert!(outcome.is_err(), "the failed join must be reported");
        assert!(
            !requests.iter().any(|line| line.contains("/knock/")),
            "knocked after a join that was not refused: {requests:?}"
        );
    }

    #[tokio::test]
    async fn an_invalid_room_id_does_not_stop_adding_the_others() {
        let (client, requests) = recorded_client("SPACE").await;

        let added = add_rooms_to_space_with(
            &client,
            RECORDED_ROOM_ID,
            vec!["not-a-room-id".to_owned(), RECORDED_ROOM_ID.to_owned()],
        )
        .await;

        let added = match added {
            Ok(added) => added,
            Err(error) => panic!("adding to the space failed as a whole: {error:?}"),
        };
        assert_eq!(added.added_room_ids, vec![RECORDED_ROOM_ID.to_owned()]);
        assert_eq!(added.failed_room_ids, vec!["not-a-room-id".to_owned()]);
        assert_eq!(added.error_code, Some(crate::error::ErrorCode::Invalid));
        assert!(
            requests
                .beyond_sync()
                .iter()
                .any(|line| line.starts_with("PUT") && line.contains("/state/m.space.child/")),
            "the valid room was not added"
        );
    }
}
