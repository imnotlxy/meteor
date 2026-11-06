//! Room upgrades: which version of a room the list stands by.

use super::state::RoomStateView;
use meteor_dto::{RoomPredecessorData, RoomSuccessorData};
use meteor_store::{ReadTx, StoreError};
use ruma::{OwnedRoomId, RoomId, events::room::member::MembershipState};
use std::collections::BTreeSet;

/// How a room relates to the rooms before and after it.
pub(crate) struct RoomVersionLinks {
    pub(crate) successor: Option<RoomSuccessorData>,
    pub(crate) predecessor: Option<RoomPredecessorData>,
    pub(crate) is_outdated_version: bool,
}

fn stored_successor(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<Option<OwnedRoomId>, StoreError> {
    Ok(tx.room(room_id)?.and_then(|room| room.successor))
}

fn stored_predecessor(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
) -> Result<Option<OwnedRoomId>, StoreError> {
    Ok(tx.room(room_id)?.and_then(|room| room.predecessor))
}

/// The rooms whose row reads through `changed`, by the links leading to them:
/// a row names its successor's membership and drops links that lead in a
/// circle, however many rooms that circle takes.
pub(crate) fn dependents(
    tx: &ReadTx<'_>,
    changed: &BTreeSet<OwnedRoomId>,
) -> Result<BTreeSet<OwnedRoomId>, StoreError> {
    let mut found = BTreeSet::new();
    let mut pending: Vec<OwnedRoomId> = changed.iter().cloned().collect();
    while let Some(room_id) = pending.pop() {
        let upgraded_to = tx.rooms_upgraded_to(&room_id)?;
        let upgraded_from = tx.rooms_upgraded_from(&room_id)?;
        for linked in upgraded_to.into_iter().chain(upgraded_from) {
            if found.insert(linked.clone()) {
                pending.push(linked);
            }
        }
    }
    Ok(found)
}

/// Whether following `next` from `first` comes back to a room already seen.
fn leads_in_a_circle(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    first: OwnedRoomId,
    next: impl Fn(&ReadTx<'_>, &RoomId) -> Result<Option<OwnedRoomId>, StoreError>,
) -> Result<bool, StoreError> {
    let mut seen = BTreeSet::from([room_id.to_owned()]);
    let mut current = first;
    loop {
        if !seen.insert(current.clone()) {
            return Ok(true);
        }
        match next(tx, &current)? {
            Some(following) => current = following,
            None => return Ok(false),
        }
    }
}

/// Anyone can write a tombstone or predecessor that leads back to the room,
/// and following such a link would never end, so it counts as not there.
pub(crate) fn drop_circular_links(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    view: &mut RoomStateView,
) -> Result<(), StoreError> {
    if let Some(successor) = successor_of(view)
        && leads_in_a_circle(tx, room_id, successor, stored_successor)?
    {
        view.tombstone = None;
    }
    if let Some(predecessor) = predecessor_of(view)
        && leads_in_a_circle(tx, room_id, predecessor, stored_predecessor)?
        && let Some(create) = &mut view.create
    {
        create.predecessor = None;
    }
    Ok(())
}

pub(crate) fn successor_of(view: &RoomStateView) -> Option<OwnedRoomId> {
    view.tombstone
        .as_ref()
        .map(|tombstone| tombstone.replacement_room.clone())
}

pub(crate) fn predecessor_of(view: &RoomStateView) -> Option<OwnedRoomId> {
    view.create
        .as_ref()
        .and_then(|create| create.predecessor.as_ref())
        .map(|predecessor| predecessor.room_id.clone())
}

/// `successor_membership` is `None` while the successor is unknown. The old
/// room stays while the user has only been invited to the new one: they have
/// not moved yet, and the old room is where they can still talk.
pub(crate) fn links(
    view: &RoomStateView,
    membership: &MembershipState,
    successor_membership: Option<&MembershipState>,
) -> RoomVersionLinks {
    let successor = successor_of(view);
    let is_active = is_version_shown(membership, successor_membership);
    RoomVersionLinks {
        is_outdated_version: successor.is_some() && !is_active,
        successor: successor.map(|room_id| RoomSuccessorData {
            room_id: room_id.to_string(),
        }),
        predecessor: view
            .create
            .as_ref()
            .and_then(|create| create.predecessor.as_ref())
            .map(|predecessor| RoomPredecessorData {
                room_id: predecessor.room_id.to_string(),
                via: creator_servers(view),
            }),
    }
}

fn is_version_shown(
    membership: &MembershipState,
    successor_membership: Option<&MembershipState>,
) -> bool {
    use MembershipState::{Invite, Join, Knock};
    matches!(
        (membership, successor_membership),
        (_, None) | (Join, Some(Invite | Knock))
    )
}

/// The servers of the users who created the room, which took part in the
/// upgrade and so know the old room too.
fn creator_servers(view: &RoomStateView) -> Vec<String> {
    let mut servers: Vec<String> = Vec::new();
    for creator in view.creators() {
        let server = creator.server_name().to_string();
        if !servers.contains(&server) {
            servers.push(server);
        }
    }
    servers
}

#[cfg(test)]
mod tests {
    use super::is_version_shown;
    use ruma::events::room::member::MembershipState::{Ban, Invite, Join, Knock, Leave};

    #[test]
    fn a_room_gives_way_to_a_successor_the_user_moved_to() {
        assert!(is_version_shown(&Join, None));
        assert!(is_version_shown(&Invite, None));
        assert!(is_version_shown(&Join, Some(&Invite)));
        assert!(is_version_shown(&Join, Some(&Knock)));
        assert!(!is_version_shown(&Join, Some(&Join)));
        assert!(!is_version_shown(&Join, Some(&Leave)));
        assert!(!is_version_shown(&Join, Some(&Ban)));
        assert!(!is_version_shown(&Invite, Some(&Join)));
        assert!(!is_version_shown(&Invite, Some(&Invite)));
        assert!(!is_version_shown(&Leave, Some(&Join)));
    }
}
