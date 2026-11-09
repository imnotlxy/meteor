//! Spaces: the top-level list, the `/hierarchy` listing of an open space,
//! creating them, adding rooms and leaving a space with what is below it.

use super::rooms_create::{alias_localpart, send_creation};
use super::rooms_discovery::join_or_knock;
use super::rooms_membership::{finish_join, leave_with_predecessors};
use super::support::{
    StepError, known_membership, own_user, parse_room, send_state, session_of, store_failure,
    upload_avatar,
};
use crate::accounts::{Account, AccountEvent};
use crate::rooms::{KnownRoom, LeavableRoom};
use crate::runtime::Session;
use meteor_dto::{
    AddRoomsToSpaceData, ErrorCode, HubError, JoinSpaceRoomOutcomeData, LeaveSpaceRoomData,
    SpaceJoinActionData, SpaceJoinRuleData, SpaceRoomData, SpaceRoomListData,
    SpaceRoomMembershipData,
};
use meteor_rules::text::trimmed_non_empty;
use ruma::{
    Int, MilliSecondsSinceUnixEpoch, OwnedRoomId, OwnedRoomOrAliasId, OwnedServerName,
    OwnedSpaceChildOrder, RoomId, ServerName,
    api::client::{
        room::{
            Visibility,
            create_room::{
                RoomPowerLevelsContentOverride,
                v3::{CreationContent, Request as CreateRoomRequest, RoomPreset},
            },
        },
        space::{SpaceHierarchyRoomsChunk, get_hierarchy},
    },
    events::{
        InitialStateEvent, StateEventType,
        room::{
            avatar::RoomAvatarEventContent,
            history_visibility::{HistoryVisibility, RoomHistoryVisibilityEventContent},
            join_rules::JoinRule,
            member::MembershipState,
        },
        space::child::HierarchySpaceChildEvent,
    },
    room::{JoinRuleSummary, RoomType},
    serde::Raw,
    uint,
};
use serde_json::json;
use std::{
    cmp::Ordering,
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};

const EMPTY_ROOM_NAME: &str = "Empty Room";

/// What a space says of a child. Only the first page of a listing brings the
/// space, while the pages after it bring more of its children.
#[derive(Clone)]
struct ChildPlace {
    order: Option<OwnedSpaceChildOrder>,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
    via: Vec<OwnedServerName>,
    suggested: bool,
}

impl From<&HierarchySpaceChildEvent> for ChildPlace {
    fn from(event: &HierarchySpaceChildEvent) -> Self {
        Self {
            order: event.content.order.clone(),
            origin_server_ts: event.origin_server_ts,
            via: event.content.via.clone(),
            suggested: event.content.suggested,
        }
    }
}

/// As the spec orders the children of a space.
fn compare_children(a: (&str, Option<&ChildPlace>), b: (&str, Option<&ChildPlace>)) -> Ordering {
    match (a.1, b.1) {
        (Some(a_place), Some(b_place)) => {
            let by_order = match (&a_place.order, &b_place.order) {
                (Some(a_order), Some(b_order)) => a_order.cmp(b_order),
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => Ordering::Equal,
            };
            by_order
                .then(a_place.origin_server_ts.cmp(&b_place.origin_server_ts))
                .then(a.0.cmp(b.0))
        }
        (Some(_), None) => Ordering::Less,
        (None, Some(_)) => Ordering::Greater,
        (None, None) => a.0.cmp(b.0),
    }
}

#[derive(Default)]
enum PageToken {
    #[default]
    Start,
    Next(String),
    End,
}

/// One space someone has open.
struct OpenList {
    open_count: usize,
    /// Tells this listing from the one a reload or reopening replaced, whose
    /// answers are out of date.
    epoch: u64,
    token: PageToken,
    is_loading: bool,
    space: Option<SpaceRoomData>,
    rooms: Vec<SpaceRoomData>,
    places: BTreeMap<OwnedRoomId, ChildPlace>,
    published: Option<SpaceRoomListData>,
}

impl OpenList {
    fn new(epoch: u64) -> Self {
        Self {
            open_count: 1,
            epoch,
            token: PageToken::Start,
            is_loading: false,
            space: None,
            rooms: Vec::new(),
            places: BTreeMap::new(),
            published: None,
        }
    }

    fn start_over(&mut self, epoch: u64) {
        let open_count = self.open_count;
        *self = Self::new(epoch);
        self.open_count = open_count;
    }

    fn mentions(&self, rooms: &BTreeSet<OwnedRoomId>, space_id: &RoomId) -> bool {
        rooms.contains(space_id)
            || self
                .rooms
                .iter()
                .any(|room| RoomId::parse(&room.room_id).is_ok_and(|id| rooms.contains(&id)))
    }

    fn take_page(
        &mut self,
        page: get_hierarchy::v1::Response,
        space_id: &RoomId,
    ) -> Vec<SpaceRoomData> {
        self.token = page.next_batch.map_or(PageToken::End, PageToken::Next);
        let (space, children): (Vec<_>, Vec<_>) = page
            .rooms
            .into_iter()
            .partition(|room| room.summary.room_id == space_id);
        if let Some(space) = space.first() {
            self.places = space
                .children_state
                .iter()
                .filter_map(|event| event.deserialize().ok())
                .map(|event| (event.state_key.clone(), ChildPlace::from(&event)))
                .collect();
            self.space
                .get_or_insert_with(|| listed_room(space, Vec::new(), false));
        }
        let mut listed: Vec<_> = children
            .iter()
            .map(|room| match self.places.get(&room.summary.room_id) {
                Some(place) => listed_room(room, place.via.clone(), place.suggested),
                None => listed_room(room, Vec::new(), false),
            })
            .collect();
        listed.sort_by(|a, b| self.compare(a, b));
        self.rooms.extend(listed.iter().cloned());
        listed
    }

    fn compare(&self, a: &SpaceRoomData, b: &SpaceRoomData) -> Ordering {
        let place = |room: &SpaceRoomData| {
            RoomId::parse(&room.room_id)
                .ok()
                .and_then(|room_id| self.places.get(&room_id))
        };
        compare_children((&a.room_id, place(a)), (&b.room_id, place(b)))
    }
}

/// The spaces open now, each counted as often as it was opened: the same
/// space can be on screen twice while the layout switches between one and two
/// panes.
#[derive(Default)]
pub struct SpaceLists {
    lists: tokio::sync::Mutex<BTreeMap<OwnedRoomId, OpenList>>,
    epochs: std::sync::atomic::AtomicU64,
    top_level: tokio::sync::Mutex<Option<Vec<SpaceRoomData>>>,
}

impl SpaceLists {
    fn next_epoch(&self) -> u64 {
        self.epochs
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed)
    }
}

pub(super) fn join_rule_data(join_rule: &JoinRuleSummary) -> SpaceJoinRuleData {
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

fn stored_join_rule_data(join_rule: &JoinRule) -> SpaceJoinRuleData {
    match join_rule {
        JoinRule::Public => SpaceJoinRuleData::Public,
        JoinRule::Invite => SpaceJoinRuleData::Invite,
        JoinRule::Knock => SpaceJoinRuleData::Knock,
        JoinRule::Restricted(_) => SpaceJoinRuleData::Restricted,
        JoinRule::KnockRestricted(_) => SpaceJoinRuleData::KnockRestricted,
        JoinRule::Private => SpaceJoinRuleData::Private,
        _ => SpaceJoinRuleData::Unknown,
    }
}

/// Restricted rooms are joinable when the user is in one of the allowed rooms
/// (usually the parent space), which only the server can check; a failed join
/// surfaces its error instead of hiding the button.
pub(super) fn join_action(join_rule: SpaceJoinRuleData) -> SpaceJoinActionData {
    match join_rule {
        SpaceJoinRuleData::Public | SpaceJoinRuleData::Restricted | SpaceJoinRuleData::Unknown => {
            SpaceJoinActionData::Join
        }
        SpaceJoinRuleData::Knock => SpaceJoinActionData::Knock,
        SpaceJoinRuleData::KnockRestricted => SpaceJoinActionData::JoinOrKnock,
        SpaceJoinRuleData::Invite | SpaceJoinRuleData::Private => SpaceJoinActionData::Unavailable,
    }
}

pub(super) fn membership_data(membership: Option<&MembershipState>) -> SpaceRoomMembershipData {
    match membership {
        None => SpaceRoomMembershipData::None,
        Some(MembershipState::Join) => SpaceRoomMembershipData::Joined,
        Some(MembershipState::Invite) => SpaceRoomMembershipData::Invited,
        Some(MembershipState::Knock) => SpaceRoomMembershipData::Knocked,
        Some(MembershipState::Ban) => SpaceRoomMembershipData::Banned,
        Some(_) => SpaceRoomMembershipData::Left,
    }
}

fn known_room_data(room: KnownRoom) -> SpaceRoomData {
    let join_rule = room
        .join_rule
        .as_ref()
        .map_or(SpaceJoinRuleData::Unknown, stored_join_rule_data);
    SpaceRoomData {
        room_id: room.room_id.to_string(),
        name: room.display_name,
        canonical_alias: room.canonical_alias.map(|alias| alias.to_string()),
        topic: room.topic.filter(|topic| !topic.trim().is_empty()),
        avatar_url: room.avatar.map(|url| url.to_string()),
        is_space: room.is_space,
        joined_members_count: room.joined_count,
        children_count: room.children_count,
        membership: membership_data(Some(&room.membership)),
        join_rule,
        join_action: join_action(join_rule),
        suggested: false,
        via: Vec::new(),
    }
}

/// A room as `/hierarchy` tells of it. Its membership comes from the store
/// when the list is put together, as that one keeps changing.
fn listed_room(
    room: &SpaceHierarchyRoomsChunk,
    via: Vec<OwnedServerName>,
    suggested: bool,
) -> SpaceRoomData {
    let summary = &room.summary;
    let name = summary
        .name
        .as_deref()
        .map(str::trim)
        .filter(|name| !name.is_empty());
    let alias = summary.canonical_alias.as_ref().map(|alias| alias.alias());
    let join_rule = join_rule_data(&summary.join_rule);
    SpaceRoomData {
        room_id: summary.room_id.to_string(),
        name: name.or(alias).unwrap_or(EMPTY_ROOM_NAME).to_owned(),
        canonical_alias: summary.canonical_alias.as_ref().map(ToString::to_string),
        topic: summary
            .topic
            .clone()
            .filter(|topic| !topic.trim().is_empty()),
        avatar_url: summary.avatar_url.as_ref().map(ToString::to_string),
        is_space: summary.room_type == Some(RoomType::Space),
        joined_members_count: summary.num_joined_members.into(),
        children_count: room.children_state.len() as u64,
        membership: SpaceRoomMembershipData::None,
        join_rule,
        join_action: join_action(join_rule),
        suggested,
        via: via.iter().map(ToString::to_string).collect(),
    }
}

/// A room without a name of its own says more by what the store makes of its
/// members than `/hierarchy` can.
fn with_known(mut room: SpaceRoomData, known: Option<&KnownRoom>) -> SpaceRoomData {
    if let Some(known) = known {
        room.membership = membership_data(Some(&known.membership));
        // What `/hierarchy` tells of an invite would show the avatar the
        // user's settings hide; the store already left it out.
        if known.membership == MembershipState::Invite {
            room.avatar_url = known.avatar.as_ref().map(ToString::to_string);
        }
        if room.name == EMPTY_ROOM_NAME {
            room.name = known.display_name.clone();
        }
    }
    room
}

async fn list_data(
    session: &Session,
    space_id: &RoomId,
    list: &OpenList,
) -> Result<SpaceRoomListData, HubError> {
    let mut ids: Vec<OwnedRoomId> = list
        .rooms
        .iter()
        .filter_map(|room| RoomId::parse(&room.room_id).ok())
        .collect();
    ids.push(space_id.to_owned());
    let known = session
        .rooms
        .known_rooms(ids)
        .await
        .map_err(store_failure)?;
    let known_of = |room: &SpaceRoomData| {
        RoomId::parse(&room.room_id)
            .ok()
            .and_then(|room_id| known.get(&room_id))
    };
    let space = match known.get(space_id) {
        Some(room) => {
            let mut room = known_room_data(room.clone());
            room.children_count = list.space.as_ref().map_or(0, |space| space.children_count);
            Some(room)
        }
        None => list.space.clone(),
    };
    // A room the user followed to its new version goes from here too, as it
    // does from the room list.
    let rooms = list
        .rooms
        .iter()
        .filter(|room| !known_of(room).is_some_and(|known| known.is_outdated_version))
        .map(|room| with_known(room.clone(), known_of(room)))
        .collect();
    Ok(SpaceRoomListData {
        space_id: space_id.to_string(),
        space,
        rooms,
        is_loading: list.is_loading,
        end_reached: matches!(list.token, PageToken::End),
        can_manage_children: session
            .rooms
            .can_manage_children(space_id)
            .await
            .map_err(store_failure)?,
    })
}

/// Tells of the list if it reads differently from what was said last.
async fn publish_list(
    account: &Account,
    session: &Session,
    space_id: &RoomId,
    list: &mut OpenList,
) {
    match list_data(session, space_id, list).await {
        Ok(data) if list.published.as_ref() == Some(&data) => {}
        Ok(data) => {
            account.emit(AccountEvent::SpaceRoomList(data.clone()));
            list.published = Some(data);
        }
        Err(error) => eprintln!(
            "meteor: following the rooms of {space_id} failed: {}",
            error.message
        ),
    }
}

pub async fn space_list(account: &Arc<Account>) -> Result<Vec<SpaceRoomData>, HubError> {
    let session = session_of(account)?;
    top_level_spaces(&session).await
}

async fn top_level_spaces(session: &Session) -> Result<Vec<SpaceRoomData>, HubError> {
    let spaces = session.rooms.top_level_spaces().await;
    let spaces = spaces.map_err(store_failure)?;
    Ok(spaces.into_iter().map(known_room_data).collect())
}

/// Tells of the top-level spaces if they read differently now.
pub(crate) async fn publish_space_list(account: &Account, session: &Session) {
    let mut published = session.spaces.top_level.lock().await;
    match top_level_spaces(session).await {
        Ok(spaces) if published.as_ref() == Some(&spaces) => {}
        Ok(spaces) => {
            account.emit(AccountEvent::SpaceList(spaces.clone()));
            *published = Some(spaces);
        }
        Err(error) => eprintln!("meteor: following the spaces failed: {}", error.message),
    }
}

/// Goes over the open spaces that `rooms` come up in.
pub(crate) async fn publish_space_room_lists(
    account: &Account,
    session: &Session,
    rooms: &BTreeSet<OwnedRoomId>,
) {
    let mut lists = session.spaces.lists.lock().await;
    for (space_id, list) in lists.iter_mut() {
        if list.mentions(rooms, space_id) {
            publish_list(account, session, space_id, list).await;
        }
    }
}

/// Opens the room list of a space, or counts one more for it, and has its
/// first page loaded. Changes come as `space_room_list` events until
/// `close_space_room_list` was called as often as this.
pub async fn open_space_room_list(
    account: &Arc<Account>,
    space_id: &str,
) -> Result<SpaceRoomListData, HubError> {
    let session = session_of(account)?;
    let space = parse_room(space_id)?;
    let mut lists = session.spaces.lists.lock().await;
    if let Some(list) = lists.get_mut(&space) {
        list.open_count += 1;
        return list_data(&session, &space, list).await;
    }
    let mut list = OpenList::new(session.spaces.next_epoch());
    list.is_loading = true;
    let epoch = list.epoch;
    let data = list_data(&session, &space, &list).await?;
    list.published = Some(data.clone());
    lists.insert(space.clone(), list);
    drop(lists);
    let (account, session_owned) = (account.clone(), session.clone());
    account.clone().tasks().spawn(async move {
        if let Err(error) = load_page(&account, &session_owned, &space, epoch).await {
            eprintln!(
                "meteor: loading the rooms of {space} failed: {}",
                error.message
            );
        }
    });
    Ok(data)
}

pub async fn close_space_room_list(account: &Arc<Account>, space_id: &str) -> Result<(), HubError> {
    let Some(session) = account.session() else {
        return Ok(());
    };
    let space = parse_room(space_id)?;
    let mut lists = session.spaces.lists.lock().await;
    if let Some(list) = lists.get_mut(&space) {
        list.open_count = list.open_count.saturating_sub(1);
        if list.open_count == 0 {
            lists.remove(&space);
        }
    }
    Ok(())
}

fn not_open() -> HubError {
    HubError::not_found("Space room list is not open")
}

pub async fn paginate_space_room_list(
    account: &Arc<Account>,
    space_id: &str,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let space = parse_room(space_id)?;
    let epoch = {
        let mut lists = session.spaces.lists.lock().await;
        let list = lists.get_mut(&space).ok_or_else(not_open)?;
        if list.is_loading || matches!(list.token, PageToken::End) {
            return Ok(());
        }
        list.is_loading = true;
        publish_list(account, &session, &space, list).await;
        list.epoch
    };
    load_page(account, &session, &space, epoch).await
}

/// Clears the loaded pages and fetches the hierarchy again from the start.
pub async fn reload_space_room_list(
    account: &Arc<Account>,
    space_id: &str,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let space = parse_room(space_id)?;
    let epoch = restart_list(account, &session, &space)
        .await
        .ok_or_else(not_open)?;
    load_page(account, &session, &space, epoch).await
}

async fn restart_list(account: &Account, session: &Session, space: &RoomId) -> Option<u64> {
    let mut lists = session.spaces.lists.lock().await;
    let list = lists.get_mut(space)?;
    list.start_over(session.spaces.next_epoch());
    list.is_loading = true;
    publish_list(account, session, space, list).await;
    Some(list.epoch)
}

/// Fetches the next page of a list marked as loading. An answer to a listing
/// that was replaced meanwhile is dropped: that one has its own request out.
async fn load_page(
    account: &Account,
    session: &Session,
    space: &RoomId,
    epoch: u64,
) -> Result<(), HubError> {
    let from = {
        let lists = session.spaces.lists.lock().await;
        let list = lists.get(space).filter(|list| list.epoch == epoch);
        match list.map(|list| &list.token) {
            Some(PageToken::Next(token)) => Some(token.clone()),
            Some(_) => None,
            None => return Ok(()),
        }
    };
    let mut request = get_hierarchy::v1::Request::new(space.to_owned());
    request.max_depth = Some(uint!(1));
    request.from = from;
    let answer = session.send_until_answered(request).await;

    let mut lists = session.spaces.lists.lock().await;
    let Some(list) = lists.get_mut(space).filter(|list| list.epoch == epoch) else {
        return Ok(());
    };
    list.is_loading = false;
    let outcome = match answer {
        Ok(page) => {
            list.take_page(page, space);
            Ok(())
        }
        Err(error) => Err(error.to_hub("Failed to load the rooms of this space")),
    };
    publish_list(account, session, space, list).await;
    outcome
}

/// `/hierarchy` is no part of sync, so an open space reloads to show its new
/// children.
async fn reload_if_open(account: &Arc<Account>, session: &Arc<Session>, space: &RoomId) {
    let Some(epoch) = restart_list(account, session, space).await else {
        return;
    };
    let (account, session_owned, space) = (account.clone(), session.clone(), space.to_owned());
    account.clone().tasks().spawn(async move {
        if let Err(error) = load_page(&account, &session_owned, &space, epoch).await {
            eprintln!(
                "meteor: reloading the rooms of {space} failed: {}",
                error.message
            );
        }
    });
}

/// Joins a room or space found in a space hierarchy, knocking instead when its
/// join rule only allows asking for an invite.
pub async fn join_space_room(
    account: &Arc<Account>,
    room_id: &str,
    via: &[String],
    action: SpaceJoinActionData,
) -> Result<JoinSpaceRoomOutcomeData, HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let via: Vec<OwnedServerName> = via
        .iter()
        .filter_map(|server| ServerName::parse(server).ok())
        .collect();
    if action == SpaceJoinActionData::Unavailable {
        return Err(HubError::new(
            ErrorCode::Forbidden,
            "You need an invite to join this room",
        ));
    }
    let address = OwnedRoomOrAliasId::from(room);
    let joined = join_or_knock(account, &session, &address, via, None, action).await?;
    Ok(joined.outcome)
}

/// A new space. Its timeline is read-only for everyone but admins, as spaces
/// carry no conversation, and public spaces are world-readable so their rooms
/// can be browsed before joining.
pub struct NewSpace {
    pub name: String,
    pub topic: Option<String>,
    pub alias: Option<String>,
    pub is_public: bool,
    pub avatar_content_type: Option<String>,
    pub avatar: Vec<u8>,
}

pub async fn create_space(account: &Arc<Account>, new: NewSpace) -> Result<String, HubError> {
    let name = new.name.trim();
    if name.is_empty() {
        return Err(HubError::invalid("Space name cannot be empty"));
    }
    let session = session_of(account)?;
    let raw_failure =
        |error: serde_json::Error| HubError::invalid(format!("Invalid request: {error}"));

    let mut request = CreateRoomRequest::new();
    request.name = Some(name.to_owned());
    request.topic = trimmed_non_empty(new.topic);
    request.room_alias_name = new
        .alias
        .filter(|_| new.is_public)
        .as_deref()
        .and_then(alias_localpart);
    request.preset = Some(if new.is_public {
        RoomPreset::PublicChat
    } else {
        RoomPreset::PrivateChat
    });
    request.visibility = if new.is_public {
        Visibility::Public
    } else {
        Visibility::Private
    };
    let mut creation_content = CreationContent::new();
    creation_content.room_type = Some(RoomType::Space);
    request.creation_content = Some(Raw::new(&creation_content).map_err(raw_failure)?);
    request.power_level_content_override =
        Some(Raw::new(&space_power_levels(new.is_public)).map_err(raw_failure)?);
    if new.is_public {
        request.initial_state.push(
            InitialStateEvent::with_empty_state_key(RoomHistoryVisibilityEventContent::new(
                HistoryVisibility::WorldReadable,
            ))
            .to_raw_any(),
        );
    }
    if !new.avatar.is_empty() {
        let url = upload_avatar(
            &session,
            new.avatar_content_type.as_deref(),
            new.avatar,
            "Failed to upload the space avatar",
        )
        .await?;
        let mut avatar = RoomAvatarEventContent::new();
        avatar.url = Some(url);
        request
            .initial_state
            .push(InitialStateEvent::with_empty_state_key(avatar).to_raw_any());
    }

    let room_id = send_creation(account, &session, request, "Failed to create space").await?;
    finish_join(account, &session, &room_id).await?;
    Ok(room_id.to_string())
}

fn space_power_levels(is_public: bool) -> RoomPowerLevelsContentOverride {
    let mut power_levels = RoomPowerLevelsContentOverride::new();
    power_levels.events_default = Some(Int::from(100));
    power_levels.invite = Some(Int::from(if is_public { 0 } else { 50 }));
    power_levels
}

/// Adds joined rooms (or subspaces) to a space as `m.space.child`, and points
/// each child back with `m.space.parent` where the user may set it. A room
/// that cannot be added, even for an invalid id, does not keep the others out:
/// each child is a state event of its own, so there is nothing to roll back,
/// and the user only has to retry the ones that failed.
pub async fn add_rooms_to_space(
    account: &Arc<Account>,
    space_id: &str,
    room_ids: Vec<String>,
) -> Result<AddRoomsToSpaceData, HubError> {
    let session = session_of(account)?;
    let space = parse_room(space_id)?;
    known_membership(&session, &space).await?;

    let mut first_error: Option<HubError> = None;
    let mut added_room_ids = Vec::new();
    let mut failed_room_ids = Vec::new();
    for room_id in room_ids {
        let added = match parse_room(&room_id) {
            Ok(child) => add_child(&session, &space, &child).await,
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
    reload_if_open(account, &session, &space).await;
    Ok(AddRoomsToSpaceData {
        added_room_ids,
        failed_room_ids,
        error_code: first_error.as_ref().map(|error| error.code),
        error_details: first_error.map(|error| error.message),
    })
}

async fn add_child(session: &Session, space: &RoomId, child: &RoomId) -> Result<(), HubError> {
    known_membership(session, child).await?;
    let failure = "Failed to add the room to the space";
    let via = routing_servers(session, child).await?;
    let content = json!({ "via": via });
    send_state(
        session,
        space,
        StateEventType::SpaceChild,
        child.as_str(),
        content,
    )
    .await
    .map_err(|error: StepError| error.to_hub(failure))?;

    // The parent link is optional in the spec and the child is already listed
    // in the space, so failing to set it is not worth failing the whole add.
    let may_link = session
        .rooms
        .may_send_state(child, StateEventType::SpaceParent)
        .await
        .map_err(store_failure)?;
    if may_link {
        let via = routing_servers(session, space).await?;
        let content = json!({ "via": via });
        let linked = send_state(
            session,
            child,
            StateEventType::SpaceParent,
            space.as_str(),
            content,
        )
        .await;
        if let Err(error) = linked {
            eprintln!("meteor: pointing {child} back at {space} failed: {error}");
        }
    }
    Ok(())
}

/// Servers to route through to `room`. The own server always leads: the route
/// comes up empty while members are lazy-loaded, and a child without `via` is
/// ignored by `/hierarchy`.
async fn routing_servers(
    session: &Session,
    room_id: &RoomId,
) -> Result<Vec<OwnedServerName>, HubError> {
    let mut via = vec![own_user(session)?.server_name().to_owned()];
    let route = session.rooms.route(room_id).await.map_err(store_failure)?;
    for server in route {
        if !via.contains(&server) {
            via.push(server);
        }
    }
    Ok(via)
}

async fn leavable(session: &Session, space: &RoomId) -> Result<Vec<LeavableRoom>, HubError> {
    let below = session.rooms.rooms_below_space(space).await;
    let below = below
        .map_err(store_failure)?
        .ok_or_else(|| HubError::not_found(format!("Space {space} is not known")))?;
    session
        .rooms
        .leavable_rooms(below)
        .await
        .map_err(store_failure)
}

/// The members of `rooms`, which telling the last owner needs all of. Offline,
/// what the store has still makes a usable warning.
async fn complete_for_leaving(account: &Account, session: &Session, rooms: &[LeavableRoom]) {
    let failure = "Failed to load the members";
    for room in rooms {
        let completed =
            super::support::complete_members(account, session, &room.room.room_id, failure).await;
        if let Err(error) = completed {
            eprintln!(
                "meteor: loading the members of {} failed: {}",
                room.room.room_id, error.message
            );
        }
    }
}

/// Lists the joined rooms that `leave_space` could leave: the space itself and
/// every joined room or subspace below it, deepest first.
pub async fn leave_space_preview(
    account: &Arc<Account>,
    space_id: &str,
) -> Result<Vec<LeaveSpaceRoomData>, HubError> {
    let session = session_of(account)?;
    let space = parse_room(space_id)?;
    let rooms = leavable(&session, &space).await?;
    complete_for_leaving(account, &session, &rooms).await;
    let rooms = leavable(&session, &space).await?;
    Ok(rooms
        .into_iter()
        .map(|room| LeaveSpaceRoomData {
            is_last_owner: room.is_last_owner,
            room: known_room_data(room.room),
        })
        .collect())
}

/// Leaves the space and the selected rooms below it. Rooms are left bottom-up
/// so the space is left last and can still be retried if a room fails.
pub async fn leave_space(
    account: &Arc<Account>,
    space_id: &str,
    room_ids: Vec<String>,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let space = parse_room(space_id)?;
    let selected = rooms_to_leave(space_id, room_ids);
    let rooms = leavable(&session, &space).await?;
    let chosen = rooms
        .into_iter()
        .filter(|room| selected.contains(room.room.room_id.as_str()));
    for room in chosen {
        let failure = "Failed to leave the space";
        leave_with_predecessors(account, &session, &room.room.room_id, failure).await?;
    }
    Ok(())
}

fn rooms_to_leave(space_id: &str, selected: Vec<String>) -> BTreeSet<String> {
    let mut rooms: BTreeSet<String> = selected.into_iter().collect();
    rooms.insert(space_id.to_owned());
    rooms
}

#[cfg(test)]
#[path = "rooms_spaces_tests.rs"]
mod tests;
