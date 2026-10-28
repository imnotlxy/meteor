//! Matrix spaces, built on matrix-sdk-ui's `SpaceService`: the top-level space
//! list, per-space `/hierarchy` room lists, joining children and leaving a
//! space together with its rooms.

use super::{
    describe_error, rooms::push_room_list_update_for_client, session::current_client,
    timeline::remove_room_timeline,
};
use crate::dto::{
    JoinSpaceRoomOutcomeData, LeaveSpaceRoomData, SpaceJoinActionData, SpaceJoinRuleData,
    SpaceRoomData, SpaceRoomListData, SpaceRoomMembershipData,
};
use futures_util::StreamExt;
use matrix_sdk::{
    Client, RoomState,
    ruma::{
        OwnedRoomOrAliasId, OwnedServerName, RoomId,
        room::{JoinRuleSummary, RoomType},
    },
};
use matrix_sdk_ui::spaces::{
    SpaceRoom, SpaceRoomList, SpaceService, room_list::SpaceRoomListPaginationState,
};
use once_cell::sync::Lazy;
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

static SPACE_SERVICE: Lazy<Mutex<Option<ClientSpaceService>>> = Lazy::new(|| Mutex::new(None));
static SPACE_ROOM_LISTS: Lazy<Mutex<HashMap<String, OpenSpaceRoomList>>> =
    Lazy::new(|| Mutex::new(HashMap::new()));

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

async fn space_service(client: &Arc<Client>) -> Arc<SpaceService> {
    if let Some(cached) = lock(&SPACE_SERVICE).as_ref()
        && Arc::ptr_eq(&cached.client, client)
    {
        return cached.service.clone();
    }

    let service = Arc::new(SpaceService::new(client.as_ref().clone()).await);
    let mut cached = lock(&SPACE_SERVICE);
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
pub(super) fn clear_space_state() {
    lock(&SPACE_SERVICE).take();
    for (_, open_list) in lock(&SPACE_ROOM_LISTS).drain() {
        open_list.watcher.cancel();
    }
}

pub async fn current_space_list() -> Result<Vec<SpaceRoomData>, String> {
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

pub(super) async fn push_space_list_update_for_client(client: &Arc<Client>) {
    crate::ffi::events::space_list(&top_level_spaces(client).await);
}

/// Opens (or reuses) the room list of a space and starts loading its first
/// `/hierarchy` page. Changes are pushed as `space_room_list` events until
/// `close_space_room_list` is called as often as this was.
pub async fn open_space_room_list(space_id: &str) -> Result<SpaceRoomListData, String> {
    let client = current_client().await?;
    let parsed_space_id = parse_room_id(space_id)?;

    if let Some(list) = retain_open_list(space_id) {
        return Ok(space_room_list_data(space_id, &list).await);
    }

    let list = Arc::new(
        space_service(&client)
            .await
            .space_room_list(parsed_space_id)
            .await,
    );
    let watcher = CancellationToken::new();
    let list = {
        let mut open_lists = lock(&SPACE_ROOM_LISTS);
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
            spawn_space_room_list_watcher(space_id.to_owned(), list.clone(), watcher);
            tokio::spawn({
                let list = list.clone();
                async move {
                    let _ = list.paginate().await;
                }
            });
            list
        }
    };

    Ok(space_room_list_data(space_id, &list).await)
}

fn retain_open_list(space_id: &str) -> Option<Arc<SpaceRoomList>> {
    let mut open_lists = lock(&SPACE_ROOM_LISTS);
    let open_list = open_lists.get_mut(space_id)?;
    open_list.open_count += 1;
    Some(open_list.list.clone())
}

fn open_list(space_id: &str) -> Result<Arc<SpaceRoomList>, String> {
    lock(&SPACE_ROOM_LISTS)
        .get(space_id)
        .map(|open_list| open_list.list.clone())
        .ok_or_else(|| "Space room list is not open".to_owned())
}

pub fn close_space_room_list(space_id: &str) {
    let mut open_lists = lock(&SPACE_ROOM_LISTS);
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

pub async fn paginate_space_room_list(space_id: &str) -> Result<(), String> {
    let list = open_list(space_id)?;
    list.paginate().await.map_err(|error| {
        format!(
            "Failed to load the rooms of this space: {}",
            describe_error(&error)
        )
    })
}

/// Clears the loaded pages and fetches the hierarchy again from the start.
pub async fn reload_space_room_list(space_id: &str) -> Result<(), String> {
    let list = open_list(space_id)?;
    list.reset().await;
    paginate_space_room_list(space_id).await
}

fn spawn_space_room_list_watcher(
    space_id: String,
    list: Arc<SpaceRoomList>,
    cancel: CancellationToken,
) {
    tokio::spawn(async move {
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
            crate::ffi::events::space_room_list(&space_room_list_data(&space_id, &list).await);
        }
    });
}

async fn space_room_list_data(space_id: &str, list: &SpaceRoomList) -> SpaceRoomListData {
    let (is_loading, end_reached) = match list.pagination_state() {
        SpaceRoomListPaginationState::Loading => (true, false),
        SpaceRoomListPaginationState::Idle { end_reached } => (false, end_reached),
    };
    SpaceRoomListData {
        space_id: space_id.to_owned(),
        space: list.space().as_ref().map(space_room_data),
        rooms: list.rooms().await.iter().map(space_room_data).collect(),
        is_loading,
        end_reached,
    }
}

/// Joins a room or space found in a space hierarchy, knocking instead when its
/// join rule only allows asking for an invite.
pub async fn join_space_room(
    room_id: &str,
    via: Vec<String>,
    action: SpaceJoinActionData,
) -> Result<JoinSpaceRoomOutcomeData, String> {
    let client = current_client().await?;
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
            .map_err(|error| format!("Failed to join: {}", describe_error(&error)))?,
        SpaceJoinActionData::Knock => knock()
            .await
            .map(|_| JoinSpaceRoomOutcomeData::Knocked)
            .map_err(|error| format!("Failed to request to join: {}", describe_error(&error)))?,
        SpaceJoinActionData::JoinOrKnock => match join().await {
            Ok(_) => JoinSpaceRoomOutcomeData::Joined,
            Err(_) => knock()
                .await
                .map(|_| JoinSpaceRoomOutcomeData::Knocked)
                .map_err(|error| {
                    format!("Failed to request to join: {}", describe_error(&error))
                })?,
        },
        SpaceJoinActionData::Unavailable => {
            return Err("You need an invite to join this room".to_owned());
        }
    };

    push_room_list_update_for_client(&client).await;
    Ok(outcome)
}

/// Lists the joined rooms that `leave_space` could leave: the space itself and
/// every joined room or subspace below it.
pub async fn leave_space_preview(space_id: &str) -> Result<Vec<LeaveSpaceRoomData>, String> {
    let client = current_client().await?;
    let parsed_space_id = parse_room_id(space_id)?;
    let handle = space_service(&client)
        .await
        .leave_space(&parsed_space_id)
        .await
        .map_err(|error| format!("Failed to prepare leaving the space: {error}"))?;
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
pub async fn leave_space(space_id: &str, room_ids: Vec<String>) -> Result<(), String> {
    let client = current_client().await?;
    let parsed_space_id = parse_room_id(space_id)?;
    let handle = space_service(&client)
        .await
        .leave_space(&parsed_space_id)
        .await
        .map_err(|error| format!("Failed to prepare leaving the space: {error}"))?;

    let rooms_to_leave = rooms_to_leave(space_id, room_ids);
    let result = handle
        .leave(|room| rooms_to_leave.contains(room.space_room.room_id.as_str()))
        .await;

    for room_id in &rooms_to_leave {
        remove_room_timeline(room_id).await;
    }
    push_room_list_update_for_client(&client).await;
    result.map_err(|error| format!("Failed to leave the space: {}", describe_error(&error)))
}

fn rooms_to_leave(space_id: &str, selected_room_ids: Vec<String>) -> HashSet<String> {
    let mut room_ids = selected_room_ids.into_iter().collect::<HashSet<_>>();
    room_ids.insert(space_id.to_owned());
    room_ids
}

fn parse_room_id(room_id: &str) -> Result<matrix_sdk::ruma::OwnedRoomId, String> {
    RoomId::parse(room_id).map_err(|error| format!("Invalid room id: {error}"))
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

fn membership_data(state: Option<RoomState>) -> SpaceRoomMembershipData {
    match state {
        Some(RoomState::Joined) => SpaceRoomMembershipData::Joined,
        Some(RoomState::Invited) => SpaceRoomMembershipData::Invited,
        Some(RoomState::Knocked) => SpaceRoomMembershipData::Knocked,
        Some(RoomState::Left) => SpaceRoomMembershipData::Left,
        Some(RoomState::Banned) => SpaceRoomMembershipData::Banned,
        None => SpaceRoomMembershipData::None,
    }
}

fn join_rule_data(join_rule: &JoinRuleSummary) -> SpaceJoinRuleData {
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
fn join_action(join_rule: SpaceJoinRuleData) -> SpaceJoinActionData {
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
    use super::{join_action, join_rule_data, membership_data, rooms_to_leave, space_room_data};
    use crate::dto::{SpaceJoinActionData, SpaceJoinRuleData, SpaceRoomMembershipData};
    use matrix_sdk::{
        RoomState,
        ruma::{
            owned_room_id, owned_server_name,
            room::{JoinRuleSummary, RestrictedSummary, RoomType},
        },
    };
    use matrix_sdk_ui::spaces::SpaceRoom;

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
}
