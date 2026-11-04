//! A room's member list, and moderating its members: kicking, banning,
//! lifting bans and changing power levels, each only as far as the current
//! user's power level allows.

use super::lookup::joined_room;
use crate::client::session::registry::SessionLocal;
use crate::client::{
    encryption::identity_warnings::stored_identity_status,
    rooms::profile::wait_for_state_echo,
    session::lifecycle::{check_issuing_session, current_client},
};
use crate::dto::{
    RoomMemberData, RoomMemberMembershipData, RoomMemberRoleData, RoomMembersData,
    UserVerificationStatusData,
};
use crate::error::{ErrorCode, HubError, HubResult};
use matrix_sdk::{
    Client, Room, RoomMemberships,
    room::RoomMemberRole,
    ruma::{
        Int, OwnedRoomId, OwnedUserId, RoomId, UserId,
        api::{client::state::get_state_event_for_key, error::ErrorKind},
        events::{
            AnySyncTimelineEvent, StateEventType,
            room::{
                member::MembershipState,
                power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent, UserPowerLevel},
            },
        },
        serde::Raw,
    },
    sync::RoomUpdates,
};
use serde_json::{Map, Value};
use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};

/// What the current user's power level allows doing to one member.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(in crate::client) struct MemberActions {
    pub can_kick: bool,
    pub can_ban: bool,
    pub can_unban: bool,
    pub can_change_power_level: bool,
}

/// Every action needs the acting user to outrank the target; only their own
/// power level may be changed without that, and only downwards. Creators of
/// a v12 room have no power level to change. A level outlives the membership,
/// so it may be changed for members who left or were banned too.
pub(in crate::client) fn member_actions(
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
    target_user_id: &UserId,
    membership: &MembershipState,
) -> MemberActions {
    let is_self = own_user_id == target_user_id;
    let is_in_room = matches!(membership, MembershipState::Join | MembershipState::Invite);
    let is_banned = matches!(membership, MembershipState::Ban);
    MemberActions {
        can_kick: !is_self
            && is_in_room
            && power_levels.user_can_kick_user(own_user_id, target_user_id),
        can_ban: !is_self
            && !is_banned
            && power_levels.user_can_ban_user(own_user_id, target_user_id),
        can_unban: is_banned && power_levels.user_can_unban_user(own_user_id, target_user_id),
        can_change_power_level: may_change_power_level(power_levels, own_user_id, target_user_id),
    }
}

fn may_change_power_level(
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
    target_user_id: &UserId,
) -> bool {
    let target_level = power_levels.for_user(target_user_id);
    power_levels.user_can_send_state(own_user_id, StateEventType::RoomPowerLevels)
        && !matches!(target_level, UserPowerLevel::Infinite)
        && (own_user_id == target_user_id || target_level < power_levels.for_user(own_user_id))
}

/// Whether the user may change power levels at all, and the highest level
/// they may grant: nobody may grant above their own level, and a creator's
/// is unbounded.
pub(in crate::client) fn power_level_grants(
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
) -> (bool, Option<i64>) {
    (
        power_levels.user_can_send_state(own_user_id, StateEventType::RoomPowerLevels),
        power_level_data(power_levels.for_user(own_user_id)),
    )
}

pub(in crate::client) fn power_level_data(level: UserPowerLevel) -> Option<i64> {
    match level {
        UserPowerLevel::Int(level) => Some(level.into()),
        _ => None,
    }
}

pub async fn get_room_members(room_id: &str) -> HubResult<RoomMembersData> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    room_members(&room).await
}

pub(in crate::client) async fn room_members(room: &Room) -> HubResult<RoomMembersData> {
    fetch_members(room)
        .await
        .map_err(|error| HubError::sdk("Failed to load room members", &error))?;
    let own_user_id = room.own_user_id().to_owned();
    // Rooms without a power levels event fall back to the spec defaults.
    let power_levels = room.power_levels_or_default().await;
    let is_encrypted = room.encryption_state().is_encrypted();
    let room_members = room
        .members(
            RoomMemberships::JOIN
                | RoomMemberships::INVITE
                | RoomMemberships::BAN
                | RoomMemberships::LEAVE,
        )
        .await
        .map_err(|error| HubError::sdk("Failed to load room members", &error))?;
    let mut members = Vec::with_capacity(room_members.len());
    for member in room_members {
        let membership = match member.membership() {
            MembershipState::Join => RoomMemberMembershipData::Joined,
            MembershipState::Invite => RoomMemberMembershipData::Invited,
            MembershipState::Ban => RoomMemberMembershipData::Banned,
            MembershipState::Leave => RoomMemberMembershipData::Left,
            _ => continue,
        };
        let is_current_user = member.user_id() == own_user_id;
        let verification = if is_encrypted
            && !is_current_user
            && matches!(
                membership,
                RoomMemberMembershipData::Joined | RoomMemberMembershipData::Invited
            ) {
            stored_identity_status(room, member.user_id()).await
        } else {
            UserVerificationStatusData::Unknown
        };
        let actions = member_actions(
            &power_levels,
            &own_user_id,
            member.user_id(),
            member.membership(),
        );
        members.push(RoomMemberData {
            user_id: member.user_id().to_string(),
            display_name: member.name().to_string(),
            avatar_url: member.avatar_url().map(|url| url.to_string()),
            membership,
            role: room_member_role_data(member.suggested_role_for_power_level()),
            is_current_user,
            power_level: power_level_data(power_levels.for_user(member.user_id())),
            can_kick: actions.can_kick,
            can_ban: actions.can_ban,
            can_unban: actions.can_unban,
            can_change_power_level: actions.can_change_power_level,
            verification,
        });
    }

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

    let (can_change_power_levels, max_grantable_power_level) =
        power_level_grants(&power_levels, &own_user_id);
    Ok(RoomMembersData {
        members,
        can_change_power_levels,
        max_grantable_power_level,
        default_power_level: power_levels.users_default.into(),
    })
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

pub async fn kick_room_member(
    room_id: &str,
    user_id: &str,
    reason: Option<String>,
) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    kick_member(&room, &parse_user_id(user_id)?, reason).await
}

pub async fn ban_room_member(
    room_id: &str,
    user_id: &str,
    reason: Option<String>,
) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    ban_member(&room, &parse_user_id(user_id)?, reason).await
}

pub async fn unban_room_member(room_id: &str, user_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    unban_member(&room, &parse_user_id(user_id)?).await
}

pub async fn set_room_member_power_level(
    room_id: &str,
    user_id: &str,
    power_level: i64,
) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    change_power_level(&room, &parse_user_id(user_id)?, power_level).await
}

fn parse_user_id(user_id: &str) -> HubResult<OwnedUserId> {
    UserId::parse(user_id.trim())
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))
}

fn non_empty_reason(reason: Option<String>) -> Option<String> {
    reason
        .map(|reason| reason.trim().to_owned())
        .filter(|reason| !reason.is_empty())
}

pub(in crate::client) async fn kick_member(
    room: &Room,
    user_id: &UserId,
    reason: Option<String>,
) -> HubResult<()> {
    ensure_allowed(room, user_id, |actions| actions.can_kick, "remove").await?;
    check_issuing_session()?;
    room.kick_user(user_id, non_empty_reason(reason).as_deref())
        .await
        .map_err(|error| HubError::sdk("Failed to remove member", &error))?;
    reload_members(room).await;
    Ok(())
}

pub(in crate::client) async fn ban_member(
    room: &Room,
    user_id: &UserId,
    reason: Option<String>,
) -> HubResult<()> {
    ensure_allowed(room, user_id, |actions| actions.can_ban, "ban").await?;
    check_issuing_session()?;
    room.ban_user(user_id, non_empty_reason(reason).as_deref())
        .await
        .map_err(|error| HubError::sdk("Failed to ban member", &error))?;
    reload_members(room).await;
    Ok(())
}

pub(in crate::client) async fn unban_member(room: &Room, user_id: &UserId) -> HubResult<()> {
    ensure_allowed(room, user_id, |actions| actions.can_unban, "unban").await?;
    check_issuing_session()?;
    room.unban_user(user_id, None)
        .await
        .map_err(|error| HubError::sdk("Failed to unban member", &error))?;
    reload_members(room).await;
    Ok(())
}

/// Lowering one's own level is allowed like any other change, though nothing
/// but someone else with a higher level can raise it back.
///
/// The change is made to the power levels the server holds right now, edited
/// as raw JSON: the synced copy may miss another client's latest change, and
/// a typed round trip would drop fields this client does not know. Changes
/// from this client are serialized per room so neither overwrites the other.
pub(in crate::client) async fn change_power_level(
    room: &Room,
    user_id: &UserId,
    power_level: i64,
) -> HubResult<()> {
    let level = Int::new(power_level)
        .ok_or_else(|| HubError::invalid(format!("Power level {power_level} is out of range")))?;
    let write_lock = room_lock(&POWER_LEVEL_WRITES.current(), room.room_id());
    let _write = write_lock.lock().await;
    let mut content = server_power_levels(room).await?;
    let power_levels = power_levels_of(room, &content)?;
    let own_user_id = room.own_user_id();
    let allowed = may_change_power_level(&power_levels, own_user_id, user_id)
        && UserPowerLevel::Int(level) <= power_levels.for_user(own_user_id);
    if !allowed {
        return Err(forbidden(&format!(
            "set the power level of {user_id} to {power_level}"
        )));
    }
    let users = content
        .entry("users")
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or_else(|| HubError::invalid("The room's power levels list no users"))?;
    if level == power_levels.users_default {
        users.remove(user_id.as_str());
    } else {
        users.insert(user_id.to_string(), Value::from(i64::from(level)));
    }
    check_issuing_session()?;
    let mut updates = room.subscribe_to_updates();
    let response = room
        .send_state_event_raw(
            StateEventType::RoomPowerLevels.to_string().as_str(),
            "",
            Value::Object(content),
        )
        .await
        .map_err(|error| HubError::sdk("Failed to change power level", &error))?;
    wait_for_state_echo(
        room,
        &mut updates,
        StateEventType::RoomPowerLevels,
        &response.event_id,
    )
    .await;
    Ok(())
}

pub(in crate::client) static POWER_LEVEL_WRITES: SessionLocal<RoomLocks> =
    SessionLocal::new(RoomLocks::default);

pub(in crate::client) type RoomLocks = Mutex<HashMap<OwnedRoomId, Arc<tokio::sync::Mutex<()>>>>;

/// The lock of `room_id`. Locks nobody holds or waits for any more are
/// dropped on the way, so the map only keeps the rooms in use.
pub(in crate::client) fn room_lock(
    locks: &RoomLocks,
    room_id: &RoomId,
) -> Arc<tokio::sync::Mutex<()>> {
    let mut locks = locks
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    locks.retain(|_, lock| Arc::strong_count(lock) > 1);
    locks.entry(room_id.to_owned()).or_default().clone()
}

/// A room without a power levels event is governed by the defaults, which
/// the first change then writes out.
pub(in crate::client) async fn server_power_levels(room: &Room) -> HubResult<Map<String, Value>> {
    let request = get_state_event_for_key::v3::Request::new(
        room.room_id().to_owned(),
        StateEventType::RoomPowerLevels,
        String::new(),
    );
    let content = match room.client().send(request).await {
        Ok(response) => serde_json::from_str(response.event_or_content.get())
            .map_err(|error| HubError::invalid(format!("Invalid power levels: {error}")))?,
        Err(error)
            if error
                .client_api_error_kind()
                .is_some_and(|kind| matches!(kind, ErrorKind::NotFound)) =>
        {
            let defaults =
                RoomPowerLevelsEventContent::try_from(room.power_levels_or_default().await)
                    .map_err(|error| HubError::invalid(format!("Invalid power levels: {error}")))?;
            serde_json::to_value(defaults)
                .map_err(|error| HubError::invalid(format!("Invalid power levels: {error}")))?
        }
        Err(error) => return Err(HubError::sdk("Failed to load power levels", &error)),
    };
    match content {
        Value::Object(content) => Ok(content),
        _ => Err(HubError::invalid(
            "The room's power levels are not an object",
        )),
    }
}

pub(in crate::client) fn power_levels_of(
    room: &Room,
    content: &Map<String, Value>,
) -> HubResult<RoomPowerLevels> {
    let typed =
        serde_json::from_value::<RoomPowerLevelsEventContent>(Value::Object(content.clone()))
            .map_err(|error| HubError::invalid(format!("Invalid power levels: {error}")))?;
    Ok(RoomPowerLevels::new(
        typed.into(),
        &room
            .clone_info()
            .room_version_rules_or_default()
            .authorization,
        room.creators().into_iter().flatten(),
    ))
}

/// Checked against the latest synced power levels, so a level lowered while
/// a confirmation was open fails here without reaching the server.
async fn ensure_allowed(
    room: &Room,
    user_id: &UserId,
    allows: impl Fn(&MemberActions) -> bool,
    action: &str,
) -> HubResult<()> {
    // Fetches the members first when sync has left them stale.
    let membership = room
        .get_member(user_id)
        .await
        .map_err(|error| HubError::sdk("Failed to load the member", &error))?
        .map(|member| member.membership().clone())
        .unwrap_or(MembershipState::Leave);
    let actions = member_actions(
        &room.power_levels_or_default().await,
        room.own_user_id(),
        user_id,
        &membership,
    );
    if allows(&actions) {
        Ok(())
    } else {
        Err(forbidden(&format!("{action} {user_id}")))
    }
}

pub(in crate::client) fn forbidden(action: &str) -> HubError {
    HubError::new(
        ErrorCode::Forbidden,
        format!("Your power level does not allow you to {action} in this room"),
    )
}

/// Sliding sync only stores the state a room's `required_state` asks for,
/// so a membership change arriving in the timeline never reaches the member
/// store; the SDK only refetches members after a gap. Marking them missing
/// makes the next listing fetch them again.
pub(in crate::client) fn forget_changed_members(client: &Client, updates: &RoomUpdates) {
    for (room_id, update) in &updates.joined {
        let has_member_event = update
            .timeline
            .events
            .iter()
            .any(|event| is_member_event(event.raw()));
        if has_member_event && let Some(room) = client.get_room(room_id) {
            MEMBER_INVALIDATIONS
                .current()
                .fetch_add(1, Ordering::SeqCst);
            room.mark_members_missing();
        }
    }
}

fn is_member_event(event: &Raw<AnySyncTimelineEvent>) -> bool {
    event
        .get_field::<String>("type")
        .ok()
        .flatten()
        .is_some_and(|event_type| event_type == "m.room.member")
}

/// Bumped whenever sync marks some room's members stale. One counter for all
/// rooms only costs an occasional extra fetch.
static MEMBER_INVALIDATIONS: SessionLocal<AtomicU64> = SessionLocal::new(|| AtomicU64::new(0));

static MEMBER_FETCHES: SessionLocal<RoomLocks> = SessionLocal::new(RoomLocks::default);

const MEMBER_FETCH_ATTEMPTS: usize = 3;

/// The SDK marks the members synced once a fetch completes, even when sync
/// marked them stale while the request was in flight, so such a fetch is
/// repeated. Fetches are serialized per room so each one starts after the
/// invalidations it is compared against.
async fn fetch_members(room: &Room) -> matrix_sdk::Result<()> {
    let fetch_lock = room_lock(&MEMBER_FETCHES.current(), room.room_id());
    let member_invalidations = MEMBER_INVALIDATIONS.current();
    let _fetch = fetch_lock.lock().await;
    for _ in 0..MEMBER_FETCH_ATTEMPTS {
        let invalidations = member_invalidations.load(Ordering::SeqCst);
        room.sync_members().await?;
        if member_invalidations.load(Ordering::SeqCst) == invalidations {
            break;
        }
        room.mark_members_missing();
    }
    Ok(())
}

/// The server has applied the change, so fetching the members now shows it
/// without waiting for sync. The change itself succeeded either way; a
/// failed fetch is retried by the next listing.
pub(in crate::client) async fn reload_members(room: &Room) {
    room.mark_members_missing();
    if let Err(error) = fetch_members(room).await {
        eprintln!(
            "meteor: reloading the members of {} failed: {error}",
            room.room_id()
        );
    }
}

#[cfg(test)]
mod tests {
    use super::{
        MemberActions, RoomLocks, ban_member, change_power_level, forget_changed_members,
        kick_member, member_actions, power_level_grants, room_lock, room_members, unban_member,
    };
    use crate::client::testing::homeserver::{
        MODERATION_ROOM_ID, OWN_USER_ID, Requests, Route, StateWrites, moderation_client,
    };
    use crate::error::{ErrorCode, HubError};
    use matrix_sdk::{
        Client, Room,
        deserialized_responses::TimelineEvent,
        ruma::{
            OwnedRoomId, RoomId, UserId,
            events::room::{
                member::MembershipState,
                power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent},
            },
            owned_room_id, owned_user_id,
            room_version_rules::AuthorizationRules,
            serde::Raw,
        },
        sync::{JoinedRoomUpdate, RoomUpdates},
    };
    use serde_json::{Value, json};
    use std::{
        sync::{Arc, Mutex},
        time::Duration,
    };

    fn power_levels(content: Value, rules: &AuthorizationRules) -> RoomPowerLevels {
        let content = match serde_json::from_value::<RoomPowerLevelsEventContent>(content) {
            Ok(content) => content,
            Err(error) => panic!("invalid power levels: {error}"),
        };
        RoomPowerLevels::new(
            content.into(),
            rules,
            [owned_user_id!("@creator:localhost")],
        )
    }

    fn actions(kick: bool, ban: bool, unban: bool, change: bool) -> MemberActions {
        MemberActions {
            can_kick: kick,
            can_ban: ban,
            can_unban: unban,
            can_change_power_level: change,
        }
    }

    const ADMIN: &str = "@admin:localhost";
    const MODERATOR: &str = "@moderator:localhost";
    const MEMBER: &str = "@member:localhost";

    fn staffed_room(extra: Value) -> RoomPowerLevels {
        let mut content = json!({
            "users": { ADMIN: 100, MODERATOR: 50, "@admin2:localhost": 100 },
            "events": { "m.room.power_levels": 100 },
        });
        if let (Some(content), Some(extra)) = (content.as_object_mut(), extra.as_object()) {
            content.extend(extra.clone());
        }
        power_levels(content, &AuthorizationRules::V10)
    }

    fn user(id: &str) -> &UserId {
        match <&UserId>::try_from(id) {
            Ok(user_id) => user_id,
            Err(error) => panic!("invalid user id {id}: {error}"),
        }
    }

    #[tokio::test]
    async fn room_locks_are_dropped_once_released() {
        let locks = RoomLocks::default();
        let held = room_lock(&locks, &owned_room_id!("!held:localhost"));
        let _guard = held.lock().await;
        for index in 0..100 {
            let lock = room_lock(
                &locks,
                &RoomId::parse(format!("!r{index}:localhost"))
                    .unwrap_or_else(|error| panic!("{error}")),
            );
            let _released = lock.lock().await;
        }
        let rooms = room_lock_rooms(&locks);
        assert_eq!(rooms.len(), 2, "{rooms:?}");
        assert!(rooms.contains(&owned_room_id!("!held:localhost")));

        let again = room_lock(&locks, &owned_room_id!("!held:localhost"));
        assert!(Arc::ptr_eq(&held, &again));
    }

    fn room_lock_rooms(locks: &RoomLocks) -> Vec<OwnedRoomId> {
        locks
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .keys()
            .cloned()
            .collect()
    }

    #[test]
    fn administrators_moderate_everyone_below_them() {
        let levels = staffed_room(json!({}));
        let join = MembershipState::Join;
        assert_eq!(
            member_actions(&levels, user(ADMIN), user(MODERATOR), &join),
            actions(true, true, false, true)
        );
        assert_eq!(
            member_actions(&levels, user(ADMIN), user(MEMBER), &join),
            actions(true, true, false, true)
        );
        assert_eq!(
            member_actions(&levels, user(ADMIN), user("@admin2:localhost"), &join),
            MemberActions::default(),
            "equals are out of reach"
        );
        assert_eq!(
            member_actions(&levels, user(ADMIN), user(ADMIN), &join),
            actions(false, false, false, true),
            "only the own level may be changed, never kicked or banned"
        );
        assert_eq!(power_level_grants(&levels, user(ADMIN)), (true, Some(100)));
    }

    #[test]
    fn moderators_kick_and_ban_but_change_no_levels_by_default() {
        let levels = staffed_room(json!({}));
        let join = MembershipState::Join;
        assert_eq!(
            member_actions(&levels, user(MODERATOR), user(MEMBER), &join),
            actions(true, true, false, false)
        );
        assert_eq!(
            member_actions(&levels, user(MODERATOR), user(ADMIN), &join),
            MemberActions::default()
        );
        assert_eq!(
            power_level_grants(&levels, user(MODERATOR)),
            (false, Some(50))
        );
    }

    #[test]
    fn each_action_follows_its_own_level() {
        let levels = staffed_room(json!({
            "kick": 75,
            "ban": 50,
            "events": { "m.room.power_levels": 50 },
        }));
        let join = MembershipState::Join;
        assert_eq!(
            member_actions(&levels, user(MODERATOR), user(MEMBER), &join),
            actions(false, true, false, true)
        );
        assert_eq!(
            power_level_grants(&levels, user(MODERATOR)),
            (true, Some(50))
        );
        assert_eq!(
            member_actions(&levels, user(MEMBER), user("@other:localhost"), &join),
            MemberActions::default()
        );
    }

    #[test]
    fn the_membership_decides_which_actions_apply() {
        let levels = staffed_room(json!({}));
        assert_eq!(
            member_actions(&levels, user(ADMIN), user(MEMBER), &MembershipState::Invite),
            actions(true, true, false, true)
        );
        assert_eq!(
            member_actions(&levels, user(ADMIN), user(MEMBER), &MembershipState::Ban),
            actions(false, false, true, true)
        );
        assert_eq!(
            member_actions(&levels, user(ADMIN), user(MEMBER), &MembershipState::Leave),
            actions(false, true, false, true)
        );
        assert_eq!(
            member_actions(&levels, user(MODERATOR), user(ADMIN), &MembershipState::Ban),
            MemberActions::default(),
            "a ban by someone higher stays out of reach"
        );
    }

    #[test]
    fn a_raised_default_level_counts_for_unlisted_members() {
        let levels = staffed_room(json!({ "users_default": 50 }));
        assert_eq!(
            member_actions(
                &levels,
                user(MODERATOR),
                user(MEMBER),
                &MembershipState::Join
            ),
            MemberActions::default()
        );
    }

    #[test]
    fn creators_of_v12_rooms_outrank_everyone_and_keep_their_level() {
        let creator = user("@creator:localhost");
        let levels = power_levels(json!({ "users": { ADMIN: 100 } }), &AuthorizationRules::V12);
        let join = MembershipState::Join;
        assert_eq!(
            member_actions(&levels, creator, user(ADMIN), &join),
            actions(true, true, false, true)
        );
        assert_eq!(
            member_actions(&levels, creator, creator, &join),
            MemberActions::default()
        );
        assert_eq!(
            member_actions(&levels, user(ADMIN), creator, &join),
            MemberActions::default()
        );
        assert_eq!(
            power_level_grants(&levels, creator),
            (true, None),
            "a creator may grant any level"
        );
    }

    fn member_event(user_id: &str, membership: &str) -> Value {
        json!({
            "type": "m.room.member",
            "state_key": user_id,
            "sender": user_id,
            "event_id": format!("$member-{user_id}"),
            "origin_server_ts": 2,
            "content": { "membership": membership, "displayname": user_id },
        })
    }

    fn power_levels_content(own_level: i64) -> Value {
        json!({
            "users": { OWN_USER_ID: own_level, ADMIN: 100, MODERATOR: 50 },
            "events": { "m.room.power_levels": 50 },
        })
    }

    fn power_levels_event(content: Value) -> Value {
        json!({
            "type": "m.room.power_levels",
            "state_key": "",
            "sender": OWN_USER_ID,
            "event_id": "$power",
            "origin_server_ts": 3,
            "content": content,
        })
    }

    /// The power levels content the homeserver holds, which tests change to
    /// stand in for other clients.
    type ServerPowerLevels = Arc<Mutex<Value>>;

    fn set_server_power_levels(server: &ServerPowerLevels, content: Value) {
        *server
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = content;
    }

    /// Kicks, bans and unbans answered by `moderation`.
    async fn moderation_room(
        own_level: i64,
        state_writes: StateWrites,
        moderation: fn() -> Route,
    ) -> (Client, Room, Requests) {
        let server = Arc::new(Mutex::new(power_levels_content(own_level)));
        moderation_room_on(own_level, state_writes, moderation, server).await
    }

    /// Like [`moderation_room`], with the homeserver's power levels in
    /// `server`; the client has synced those of `own_level`.
    async fn moderation_room_on(
        own_level: i64,
        state_writes: StateWrites,
        moderation: fn() -> Route,
        server: ServerPowerLevels,
    ) -> (Client, Room, Requests) {
        let state = vec![
            power_levels_event(power_levels_content(own_level)),
            member_event(ADMIN, "join"),
            member_event(MODERATOR, "join"),
            member_event(MEMBER, "join"),
            member_event("@spammer:localhost", "ban"),
        ];
        let (client, requests) = moderation_client(state, state_writes, move |line| {
            let is_moderation = ["/kick", "/ban", "/unban"]
                .iter()
                .any(|path| line.contains(path));
            if line.starts_with("GET") && line.contains("/state/m.room.power_levels") {
                let content = server
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner())
                    .clone();
                return Some(Route::ok(content));
            }
            (line.starts_with("POST") && is_moderation).then(moderation)
        })
        .await;
        let Some(room) = client.get_room(&owned_room_id!("!moderation:localhost")) else {
            panic!("{MODERATION_ROOM_ID} was not synced");
        };
        (client, room, requests)
    }

    fn accepted() -> Route {
        Route::ok(json!({}))
    }

    fn refused() -> Route {
        Route {
            status: "403 Forbidden",
            body: json!({ "errcode": "M_FORBIDDEN", "error": "not allowed" }).to_string(),
            delay: Duration::ZERO,
        }
    }

    /// Requests that would change the room.
    fn writes(requests: &Requests) -> Vec<String> {
        requests
            .beyond_sync()
            .into_iter()
            .filter(|line| !line.starts_with("GET"))
            .filter(|line| line.contains("/rooms/"))
            .collect()
    }

    fn expect_error<T>(result: Result<T, HubError>) -> HubError {
        match result {
            Ok(_) => panic!("the action should have failed"),
            Err(error) => error,
        }
    }

    #[tokio::test]
    async fn the_member_list_carries_each_members_actions() -> Result<(), HubError> {
        let (_client, room, _) = moderation_room(75, StateWrites::Accept, accepted).await;
        let data = room_members(&room).await?;
        assert!(data.can_change_power_levels);
        assert_eq!(data.max_grantable_power_level, Some(75));
        assert_eq!(data.default_power_level, 0);

        let find =
            |user_id: &str| match data.members.iter().find(|member| member.user_id == user_id) {
                Some(member) => member,
                None => panic!("{user_id} is missing"),
            };
        let own = find(OWN_USER_ID);
        assert!(own.is_current_user);
        assert_eq!(own.power_level, Some(75));
        assert!(own.can_change_power_level && !own.can_kick && !own.can_ban);

        let admin = find(ADMIN);
        assert!(!admin.can_kick && !admin.can_ban && !admin.can_change_power_level);

        let moderator = find(MODERATOR);
        assert_eq!(moderator.power_level, Some(50));
        assert!(moderator.can_kick && moderator.can_ban && moderator.can_change_power_level);

        let spammer = find("@spammer:localhost");
        assert!(spammer.can_unban && !spammer.can_ban);
        Ok(())
    }

    #[tokio::test]
    async fn kicks_and_bans_send_the_trimmed_reason() -> Result<(), HubError> {
        let (_client, room, requests) = moderation_room(100, StateWrites::Accept, accepted).await;

        kick_member(&room, user(MEMBER), Some("  off topic ".to_owned())).await?;
        assert_eq!(
            requests.json_body("/kick"),
            Some(json!({ "user_id": MEMBER, "reason": "off topic" }))
        );

        ban_member(&room, user(MODERATOR), Some("   ".to_owned())).await?;
        assert_eq!(
            requests.json_body("/ban"),
            Some(json!({ "user_id": MODERATOR }))
        );

        unban_member(&room, user("@spammer:localhost")).await?;
        assert_eq!(
            requests.json_body("/unban"),
            Some(json!({ "user_id": "@spammer:localhost" }))
        );
        Ok(())
    }

    #[tokio::test]
    async fn a_power_level_change_rewrites_only_the_target() -> Result<(), HubError> {
        let server = Arc::new(Mutex::new(power_levels_content(100)));
        let (_client, room, requests) =
            moderation_room_on(100, StateWrites::Accept, accepted, server.clone()).await;

        change_power_level(&room, user(MEMBER), 50).await?;
        let Some(written) = requests.json_body("/state/m.room.power_levels") else {
            panic!("no power levels were written");
        };
        assert_eq!(
            written,
            json!({
                "users": { OWN_USER_ID: 100, ADMIN: 100, MODERATOR: 50, MEMBER: 50 },
                "events": { "m.room.power_levels": 50 },
            })
        );

        let mut changed_elsewhere = written;
        changed_elsewhere["users"]["@other:localhost"] = json!(20);
        changed_elsewhere["notifications"] = json!({ "room": 50, "org.example.mention": 10 });
        changed_elsewhere["org.example.custom"] = json!({ "kept": true });
        set_server_power_levels(&server, changed_elsewhere.clone());

        change_power_level(&room, user(MODERATOR), 0).await?;
        let mut expected = changed_elsewhere;
        if let Some(users) = expected["users"].as_object_mut() {
            users.remove(MODERATOR);
        }
        assert_eq!(
            requests.json_body("/state/m.room.power_levels"),
            Some(expected),
            "the default level is left out of the list, and the changes made \
             elsewhere since the last sync are kept, unknown fields included"
        );
        Ok(())
    }

    #[tokio::test]
    async fn the_server_power_levels_decide_what_is_allowed() -> Result<(), HubError> {
        let server = Arc::new(Mutex::new(power_levels_content(50)));
        let (_client, room, requests) =
            moderation_room_on(100, StateWrites::Accept, accepted, server.clone()).await;
        let error = expect_error(change_power_level(&room, user(MEMBER), 75).await);
        assert_eq!(
            error.code,
            ErrorCode::Forbidden,
            "the level was lowered since the last sync"
        );
        assert!(writes(&requests).is_empty());

        set_server_power_levels(&server, power_levels_content(100));
        change_power_level(&room, user(MEMBER), 75).await?;
        assert_eq!(writes(&requests).len(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn the_level_of_a_banned_member_may_be_changed() -> Result<(), HubError> {
        let (_client, room, requests) = moderation_room(100, StateWrites::Accept, accepted).await;
        let members = room_members(&room).await?;
        let banned = members
            .members
            .iter()
            .find(|member| member.user_id == "@spammer:localhost");
        assert!(banned.is_some_and(|member| member.can_change_power_level));

        change_power_level(&room, user("@spammer:localhost"), 50).await?;
        assert_eq!(
            requests
                .json_body("/state/m.room.power_levels")
                .and_then(|body| body.pointer("/users/@spammer:localhost").cloned()),
            Some(json!(50))
        );
        Ok(())
    }

    #[tokio::test]
    async fn the_own_level_may_be_lowered_but_not_raised() -> Result<(), HubError> {
        let (_client, room, requests) = moderation_room(75, StateWrites::Accept, accepted).await;

        let error = expect_error(change_power_level(&room, user(OWN_USER_ID), 100).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        assert!(writes(&requests).is_empty());

        change_power_level(&room, user(OWN_USER_ID), 20).await?;
        let content = requests.json_body("/state/m.room.power_levels");
        assert_eq!(
            content
                .as_ref()
                .and_then(|body| body.pointer("/users/@me:localhost")),
            Some(&json!(20))
        );
        Ok(())
    }

    #[tokio::test]
    async fn actions_beyond_the_power_level_are_refused_before_any_request() {
        let (_client, room, requests) = moderation_room(50, StateWrites::Accept, accepted).await;

        let error = expect_error(kick_member(&room, user(ADMIN), None).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        let error = expect_error(ban_member(&room, user(MODERATOR), None).await);
        assert_eq!(error.code, ErrorCode::Forbidden, "an equal is out of reach");
        let error = expect_error(change_power_level(&room, user(MEMBER), 75).await);
        assert_eq!(
            error.code,
            ErrorCode::Forbidden,
            "nobody grants more than they have"
        );
        let error = expect_error(change_power_level(&room, user(ADMIN), 0).await);
        assert_eq!(error.code, ErrorCode::Forbidden);

        let (_client, room, requests_as_member) =
            moderation_room(0, StateWrites::Accept, accepted).await;
        let error = expect_error(kick_member(&room, user(MEMBER), None).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        let error = expect_error(unban_member(&room, user("@spammer:localhost")).await);
        assert_eq!(error.code, ErrorCode::Forbidden);

        assert!(writes(&requests).is_empty(), "{:?}", writes(&requests));
        assert!(writes(&requests_as_member).is_empty());
    }

    #[tokio::test]
    async fn out_of_range_levels_are_invalid() {
        let (_client, room, requests) = moderation_room(100, StateWrites::Accept, accepted).await;
        let error = expect_error(change_power_level(&room, user(MEMBER), i64::MIN).await);
        assert_eq!(error.code, ErrorCode::Invalid);
        assert!(writes(&requests).is_empty());
    }

    #[tokio::test]
    async fn a_refusal_by_the_server_is_forbidden_too() {
        let (_client, room, _) = moderation_room(100, StateWrites::Forbid, refused).await;
        let error = expect_error(kick_member(&room, user(MEMBER), None).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        let error = expect_error(ban_member(&room, user(MEMBER), None).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        let error = expect_error(unban_member(&room, user("@spammer:localhost")).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        let error = expect_error(change_power_level(&room, user(MEMBER), 50).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
    }

    #[tokio::test]
    async fn a_kick_reloads_the_members_right_away() -> Result<(), HubError> {
        let (_client, room, requests) = moderation_room(100, StateWrites::Accept, accepted).await;
        room_members(&room).await?;
        assert!(room.are_members_synced());

        kick_member(&room, user(MEMBER), None).await?;
        let lines = requests.beyond_sync();
        let kick = lines.iter().position(|line| line.contains("/kick"));
        let reload = lines.iter().rposition(|line| line.contains("/members"));
        assert!(
            kick.zip(reload).is_some_and(|(kick, reload)| kick < reload),
            "the members should be fetched after the kick: {lines:?}"
        );
        Ok(())
    }

    /// Sliding sync leaves membership changes in the timeline out of the
    /// member store.
    #[tokio::test]
    async fn a_membership_change_in_the_timeline_marks_the_members_stale() -> Result<(), HubError> {
        let (client, room, _) = moderation_room(100, StateWrites::Accept, accepted).await;
        room_members(&room).await?;
        assert!(room.are_members_synced());

        let mut updates = RoomUpdates::default();
        updates.joined.insert(
            owned_room_id!("!moderation:localhost"),
            joined_update_with_timeline(json!({
                "type": "m.room.message",
                "sender": MEMBER,
                "event_id": "$message",
                "origin_server_ts": 4,
                "content": { "msgtype": "m.text", "body": "hi" },
            })),
        );
        forget_changed_members(&client, &updates);
        assert!(room.are_members_synced(), "a message changes no member");

        updates.joined.insert(
            owned_room_id!("!moderation:localhost"),
            joined_update_with_timeline(member_event(MEMBER, "leave")),
        );
        forget_changed_members(&client, &updates);
        assert!(!room.are_members_synced());
        Ok(())
    }

    fn joined_update_with_timeline(event: Value) -> JoinedRoomUpdate {
        let raw = match serde_json::from_value::<Raw<_>>(event) {
            Ok(raw) => raw,
            Err(error) => panic!("invalid event: {error}"),
        };
        let mut update = JoinedRoomUpdate::default();
        update.timeline.events = vec![TimelineEvent::from_plaintext(raw)];
        update
    }
}
