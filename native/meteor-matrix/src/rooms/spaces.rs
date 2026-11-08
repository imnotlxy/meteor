//! Spaces as the store knows them: which rooms are the top of the tree, and
//! what is below a space.

use super::{RoomsModel, media_previews, name, state};
use meteor_store::{ReadTx, StoreError};
use ruma::{
    Int, OwnedMxcUri, OwnedRoomAliasId, OwnedRoomId, OwnedUserId, RoomId, UserId,
    events::{
        RoomAccountDataEventType, StateEventType,
        room::{
            join_rules::{JoinRule, RoomJoinRulesEventContent},
            member::MembershipState,
            power_levels::UserPowerLevel,
            topic::RoomTopicEventContent,
        },
        space::{child::SpaceChildEventContent, parent::SpaceParentEventContent},
        space_order::SpaceOrderEventContent,
    },
    room::RoomType,
};
use std::{
    cmp::Ordering,
    collections::{BTreeMap, BTreeSet},
};

/// A room the store has, in the terms of a space listing it.
#[derive(Clone, Debug, PartialEq)]
pub struct KnownRoom {
    pub room_id: OwnedRoomId,
    pub display_name: String,
    pub canonical_alias: Option<OwnedRoomAliasId>,
    pub topic: Option<String>,
    pub avatar: Option<OwnedMxcUri>,
    pub is_space: bool,
    pub joined_count: u64,
    pub children_count: u64,
    pub membership: MembershipState,
    pub join_rule: Option<JoinRule>,
    pub is_outdated_version: bool,
}

/// The parents and children among the rooms, kept free of circles, which
/// nothing stops state events from forming.
#[derive(Default)]
struct SpaceGraph {
    parents: BTreeMap<OwnedRoomId, BTreeSet<OwnedRoomId>>,
    children: BTreeMap<OwnedRoomId, BTreeSet<OwnedRoomId>>,
}

impl SpaceGraph {
    fn add_node(&mut self, room_id: OwnedRoomId) {
        self.parents.entry(room_id.clone()).or_default();
        self.children.entry(room_id).or_default();
    }

    fn add_edge(&mut self, parent: OwnedRoomId, child: OwnedRoomId) {
        self.add_node(parent.clone());
        self.add_node(child.clone());
        self.children
            .entry(parent.clone())
            .or_default()
            .insert(child.clone());
        self.parents.entry(child).or_default().insert(parent);
    }

    fn remove_edge(&mut self, parent: &RoomId, child: &RoomId) {
        if let Some(children) = self.children.get_mut(parent) {
            children.remove(child);
        }
        if let Some(parents) = self.parents.get_mut(child) {
            parents.remove(parent);
        }
    }

    fn remove_circles(&mut self) {
        let mut visited = BTreeSet::new();
        let mut path = BTreeSet::new();
        let mut closing = Vec::new();
        for room_id in self.children.keys() {
            self.find_circles(room_id, &mut visited, &mut path, &mut closing);
        }
        for (parent, child) in closing {
            self.remove_edge(&parent, &child);
        }
    }

    fn find_circles(
        &self,
        room_id: &OwnedRoomId,
        visited: &mut BTreeSet<OwnedRoomId>,
        path: &mut BTreeSet<OwnedRoomId>,
        closing: &mut Vec<(OwnedRoomId, OwnedRoomId)>,
    ) {
        if !visited.insert(room_id.clone()) {
            return;
        }
        path.insert(room_id.clone());
        for child in self.children.get(room_id).into_iter().flatten() {
            if path.contains(child) {
                closing.push((room_id.clone(), child.clone()));
            } else {
                self.find_circles(child, visited, path, closing);
            }
        }
        path.remove(room_id);
    }

    fn is_root(&self, room_id: &RoomId) -> bool {
        self.parents.get(room_id).is_some_and(BTreeSet::is_empty)
    }

    fn children_count(&self, room_id: &RoomId) -> u64 {
        self.children
            .get(room_id)
            .map_or(0, |children| children.len() as u64)
    }

    /// The room and what is below it, each after everything below it.
    fn bottom_up(&self, room_id: &RoomId) -> Vec<OwnedRoomId> {
        let mut stack = vec![room_id.to_owned()];
        let mut top_down = Vec::new();
        while let Some(room_id) = stack.pop() {
            stack.extend(self.children.get(&room_id).into_iter().flatten().cloned());
            top_down.push(room_id);
        }
        top_down.reverse();
        top_down
    }
}

fn joined_spaces(tx: &ReadTx<'_>) -> Result<Vec<OwnedRoomId>, StoreError> {
    let joined = tx
        .rooms()?
        .into_iter()
        .filter(|room| room.is_space && room.membership == MembershipState::Join);
    Ok(joined.map(|room| room.room_id).collect())
}

fn space_graph(tx: &ReadTx<'_>, spaces: &[OwnedRoomId]) -> Result<SpaceGraph, StoreError> {
    let joined: BTreeSet<&OwnedRoomId> = spaces.iter().collect();
    let mut graph = SpaceGraph::default();
    for space in spaces {
        graph.add_node(space.clone());
        for row in tx.state_events_of_type(space, &StateEventType::SpaceParent)? {
            let parent = RoomId::parse(&row.state_key).ok();
            let valid = row.raw.get_field::<SpaceParentEventContent>("content");
            if let (Some(parent), Ok(Some(_))) = (parent, valid)
                && joined.contains(&parent)
            {
                graph.add_edge(parent, space.clone());
            }
        }
        for row in tx.state_events_of_type(space, &StateEventType::SpaceChild)? {
            let child = RoomId::parse(&row.state_key).ok();
            let valid = row.raw.get_field::<SpaceChildEventContent>("content");
            if let (Some(child), Ok(Some(_))) = (child, valid) {
                graph.add_edge(space.clone(), child);
            }
        }
    }
    graph.remove_circles();
    Ok(graph)
}

fn space_order(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<Option<String>, StoreError> {
    let event_type = RoomAccountDataEventType::from("org.matrix.msc3230.space_order");
    let stored = tx.room_account_data(room_id, &event_type)?;
    let content = stored.and_then(|raw| {
        raw.get_field::<SpaceOrderEventContent>("content")
            .ok()
            .flatten()
    });
    Ok(content.map(|content| content.order.to_string()))
}

fn by_order(a: (&RoomId, Option<&str>), b: (&RoomId, Option<&str>)) -> Ordering {
    match (a.1, b.1) {
        (Some(a_order), Some(b_order)) => a_order.cmp(b_order).then(a.0.cmp(b.0)),
        (Some(_), None) => Ordering::Less,
        (None, Some(_)) => Ordering::Greater,
        (None, None) => a.0.cmp(b.0),
    }
}

fn known_room(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    own_user: &UserId,
    children_count: u64,
) -> Result<Option<KnownRoom>, StoreError> {
    let Some(room) = tx.room(room_id)? else {
        return Ok(None);
    };
    let view = state::RoomStateView::read(tx, room_id, &room.membership)?;
    let topic =
        state::content::<RoomTopicEventContent>(tx, room_id, &StateEventType::RoomTopic, "")?;
    let join_rules = state::content::<RoomJoinRulesEventContent>(
        tx,
        room_id,
        &StateEventType::RoomJoinRules,
        "",
    )?;
    let successor = super::upgrades::successor_of(&view);
    let successor_membership = match successor {
        Some(successor) => tx.room(&successor)?.map(|room| room.membership),
        None => None,
    };
    let links = super::upgrades::links(&view, &room.membership, successor_membership.as_ref());
    let hides_avatar = room.membership == MembershipState::Invite
        && media_previews::hides_invite_avatar(tx, room_id, media_previews::global(tx)?)?;
    Ok(Some(KnownRoom {
        display_name: name::display_name(tx, &room, &view, own_user)?,
        canonical_alias: view
            .canonical_alias
            .as_ref()
            .and_then(|content| content.alias.clone()),
        topic: topic.map(|content| content.topic),
        avatar: room.avatar.clone().filter(|_| !hides_avatar),
        is_space: view
            .create
            .as_ref()
            .and_then(|create| create.room_type.as_ref())
            == Some(&RoomType::Space),
        joined_count: room.joined_count,
        children_count,
        join_rule: join_rules.map(|content| content.join_rule),
        is_outdated_version: links.is_outdated_version,
        room_id: room.room_id,
        membership: room.membership,
    }))
}

/// One room to leave along with a space.
#[derive(Clone, Debug)]
pub struct LeavableRoom {
    pub room: KnownRoom,
    pub is_last_owner: bool,
}

/// Admins, or in a room whose creators outrank everyone those with the level
/// that ranks above the rest, and the creators.
fn is_owner(level: UserPowerLevel, creators_rank_above: bool) -> bool {
    match level {
        UserPowerLevel::Int(level) if creators_rank_above => level >= Int::from(150),
        UserPowerLevel::Int(level) => level >= Int::from(100),
        _ => true,
    }
}

fn is_last_owner(tx: &ReadTx<'_>, room_id: &RoomId, own_user: &UserId) -> Result<bool, StoreError> {
    let power_levels = state::power_levels(tx, room_id)?;
    let creators_rank_above = power_levels.rules.privileged_creators.is_some();
    let joined_owners: Vec<OwnedUserId> = tx
        .members(room_id)?
        .into_iter()
        .filter(|member| member.membership == MembershipState::Join)
        .filter(|member| is_owner(power_levels.for_user(&member.user_id), creators_rank_above))
        .map(|member| member.user_id)
        .collect();
    Ok(matches!(joined_owners.as_slice(), [only] if only == own_user))
}

impl RoomsModel {
    /// The joined spaces no joined space has below it.
    pub async fn top_level_spaces(&self) -> Result<Vec<KnownRoom>, StoreError> {
        let own_user = self.user_id.clone();
        self.store
            .read(move |tx| {
                let spaces = joined_spaces(tx)?;
                let graph = space_graph(tx, &spaces)?;
                let mut roots = Vec::new();
                for space in spaces.into_iter().filter(|space| graph.is_root(space)) {
                    let order = space_order(tx, &space)?;
                    roots.push((space, order));
                }
                roots.sort_by(|a, b| by_order((&a.0, a.1.as_deref()), (&b.0, b.1.as_deref())));
                let mut top_level = Vec::with_capacity(roots.len());
                for (space, _) in roots {
                    let children = graph.children_count(&space);
                    top_level.extend(known_room(tx, &space, &own_user, children)?);
                }
                Ok(top_level)
            })
            .await
    }

    /// Whether a space is among the rooms.
    pub async fn any_space(&self, rooms: BTreeSet<OwnedRoomId>) -> Result<bool, StoreError> {
        self.store
            .read(move |tx| {
                for room_id in &rooms {
                    if tx.room(room_id)?.is_some_and(|room| room.is_space) {
                        return Ok(true);
                    }
                }
                Ok(false)
            })
            .await
    }

    pub async fn known_room(
        &self,
        room_id: &RoomId,
        children_count: u64,
    ) -> Result<Option<KnownRoom>, StoreError> {
        let own_user = self.user_id.clone();
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| known_room(tx, &room_id, &own_user, children_count))
            .await
    }

    /// The rooms of `rooms` the store has, for rooms a server named.
    pub async fn known_rooms(
        &self,
        rooms: Vec<OwnedRoomId>,
    ) -> Result<BTreeMap<OwnedRoomId, KnownRoom>, StoreError> {
        let own_user = self.user_id.clone();
        self.store
            .read(move |tx| {
                let mut known = BTreeMap::new();
                for room_id in rooms {
                    if let Some(room) = known_room(tx, &room_id, &own_user, 0)? {
                        known.insert(room_id, room);
                    }
                }
                Ok(known)
            })
            .await
    }

    /// Whether the rooms are among those the user could leave a space with,
    /// as far as the store knows the space: `None` for one it doesn't.
    pub async fn rooms_below_space(
        &self,
        space_id: &RoomId,
    ) -> Result<Option<Vec<OwnedRoomId>>, StoreError> {
        let space_id = space_id.to_owned();
        self.store
            .read(move |tx| {
                let spaces = joined_spaces(tx)?;
                if !spaces.contains(&space_id) {
                    return Ok(None);
                }
                let graph = space_graph(tx, &spaces)?;
                Ok(Some(graph.bottom_up(&space_id)))
            })
            .await
    }

    /// Those of `rooms` the user is joined to, with what leaving them means.
    pub async fn leavable_rooms(
        &self,
        rooms: Vec<OwnedRoomId>,
    ) -> Result<Vec<LeavableRoom>, StoreError> {
        let own_user = self.user_id.clone();
        self.store
            .read(move |tx| {
                let mut leavable = Vec::new();
                for room_id in rooms {
                    let Some(room) = known_room(tx, &room_id, &own_user, 0)? else {
                        continue;
                    };
                    if room.membership != MembershipState::Join {
                        continue;
                    }
                    leavable.push(LeavableRoom {
                        is_last_owner: is_last_owner(tx, &room_id, &own_user)?,
                        room,
                    });
                }
                Ok(leavable)
            })
            .await
    }
}
