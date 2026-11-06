//! The name of a room without one of its own, per the Matrix naming algorithm.

use super::{row::active_members, state::RoomStateView};
use meteor_store::{HeroRow, MemberRow, ReadTx, RoomRow as StoredRoom, StoreError};
use ruma::{
    RoomId, UserId,
    events::{
        StateEventType,
        room::member::{MembershipState, RoomMemberEventContent},
    },
};
use std::collections::BTreeSet;

const NUM_HEROES: usize = 5;

/// The name the room goes by. Its members may need looking up, so this runs
/// when a room changes and the result is stored in the row.
pub(crate) fn display_name(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
    view: &RoomStateView,
    own_user: &UserId,
) -> Result<String, StoreError> {
    if let Some(name) = &view.name {
        return Ok(name.trim().to_owned());
    }
    if let Some(alias) = view
        .canonical_alias
        .as_ref()
        .and_then(|content| content.alias.as_ref())
    {
        return Ok(alias.alias().trim().to_owned());
    }
    let members = known_members(tx, &room.room_id, &room.membership)?;
    let heroes = tx.room_heroes(&room.room_id)?;
    let names = if heroes.is_empty() {
        names_from_members(&members, view, own_user)
    } else {
        names_from_heroes(&members, &heroes, room, view, own_user)
    };
    let member_count = active_members(room).saturating_sub(names.service_members);
    let joined_or_invited = if matches!(room.membership, MembershipState::Invite) {
        // An invite comes without counts, so the best guess is who it names.
        names.heroes.len() as u64 + 1
    } else if member_count == 0 {
        names.joined_or_invited_guess
    } else {
        member_count
    };
    Ok(name_from_heroes(joined_or_invited, names.heroes))
}

struct NamesAndCounts {
    heroes: Vec<String>,
    service_members: u64,
    joined_or_invited_guess: u64,
}

fn is_active(member: &MemberRow) -> bool {
    matches!(
        member.membership,
        MembershipState::Join | MembershipState::Invite
    )
}

fn member_name(member: &MemberRow) -> String {
    member
        .display_name
        .clone()
        .unwrap_or_else(|| member.user_id.localpart().to_owned())
}

fn names_from_heroes(
    members: &[MemberRow],
    heroes: &[HeroRow],
    room: &StoredRoom,
    view: &RoomStateView,
    own_user: &UserId,
) -> NamesAndCounts {
    let service_members = heroes
        .iter()
        .filter(|hero| view.service_members.contains(&hero.user_id))
        .count() as u64;
    let heroes = heroes
        .iter()
        .filter(|hero| hero.user_id != own_user && !view.service_members.contains(&hero.user_id))
        .filter_map(|hero| {
            hero.name.clone().or_else(|| {
                members
                    .iter()
                    .find(|member| member.user_id == hero.user_id)
                    .map(member_name)
            })
        })
        .collect();
    let told = active_members(room);
    let joined_or_invited_guess = if told == 0 {
        (members.iter().filter(|member| is_active(member)).count() as u64)
            .saturating_sub(service_members)
    } else {
        told
    };
    NamesAndCounts {
        heroes,
        service_members,
        joined_or_invited_guess,
    }
}

fn names_from_members(
    members: &[MemberRow],
    view: &RoomStateView,
    own_user: &UserId,
) -> NamesAndCounts {
    let active: Vec<&MemberRow> = members.iter().filter(|member| is_active(member)).collect();
    let service_members = active
        .iter()
        .filter(|member| view.service_members.contains(&member.user_id))
        .count();
    let joined_or_invited = active.len() - service_members;
    let alone = joined_or_invited == 0
        || (joined_or_invited == 1 && active.first().is_some_and(|m| m.user_id == own_user));
    let mut candidates: Vec<&MemberRow> = if alone {
        members
            .iter()
            .filter(|member| {
                matches!(
                    member.membership,
                    MembershipState::Leave | MembershipState::Ban
                )
            })
            .collect()
    } else {
        active
    };
    candidates.sort_by_key(|member| member_name(member));
    let heroes = candidates
        .into_iter()
        .filter(|member| {
            member.user_id != own_user && !view.service_members.contains(&member.user_id)
        })
        .take(NUM_HEROES)
        .map(member_name)
        .collect();
    NamesAndCounts {
        heroes,
        service_members: service_members as u64,
        joined_or_invited_guess: joined_or_invited as u64,
    }
}

fn name_from_heroes(joined_or_invited: u64, mut heroes: Vec<String>) -> String {
    let num_heroes = heroes.len() as u64;
    let others = joined_or_invited.saturating_sub(1);
    heroes.sort_unstable();
    let names = if num_heroes == 0 && joined_or_invited > 1 {
        format!("{joined_or_invited} people")
    } else if num_heroes >= others {
        heroes.join(", ")
    } else {
        format!(
            "{}, and {} others",
            heroes.join(", "),
            joined_or_invited - num_heroes
        )
    };
    match (joined_or_invited <= 1, names.is_empty()) {
        (true, true) => "Empty Room".to_owned(),
        (true, false) => format!("Empty Room (was {names})"),
        (false, _) => names,
    }
}

/// The members known so far. An invite has its people in the stripped state
/// only.
pub(crate) fn known_members(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    membership: &MembershipState,
) -> Result<Vec<MemberRow>, StoreError> {
    let mut members = tx.members(room_id)?;
    if !super::state::is_stripped(membership) {
        return Ok(members);
    }
    let seen: BTreeSet<_> = members.iter().map(|m| m.user_id.clone()).collect();
    for row in tx.stripped_state(room_id)? {
        if row.event_type != StateEventType::RoomMember {
            continue;
        }
        let Ok(user_id) = UserId::parse(&row.state_key) else {
            continue;
        };
        let content = row
            .raw
            .get_field::<RoomMemberEventContent>("content")
            .ok()
            .flatten();
        if let Some(content) = content.filter(|_| !seen.contains(&user_id)) {
            members.push(MemberRow {
                room_id: room_id.to_owned(),
                user_id,
                membership: content.membership,
                display_name: content.displayname,
                avatar: content.avatar_url,
                power: 0,
            });
        }
    }
    Ok(members)
}

#[cfg(test)]
mod tests {
    use super::name_from_heroes;

    fn named(count: u64, heroes: &[&str]) -> String {
        name_from_heroes(count, heroes.iter().map(ToString::to_string).collect())
    }

    #[test]
    fn heroes_name_a_room_the_way_the_spec_counts_them() {
        assert_eq!(named(2, &["Bob"]), "Bob");
        assert_eq!(named(3, &["Bob", "Alice"]), "Alice, Bob");
        assert_eq!(named(5, &["Bob"]), "Bob, and 4 others");
        assert_eq!(named(4, &[]), "4 people");
        assert_eq!(named(1, &[]), "Empty Room");
        assert_eq!(named(1, &["Bob"]), "Empty Room (was Bob)");
        assert_eq!(named(0, &["Bob"]), "Empty Room (was Bob)");
    }
}
