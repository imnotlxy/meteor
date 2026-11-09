//! Finding rooms and people: the room directory, room addresses, the user
//! directory, joining what was found and asking to join.

use super::rooms_membership::{finish_join, leave_one, tell_membership};
use super::rooms_spaces::{join_action, join_rule_data, membership_data};
use super::support::{complete_members, known_membership, parse_room, session_of, store_failure};
use crate::accounts::Account;
use crate::runtime::Session;
use futures_util::future::join_all;
use meteor_dto::{
    DirectChatUserData, DiscoverRoomData, HubError, JoinSpaceRoomOutcomeData, KnockOutcomeData,
    OwnMembershipData, RoomPermalinkData, SpaceJoinActionData, SpaceJoinRuleData,
    SpaceRoomMembershipData,
};
use meteor_net::{NetError, RetryWatch, SendOptions};
use meteor_rules::text::trimmed_non_empty;
use ruma::{
    OwnedRoomId, OwnedRoomOrAliasId, OwnedServerName, OwnedUserId, RoomAliasId, RoomId,
    RoomOrAliasId, ServerName, UInt, UserId,
    api::{
        client::{
            alias::get_alias,
            directory::get_public_rooms_filtered::v3::Request as PublicRoomsRequest,
            knock::knock_room,
            membership::join_room_by_id_or_alias,
            profile::{AvatarUrl, DisplayName, get_profile::v3::Request as ProfileRequest},
            room::get_summary,
            state::get_state_events,
            user_directory::search_users::v3::Request as UserSearchRequest,
        },
        error::ErrorKind,
    },
    directory::{Filter, PublicRoomsChunk, RoomTypeFilter},
    events::{AnyStateEvent, room::member::MembershipState},
    room::{JoinRuleKind, JoinRuleSummary, RoomSummary, RoomType},
    serde::Raw,
};
use std::sync::Arc;
use std::time::Duration;

/// How long an exact lookup holds back what was typed: past it the bare
/// address is offered, which can be joined all the same.
const INTERACTIVE_DEADLINE: Duration = Duration::from_secs(8);

/// One attempt of a directory search, so that a connection left hanging by an
/// outage is soon replaced by the next attempt.
const SEARCH_ATTEMPT_TIMEOUT: Duration = Duration::from_secs(5);

const DIRECTORY_PAGE_SIZE: u32 = 20;
const USER_SEARCH_LIMIT: u32 = 20;
const SEARCH_ALIAS_PAGE_SIZE: u32 = 20;
const SEARCH_ID_PAGE_SIZE: u32 = 100;

/// Searches the room directory. With `spaces_only`, entries are limited to
/// spaces. An entered room address is looked up separately by
/// [`lookup_room_address`], so neither request holds back the other.
pub async fn discover_rooms(
    account: &Arc<Account>,
    homeserver: &str,
    query: &str,
    spaces_only: bool,
    watch: &RetryWatch,
) -> Result<Vec<DiscoverRoomData>, HubError> {
    let session = session_of(account)?;
    let mut request = PublicRoomsRequest::new();
    let directory_server = parse_directory_server(homeserver);
    request.server = directory_server.clone();
    request.limit = Some(UInt::from(DIRECTORY_PAGE_SIZE));
    request.filter = directory_filter(query, spaces_only);
    let response = session
        .send_watched(request, SEARCH_ATTEMPT_TIMEOUT, watch)
        .await
        .map_err(|error| error.to_hub("Failed to search the room directory"))?;

    // Not every server honours `room_types`, so the filter is applied here too.
    let mut rooms: Vec<_> = response
        .chunk
        .iter()
        .map(|room| public_room_data(room, directory_server.as_deref()))
        .filter(|room| room.is_space || !spaces_only)
        .collect();
    mark_memberships(&session, &mut rooms).await?;
    Ok(rooms)
}

/// Resolves a query that is a room address or ID, so rooms missing from the
/// directory, or behind a failing directory, can be joined too. Returns
/// `None` for any other query. `via` names servers that know the room, as a
/// permalink to it does.
pub async fn lookup_room_address(
    account: &Arc<Account>,
    query: &str,
    via: &[String],
) -> Result<Option<DiscoverRoomData>, HubError> {
    lookup_room_address_within(account, query, via, INTERACTIVE_DEADLINE).await
}

async fn lookup_room_address_within(
    account: &Arc<Account>,
    query: &str,
    via: &[String],
    deadline: Duration,
) -> Result<Option<DiscoverRoomData>, HubError> {
    let Ok(address) = RoomOrAliasId::parse(query.trim()) else {
        return Ok(None);
    };
    let session = session_of(account)?;
    // An alias of a joined room is matched locally, so links to joined rooms
    // open offline and without a directory request.
    let known = match <&RoomAliasId>::try_from(&*address) {
        Ok(alias) => session
            .rooms
            .joined_room_with_alias(alias)
            .await
            .map_err(store_failure)?,
        Err(_) => None,
    };
    let address = known.map_or(address, OwnedRoomOrAliasId::from);
    let previewing = preview_of(&session, &address, via);
    let preview = tokio::time::timeout(deadline, previewing)
        .await
        .ok()
        .flatten();
    // Joining needs only the address, so it stays offered even when the room
    // cannot be previewed (offline, private, or another server's failure).
    let mut room = [preview.unwrap_or_else(|| bare_address_room(&address, via))];
    mark_memberships(&session, &mut room).await?;
    let [room] = room;
    Ok(Some(room))
}

fn bare_address_room(address: &RoomOrAliasId, via: &[String]) -> DiscoverRoomData {
    DiscoverRoomData {
        room_id: if address.is_room_id() {
            address.to_string()
        } else {
            String::new()
        },
        name: address.to_string(),
        alias: address.to_string(),
        avatar_url: None,
        is_space: false,
        membership: SpaceRoomMembershipData::None,
        join_rule: SpaceJoinRuleData::Unknown,
        join_action: SpaceJoinActionData::Join,
        via: via.to_vec(),
    }
}

/// The servers to ask about `address`: those a link named, then the one in
/// the address itself.
pub(super) fn routing_servers(address: &RoomOrAliasId, via: &[String]) -> Vec<OwnedServerName> {
    let mut servers: Vec<OwnedServerName> = via
        .iter()
        .filter_map(|server| ServerName::parse(server).ok())
        .collect();
    if let Some(server) = address.server_name()
        && !servers.iter().any(|known| known == server)
    {
        servers.push(server.to_owned());
    }
    servers
}

/// The store's record wins over what a directory or preview said, since sync
/// keeps it current.
async fn mark_memberships(
    session: &Session,
    rooms: &mut [DiscoverRoomData],
) -> Result<(), HubError> {
    let ids = rooms
        .iter()
        .filter_map(|room| RoomId::parse(&room.room_id).ok())
        .collect();
    let known = session
        .rooms
        .memberships(ids)
        .await
        .map_err(store_failure)?;
    for room in rooms {
        let membership = RoomId::parse(&room.room_id)
            .ok()
            .and_then(|room_id| known.get(&room_id));
        if let Some(membership) = membership {
            room.membership = membership_data(Some(membership));
        }
    }
    Ok(())
}

/// What is known of a room the user is not in.
struct RoomPreview {
    room_id: OwnedRoomId,
    canonical_alias: Option<String>,
    name: Option<String>,
    avatar_url: Option<String>,
    is_space: bool,
    join_rule: SpaceJoinRuleData,
    /// Only `/summary` tells it, which lets a link to a room joined elsewhere
    /// open before sync has brought the room in.
    membership: Option<MembershipState>,
}

impl RoomPreview {
    fn from_summary(summary: &RoomSummary, membership: Option<MembershipState>) -> Self {
        Self {
            room_id: summary.room_id.clone(),
            canonical_alias: summary.canonical_alias.as_ref().map(ToString::to_string),
            name: summary.name.clone(),
            avatar_url: summary.avatar_url.as_ref().map(ToString::to_string),
            is_space: summary.room_type == Some(RoomType::Space),
            join_rule: join_rule_data(&summary.join_rule),
            membership,
        }
    }

    fn from_directory(room: &PublicRoomsChunk) -> Self {
        Self {
            room_id: room.room_id.clone(),
            canonical_alias: room.canonical_alias.as_ref().map(ToString::to_string),
            name: room.name.clone(),
            avatar_url: room.avatar_url.as_ref().map(ToString::to_string),
            is_space: room.room_type == Some(RoomType::Space),
            join_rule: directory_join_rule(&room.join_rule),
            membership: None,
        }
    }

    fn from_state(room_id: OwnedRoomId, state: Vec<Raw<AnyStateEvent>>) -> Self {
        let mut preview = Self {
            room_id,
            canonical_alias: None,
            name: None,
            avatar_url: None,
            is_space: false,
            join_rule: SpaceJoinRuleData::Unknown,
            membership: None,
        };
        for event in state.iter().filter_map(|event| event.deserialize().ok()) {
            preview.take_in(&event);
        }
        preview
    }

    fn take_in(&mut self, event: &AnyStateEvent) {
        match event {
            AnyStateEvent::RoomName(event) => {
                self.name = event.as_original().map(|event| event.content.name.clone());
            }
            AnyStateEvent::RoomCanonicalAlias(event) => {
                self.canonical_alias = event
                    .as_original()
                    .and_then(|event| event.content.alias.as_ref())
                    .map(ToString::to_string);
            }
            AnyStateEvent::RoomAvatar(event) => {
                self.avatar_url = event
                    .as_original()
                    .and_then(|event| event.content.url.as_ref())
                    .map(ToString::to_string);
            }
            AnyStateEvent::RoomCreate(event) => {
                self.is_space = event
                    .as_original()
                    .is_some_and(|event| event.content.room_type == Some(RoomType::Space));
            }
            AnyStateEvent::RoomJoinRules(event) => {
                if let Some(event) = event.as_original() {
                    let summary = JoinRuleSummary::from(event.content.join_rule.clone());
                    self.join_rule = join_rule_data(&summary);
                }
            }
            _ => {}
        }
    }

    fn into_data(self, address: &RoomOrAliasId, via: &[String]) -> DiscoverRoomData {
        let alias = self.canonical_alias.unwrap_or_else(|| address.to_string());
        DiscoverRoomData {
            room_id: self.room_id.to_string(),
            name: self.name.unwrap_or_else(|| alias.clone()),
            alias,
            avatar_url: self.avatar_url,
            is_space: self.is_space,
            membership: membership_data(self.membership.as_ref()),
            join_rule: self.join_rule,
            join_action: join_action(self.join_rule),
            via: via.to_vec(),
        }
    }
}

/// What can be told of the room at `address`. A joined room is told by the
/// store, which sync keeps current; for anything else what the store has may
/// be long out of date, so it is the last thing to go by, after each way of
/// asking a server in turn.
async fn preview_of(
    session: &Session,
    address: &RoomOrAliasId,
    via: &[String],
) -> Option<DiscoverRoomData> {
    let room_id = match <&RoomId>::try_from(address) {
        Ok(room_id) => room_id.to_owned(),
        Err(alias) => {
            let request = get_alias::v3::Request::new(alias.to_owned());
            session.send_until_answered(request).await.ok()?.room_id
        }
    };
    let known = session.rooms.known_room(&room_id, 0).await.ok().flatten();
    if let Some(known) = &known
        && matches!(
            known.membership,
            MembershipState::Join | MembershipState::Ban
        )
    {
        return Some(known_preview(known).into_data(address, via));
    }
    let servers = routing_servers(address, via);
    let preview = match summary_preview(session, address, &servers).await {
        Some(preview) => Some(preview),
        None => match directory_preview(session, &room_id, address, &servers).await {
            Some(preview) => Some(preview),
            None => state_preview(session, &room_id).await,
        },
    };
    preview
        .or_else(|| known.as_ref().map(known_preview))
        .map(|preview| preview.into_data(address, via))
}

fn known_preview(room: &crate::rooms::KnownRoom) -> RoomPreview {
    RoomPreview {
        room_id: room.room_id.clone(),
        canonical_alias: room.canonical_alias.as_ref().map(ToString::to_string),
        name: Some(room.display_name.clone()),
        avatar_url: room.avatar.as_ref().map(ToString::to_string),
        is_space: room.is_space,
        join_rule: room
            .join_rule
            .clone()
            .map_or(SpaceJoinRuleData::Unknown, |rule| {
                join_rule_data(&JoinRuleSummary::from(rule))
            }),
        membership: Some(room.membership.clone()),
    }
}

async fn summary_preview(
    session: &Session,
    address: &RoomOrAliasId,
    servers: &[OwnedServerName],
) -> Option<RoomPreview> {
    let mut via = servers.to_vec();
    if via.is_empty() {
        via.push(session.crypto.machine().user_id().server_name().to_owned());
    }
    let request = get_summary::v1::Request::new(address.to_owned(), via);
    let response = session.send_until_answered(request).await.ok()?;
    Some(RoomPreview::from_summary(
        &response.summary,
        response.membership,
    ))
}

/// An alias can be searched for. A room ID can't, so all there is to do then
/// is to look through the first rooms of the directory.
async fn directory_preview(
    session: &Session,
    room_id: &RoomId,
    address: &RoomOrAliasId,
    servers: &[OwnedServerName],
) -> Option<RoomPreview> {
    let search_term = address
        .is_room_alias_id()
        .then(|| address.as_str()[1..].to_owned());
    let page_size = if search_term.is_some() {
        SEARCH_ALIAS_PAGE_SIZE
    } else {
        SEARCH_ID_PAGE_SIZE
    };
    let directories = if servers.is_empty() {
        vec![None]
    } else {
        servers.iter().cloned().map(Some).collect()
    };
    let searches = directories.into_iter().map(|server| {
        let mut request = PublicRoomsRequest::new();
        request.server = server;
        request.limit = Some(UInt::from(page_size));
        request.filter.generic_search_term = search_term.clone();
        session.send_until_answered(request)
    });
    join_all(searches)
        .await
        .into_iter()
        .flatten()
        .flat_map(|response| response.chunk)
        .find(|room| room.room_id == room_id)
        .map(|room| RoomPreview::from_directory(&room))
}

/// Works for rooms the user was in and world-readable ones.
async fn state_preview(session: &Session, room_id: &RoomId) -> Option<RoomPreview> {
    let request = get_state_events::v3::Request::new(room_id.to_owned());
    let response = session.send_until_answered(request).await.ok()?;
    Some(RoomPreview::from_state(
        room_id.to_owned(),
        response.room_state,
    ))
}

async fn send_join(
    session: &Session,
    address: &RoomOrAliasId,
    via: Vec<OwnedServerName>,
) -> Result<OwnedRoomId, NetError> {
    let mut request = join_room_by_id_or_alias::v3::Request::new(address.to_owned());
    request.via = via;
    Ok(session.send_until_answered(request).await?.room_id)
}

pub async fn join_discovered_room(
    account: &Arc<Account>,
    room_id_or_alias: &str,
    via: &[String],
) -> Result<String, HubError> {
    let session = session_of(account)?;
    let address = parse_address(room_id_or_alias)?;
    let servers = routing_servers(&address, via);
    let room_id = send_join(&session, &address, servers)
        .await
        .map_err(|error| error.to_hub("Failed to join room"))?;
    finish_join(account, &session, &room_id).await?;
    Ok(room_id.to_string())
}

fn parse_address(address: &str) -> Result<OwnedRoomOrAliasId, HubError> {
    RoomOrAliasId::parse(address.trim())
        .map_err(|error| HubError::invalid(format!("Invalid room identifier: {error}")))
}

/// Asks to join a room that only lets people in on request, with an optional
/// note for the members who answer. With [`SpaceJoinActionData::JoinOrKnock`]
/// joining is tried first, since members of the allowed spaces need no
/// invite.
pub async fn knock_discovered_room(
    account: &Arc<Account>,
    room_id_or_alias: &str,
    via: &[String],
    reason: Option<String>,
    action: SpaceJoinActionData,
) -> Result<KnockOutcomeData, HubError> {
    let session = session_of(account)?;
    let address = parse_address(room_id_or_alias)?;
    let servers = routing_servers(&address, via);
    let action = match action {
        SpaceJoinActionData::JoinOrKnock => SpaceJoinActionData::JoinOrKnock,
        _ => SpaceJoinActionData::Knock,
    };
    join_or_knock(account, &session, &address, servers, reason, action).await
}

/// Takes the way into a room that `action` says.
pub(super) async fn join_or_knock(
    account: &Account,
    session: &Session,
    address: &RoomOrAliasId,
    via: Vec<OwnedServerName>,
    reason: Option<String>,
    action: SpaceJoinActionData,
) -> Result<KnockOutcomeData, HubError> {
    if matches!(
        action,
        SpaceJoinActionData::Join | SpaceJoinActionData::JoinOrKnock
    ) {
        match send_join(session, address, via.clone()).await {
            Ok(room_id) => {
                finish_join(account, session, &room_id).await?;
                return Ok(KnockOutcomeData {
                    room_id: room_id.to_string(),
                    outcome: JoinSpaceRoomOutcomeData::Joined,
                });
            }
            Err(error) if action == SpaceJoinActionData::Join || !is_join_refusal(&error) => {
                return Err(error.to_hub("Failed to join"));
            }
            Err(_) => {}
        }
    }
    let mut request = knock_room::v3::Request::new(address.to_owned());
    request.via = via;
    request.reason = trimmed_non_empty(reason);
    let room_id = session
        .send_until_answered(request)
        .await
        .map_err(|error| error.to_hub("Failed to request to join"))?
        .room_id;
    session
        .rooms
        .mark_knocked(&room_id)
        .await
        .map_err(store_failure)?;
    tell_membership(account, &room_id, SpaceRoomMembershipData::Knocked);
    Ok(KnockOutcomeData {
        room_id: room_id.to_string(),
        outcome: JoinSpaceRoomOutcomeData::Knocked,
    })
}

/// Whether the homeserver turned the join down because the user does not
/// meet the room's conditions, which a request to join can still get past.
/// Any other failure, such as a lost connection, is reported as it is: the
/// join may even have gone through.
fn is_join_refusal(error: &NetError) -> bool {
    matches!(
        error.api_kind(),
        Some(
            ErrorKind::Forbidden | ErrorKind::UnableToAuthorizeJoin | ErrorKind::UnableToGrantJoin
        )
    )
}

/// Withdraws a pending request to join, which leaves the room.
pub async fn retract_knock(account: &Arc<Account>, room_id: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let known = session
        .rooms
        .membership(room.clone())
        .await
        .map_err(store_failure)?;
    let membership = match known {
        Some(membership) => membership,
        None => membership_on_the_server(&session, &room).await?,
    };
    if membership != MembershipState::Knock {
        return Err(HubError::invalid(format!(
            "The membership in room {room} is {membership}, not knock"
        )));
    }
    leave_one(account, &session, &room, &MembershipState::Knock)
        .await
        .map_err(|error| error.to_hub("Failed to withdraw the request to join"))
}

/// A request sent from another device shows in `/summary` before sync brings
/// the room. Leaving takes back whatever membership there is, so the own
/// server is asked first that it is still a request and not, say, a join
/// made elsewhere since.
async fn membership_on_the_server(
    session: &Session,
    room: &RoomId,
) -> Result<MembershipState, HubError> {
    let own_server = session.crypto.machine().user_id().server_name().to_owned();
    let request = get_summary::v1::Request::new(room.to_owned().into(), vec![own_server]);
    let response = session
        .send_until_answered(request)
        .await
        .map_err(|error| error.to_hub("Failed to withdraw the request to join"))?;
    Ok(response.membership.unwrap_or(MembershipState::Leave))
}

/// The user's own membership of the room now, which `own_membership_changed`
/// keeps current from then on; `None` for a room the account does not know.
pub async fn own_membership(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<OwnMembershipData, HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let membership = session
        .rooms
        .membership(room)
        .await
        .map_err(store_failure)?;
    Ok(OwnMembershipData {
        room_id: room_id.to_owned(),
        membership: membership_data(membership.as_ref()),
    })
}

/// Searches the user directory. An entered full user ID is looked up
/// separately by [`lookup_direct_chat_user`], so neither request holds back
/// the other.
pub async fn search_direct_chat_users(
    account: &Arc<Account>,
    query: &str,
    watch: &RetryWatch,
) -> Result<Vec<DirectChatUserData>, HubError> {
    let query = query.trim();
    if query.is_empty() {
        return Ok(Vec::new());
    }
    let session = session_of(account)?;
    let mut request = UserSearchRequest::new(query.to_owned());
    request.limit = UInt::from(USER_SEARCH_LIMIT);
    let response = session
        .send_watched(request, SEARCH_ATTEMPT_TIMEOUT, watch)
        .await
        .map_err(|error| error.to_hub("Failed to search the user directory"))?;
    Ok(response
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
        .collect())
}

/// Offers a query that is a full user ID on its own, so a chat can be
/// started with someone the directory does not list, or while the directory
/// search fails. Returns `None` for any other query.
pub async fn lookup_direct_chat_user(
    account: &Arc<Account>,
    query: &str,
) -> Result<Option<DirectChatUserData>, HubError> {
    lookup_direct_chat_user_within(account, query, INTERACTIVE_DEADLINE).await
}

async fn lookup_direct_chat_user_within(
    account: &Arc<Account>,
    query: &str,
    deadline: Duration,
) -> Result<Option<DirectChatUserData>, HubError> {
    let Ok(user_id) = UserId::parse(query.trim()) else {
        return Ok(None);
    };
    let session = session_of(account)?;
    Ok(Some(direct_chat_user(&session, user_id, deadline).await))
}

/// Profiles can be hidden (403/404) or unreachable, which must not stop
/// anyone from starting a chat with a known user ID.
async fn direct_chat_user(
    session: &Session,
    user_id: OwnedUserId,
    deadline: Duration,
) -> DirectChatUserData {
    let request = ProfileRequest::new(user_id.clone());
    let options = SendOptions::until_cancelled().with_forced_auth();
    let answer = tokio::time::timeout(deadline, session.net.send_with(request, options)).await;
    let profile = answer.ok().and_then(Result::ok);
    let mxid = user_id.to_string();
    let display_name = profile
        .as_ref()
        .and_then(|profile| profile.get_static::<DisplayName>().ok().flatten())
        .unwrap_or_else(|| mxid.clone());
    let avatar_url = profile
        .as_ref()
        .and_then(|profile| profile.get_static::<AvatarUrl>().ok().flatten())
        .map(|url| url.to_string());
    DirectChatUserData {
        display_name,
        mxid,
        avatar_url,
    }
}

/// The alias to prefer for links to the room, and the servers that route its
/// ID.
pub async fn room_permalink(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<RoomPermalinkData, HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    known_membership(&session, &room).await?;
    // Lazy loading leaves only the members seen in the timeline, which would
    // route through whichever servers spoke last. Offline, those still make a
    // usable link.
    let completed = complete_members(account, &session, &room, "Failed to load members").await;
    if let Err(error) = completed {
        eprintln!(
            "meteor: loading members for a room link failed: {}",
            error.message
        );
    }
    let via = session.rooms.route(&room).await.map_err(store_failure)?;
    let aliases = session.rooms.aliases(&room).await.map_err(store_failure)?;
    Ok(RoomPermalinkData {
        room_id: room.to_string(),
        alias: aliases.first().map(ToString::to_string),
        via: via.iter().map(ToString::to_string).collect(),
    })
}

fn parse_directory_server(homeserver: &str) -> Option<OwnedServerName> {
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

fn directory_filter(query: &str, spaces_only: bool) -> Filter {
    let mut filter = Filter::new();
    filter.generic_search_term = Some(query.trim())
        .filter(|query| !query.is_empty())
        .map(ToOwned::to_owned);
    if spaces_only {
        filter.room_types = vec![RoomTypeFilter::Space];
    }
    filter
}

/// `directory_server` is the other server whose directory listed `room`, if
/// any; the user's own server needs no naming.
fn public_room_data(
    room: &PublicRoomsChunk,
    directory_server: Option<&ServerName>,
) -> DiscoverRoomData {
    let alias = room
        .canonical_alias
        .as_ref()
        .map(ToString::to_string)
        .unwrap_or_else(|| room.room_id.to_string());
    let name = room.name.clone().unwrap_or_else(|| alias.clone());
    let join_rule = directory_join_rule(&room.join_rule);
    DiscoverRoomData {
        room_id: room.room_id.to_string(),
        name,
        alias,
        avatar_url: room.avatar_url.as_ref().map(ToString::to_string),
        is_space: room.room_type == Some(RoomType::Space),
        membership: SpaceRoomMembershipData::None,
        join_rule,
        join_action: join_action(join_rule),
        via: directory_server
            .map(ToString::to_string)
            .into_iter()
            .collect(),
    }
}

fn directory_join_rule(join_rule: &JoinRuleKind) -> SpaceJoinRuleData {
    match join_rule {
        JoinRuleKind::Public => SpaceJoinRuleData::Public,
        JoinRuleKind::Invite => SpaceJoinRuleData::Invite,
        JoinRuleKind::Knock => SpaceJoinRuleData::Knock,
        JoinRuleKind::Restricted => SpaceJoinRuleData::Restricted,
        JoinRuleKind::KnockRestricted => SpaceJoinRuleData::KnockRestricted,
        JoinRuleKind::Private => SpaceJoinRuleData::Private,
        _ => SpaceJoinRuleData::Unknown,
    }
}

#[cfg(test)]
#[path = "rooms_discovery_tests.rs"]
mod tests;
