//! A room's member list and moderating its members: kicking, banning and
//! lifting bans, each only as far as the user's power level allows.

use super::support::{
    complete_members, joined_room, members_changed, members_failure, own_user, parse_room,
    parse_user, reload_after_change, session_of, store_failure,
};
use crate::accounts::Account;
use crate::runtime::Session;
use futures_util::{StreamExt, stream};
use matrix_sdk_crypto::{OlmMachine, UserIdentity};
use meteor_dto::{
    ErrorCode, HubError, MessageSenderData, RoomMemberData, RoomMemberMembershipData,
    RoomMemberProfileData, RoomMemberProfilesData, RoomMemberRoleData, RoomMembersData,
    UserVerificationStatusData,
};
use meteor_net::NetError;
use meteor_rules::text::trimmed_non_empty;
use meteor_store::MemberRow;
use ruma::{
    OwnedUserId, RoomId, UserId,
    api::{
        client::{
            membership::{ban_user, kick_user, unban_user},
            state::get_state_event_for_key,
        },
        error::ErrorKind,
    },
    events::{
        StateEventType,
        room::{
            member::{MembershipState, RoomMemberEventContent},
            power_levels::{RoomPowerLevels, UserPowerLevel},
        },
    },
};
use std::sync::Arc;

const PROFILES_FETCHED_AT_ONCE: usize = 8;

/// As many as a picker shows before its search narrows them down.
const SENDERS_OFFERED: u32 = 50;

/// What the user's power level allows doing to one member.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct MemberActions {
    can_kick: bool,
    can_ban: bool,
    can_unban: bool,
    can_change_power_level: bool,
}

/// Every action needs the acting user to outrank the target; only their own
/// power level may be changed without that, and only downwards. Creators of
/// a v12 room have no power level to change. A level outlives the membership,
/// so it may be changed for members who left or were banned too.
fn member_actions(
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

pub(super) fn may_change_power_level(
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
    target_user_id: &UserId,
) -> bool {
    let target_level = power_levels.for_user(target_user_id);
    power_levels.user_can_send_state(own_user_id, StateEventType::RoomPowerLevels)
        && !matches!(target_level, UserPowerLevel::Infinite)
        && (own_user_id == target_user_id || target_level < power_levels.for_user(own_user_id))
}

pub(super) fn power_level_data(level: UserPowerLevel) -> Option<i64> {
    match level {
        UserPowerLevel::Int(level) => Some(level.into()),
        _ => None,
    }
}

fn role_of(level: UserPowerLevel) -> RoomMemberRoleData {
    match power_level_data(level) {
        None => RoomMemberRoleData::Creator,
        Some(100..) => RoomMemberRoleData::Administrator,
        Some(50..) => RoomMemberRoleData::Moderator,
        Some(_) => RoomMemberRoleData::User,
    }
}

fn role_order(role: &RoomMemberRoleData) -> u8 {
    match role {
        RoomMemberRoleData::Creator => 0,
        RoomMemberRoleData::Administrator => 1,
        RoomMemberRoleData::Moderator => 2,
        RoomMemberRoleData::User => 3,
    }
}

fn membership_order(membership: &RoomMemberMembershipData) -> u8 {
    match membership {
        RoomMemberMembershipData::Joined => 0,
        RoomMemberMembershipData::Invited => 1,
        RoomMemberMembershipData::Banned => 2,
        RoomMemberMembershipData::Left => 3,
    }
}

/// The name a member goes by in a room.
pub(super) fn shown_name(user_id: &UserId, display_name: Option<&str>) -> String {
    display_name.unwrap_or(user_id.localpart()).to_owned()
}

/// How far the user trusts the identity of another.
async fn identity_status(machine: &OlmMachine, user_id: &UserId) -> UserVerificationStatusData {
    let Ok(Some(identity)) = machine.get_identity(user_id, None).await else {
        return UserVerificationStatusData::NoIdentity;
    };
    if identity.is_verified() {
        return UserVerificationStatusData::Verified;
    }
    if identity.has_verification_violation() {
        return UserVerificationStatusData::VerificationViolation;
    }
    match identity {
        UserIdentity::Other(other) if other.identity_needs_user_approval() => {
            UserVerificationStatusData::PinViolation
        }
        _ => UserVerificationStatusData::Unverified,
    }
}

pub async fn room_members(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<RoomMembersData, HubError> {
    const FAILURE: &str = "Failed to load room members";
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    complete_members(account, &session, &room_id, FAILURE).await?;
    let own_user_id = own_user(&session)?;
    let roster = session
        .rooms
        .roster(&room_id)
        .await
        .map_err(store_failure)?;
    let machine = session.crypto.machine();
    let mut members = Vec::with_capacity(roster.members.len());
    for member in roster.members {
        let Some(membership) = listed_membership(&member.membership) else {
            continue;
        };
        let is_current_user = member.user_id == own_user_id;
        let verification = if roster.encrypted
            && !is_current_user
            && matches!(
                membership,
                RoomMemberMembershipData::Joined | RoomMemberMembershipData::Invited
            ) {
            identity_status(&machine, &member.user_id).await
        } else {
            UserVerificationStatusData::Unknown
        };
        members.push(member_data(
            member,
            membership,
            &roster.power_levels,
            &own_user_id,
            verification,
        ));
    }
    members.sort_by_cached_key(|member| {
        (
            !member.is_current_user,
            role_order(&member.role),
            membership_order(&member.membership),
            member.display_name.to_lowercase(),
            member.user_id.clone(),
        )
    });
    let power_levels = &roster.power_levels;
    Ok(RoomMembersData {
        members,
        can_change_power_levels: power_levels
            .user_can_send_state(&own_user_id, StateEventType::RoomPowerLevels),
        max_grantable_power_level: power_level_data(power_levels.for_user(&own_user_id)),
        default_power_level: power_levels.users_default.into(),
        can_notify_room: power_levels.user_can_trigger_room_notification(&own_user_id),
    })
}

fn listed_membership(membership: &MembershipState) -> Option<RoomMemberMembershipData> {
    match membership {
        MembershipState::Join => Some(RoomMemberMembershipData::Joined),
        MembershipState::Invite => Some(RoomMemberMembershipData::Invited),
        MembershipState::Ban => Some(RoomMemberMembershipData::Banned),
        MembershipState::Leave => Some(RoomMemberMembershipData::Left),
        _ => None,
    }
}

fn member_data(
    member: MemberRow,
    membership: RoomMemberMembershipData,
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
    verification: UserVerificationStatusData,
) -> RoomMemberData {
    let actions = member_actions(
        power_levels,
        own_user_id,
        &member.user_id,
        &member.membership,
    );
    let level = power_levels.for_user(&member.user_id);
    RoomMemberData {
        display_name: shown_name(&member.user_id, member.display_name.as_deref()),
        avatar_url: member.avatar.map(|url| url.to_string()),
        membership,
        role: role_of(level),
        is_current_user: member.user_id == own_user_id,
        power_level: power_level_data(level),
        can_kick: actions.can_kick,
        can_ban: actions.can_ban,
        can_unban: actions.can_unban,
        can_change_power_level: actions.can_change_power_level,
        verification,
        user_id: member.user_id.to_string(),
    }
}

/// Display names and avatars of a few members, e.g. who reacted to a message,
/// without loading the room's whole member list: the store first, then the
/// member event of each user it lacks.
pub async fn room_member_profiles(
    account: &Arc<Account>,
    room_id: &str,
    user_ids: &[String],
) -> Result<RoomMemberProfilesData, HubError> {
    let session = session_of(account)?;
    let room_id = parse_room(room_id)?;
    super::support::known_membership(&session, &room_id).await?;
    let user_ids = user_ids
        .iter()
        .map(|user_id| {
            UserId::parse(user_id)
                .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let (known, missing) = session
        .rooms
        .known_members(&room_id, user_ids)
        .await
        .map_err(store_failure)?;
    let mut profiles: Vec<_> = known.into_iter().map(stored_profile).collect();
    let fetched = stream::iter(missing)
        .map(|user_id| {
            let session = &session;
            let room_id = &room_id;
            async move {
                let fetched = fetch_member_profile(session, room_id, &user_id).await;
                (user_id, fetched)
            }
        })
        .buffer_unordered(PROFILES_FETCHED_AT_ONCE)
        .collect::<Vec<_>>()
        .await;
    let mut failed_user_ids = Vec::new();
    for (user_id, fetched) in fetched {
        match fetched {
            Ok(Some(profile)) => profiles.push(profile),
            Ok(None) => {}
            Err(ProfileUnavailable) => failed_user_ids.push(user_id.to_string()),
        }
    }
    Ok(RoomMemberProfilesData {
        profiles,
        failed_user_ids,
    })
}

/// Who a search of all rooms can be narrowed to: the people in the user's
/// rooms the store knows of, those last in touch first, whose name or user
/// ID contains `search`. The user is always among them. Members are loaded
/// lazily, so the store may lack some: the user directory finds those, and
/// of those who spoke lately it tells where to look their profiles up.
pub async fn message_senders(
    account: &Arc<Account>,
    search: &str,
) -> Result<Vec<MessageSenderData>, HubError> {
    let session = session_of(account)?;
    let own_user_id = own_user(&session)?;
    let search = search.trim().to_lowercase();
    let wanted = search.clone();
    let mates = session
        .store
        .read(move |tx| tx.room_mates(&wanted, SENDERS_OFFERED))
        .await
        .map_err(store_failure)?;
    let mut senders: Vec<_> = mates
        .into_iter()
        .map(|mate| MessageSenderData {
            profile: RoomMemberProfileData {
                display_name: shown_name(&mate.user_id, mate.display_name.as_deref()),
                avatar_url: mate.avatar.map(|url| url.to_string()),
                user_id: mate.user_id.to_string(),
            },
            profile_room_id: mate.unnamed_in.map(|room_id| room_id.to_string()),
        })
        .collect();
    let lists_user = senders
        .iter()
        .any(|sender| sender.profile.user_id == own_user_id.as_str());
    if !lists_user && own_user_id.as_str().to_lowercase().contains(&search) {
        senders.push(MessageSenderData {
            profile: RoomMemberProfileData {
                display_name: shown_name(&own_user_id, None),
                avatar_url: None,
                user_id: own_user_id.to_string(),
            },
            profile_room_id: None,
        });
    }
    Ok(senders)
}

fn stored_profile(member: MemberRow) -> RoomMemberProfileData {
    RoomMemberProfileData {
        display_name: shown_name(&member.user_id, member.display_name.as_deref()),
        avatar_url: member.avatar.map(|url| url.to_string()),
        user_id: member.user_id.to_string(),
    }
}

/// Asking for a member event failed, and may work later.
struct ProfileUnavailable;

/// `None` when the room has no member event for the user, or the user may
/// not see it.
async fn fetch_member_profile(
    session: &Session,
    room_id: &RoomId,
    user_id: &UserId,
) -> Result<Option<RoomMemberProfileData>, ProfileUnavailable> {
    let request = get_state_event_for_key::v3::Request::new(
        room_id.to_owned(),
        StateEventType::RoomMember,
        user_id.to_string(),
    );
    match session.net.send(request).await {
        Ok(response) => {
            let content =
                serde_json::from_str::<RoomMemberEventContent>(response.event_or_content.get())
                    .map_err(|_| ProfileUnavailable)?;
            let name = content.displayname.filter(|name| !name.is_empty());
            Ok(Some(RoomMemberProfileData {
                user_id: user_id.to_string(),
                display_name: shown_name(user_id, name.as_deref()),
                avatar_url: content.avatar_url.map(|url| url.to_string()),
            }))
        }
        Err(error) if is_out_of_sight(&error) => Ok(None),
        Err(error) => {
            eprintln!("meteor: fetching the member {user_id} of {room_id} failed: {error}");
            Err(ProfileUnavailable)
        }
    }
}

fn is_out_of_sight(error: &NetError) -> bool {
    matches!(
        error.api_kind(),
        Some(ErrorKind::NotFound | ErrorKind::Forbidden)
    )
}

pub async fn kick_room_member(
    account: &Arc<Account>,
    room_id: &str,
    user_id: &str,
    reason: Option<String>,
) -> Result<(), HubError> {
    let target = Target::of(account, room_id, user_id).await?;
    target
        .ensure_allowed(|actions| actions.can_kick, "remove")
        .await?;
    let mut request = kick_user::v3::Request::new(target.room.clone(), target.user.clone());
    request.reason = trimmed_non_empty(reason);
    target
        .session
        .send_waiting_out_limits(request)
        .await
        .map_err(|error| error.to_hub("Failed to remove member"))?;
    target.after_removal("Failed to remove member").await
}

pub async fn ban_room_member(
    account: &Arc<Account>,
    room_id: &str,
    user_id: &str,
    reason: Option<String>,
) -> Result<(), HubError> {
    let target = Target::of(account, room_id, user_id).await?;
    target
        .ensure_allowed(|actions| actions.can_ban, "ban")
        .await?;
    let mut request = ban_user::v3::Request::new(target.room.clone(), target.user.clone());
    request.reason = trimmed_non_empty(reason);
    target
        .session
        .send_waiting_out_limits(request)
        .await
        .map_err(|error| error.to_hub("Failed to ban member"))?;
    target.after_removal("Failed to ban member").await
}

pub async fn unban_room_member(
    account: &Arc<Account>,
    room_id: &str,
    user_id: &str,
) -> Result<(), HubError> {
    let target = Target::of(account, room_id, user_id).await?;
    target
        .ensure_allowed(|actions| actions.can_unban, "unban")
        .await?;
    let request = unban_user::v3::Request::new(target.room.clone(), target.user.clone());
    target
        .session
        .send_waiting_out_limits(request)
        .await
        .map_err(|error| error.to_hub("Failed to unban member"))?;
    reload_after_change(&target.session, &target.room).await;
    Ok(())
}

/// A member someone is about to act on.
struct Target<'a> {
    account: &'a Arc<Account>,
    session: Arc<Session>,
    room: ruma::OwnedRoomId,
    user: OwnedUserId,
}

impl<'a> Target<'a> {
    /// The member is out as far as the server goes.
    async fn after_removal(&self, failure: &str) -> Result<(), HubError> {
        members_changed(&self.session, &self.room, true)
            .await
            .map_err(|error| members_failure(error, failure))?;
        reload_after_change(&self.session, &self.room).await;
        Ok(())
    }

    async fn of(account: &'a Arc<Account>, room_id: &str, user_id: &str) -> Result<Self, HubError> {
        let session = session_of(account)?;
        let room = joined_room(&session, room_id).await?;
        Ok(Self {
            account,
            session,
            room,
            user: parse_user(user_id)?,
        })
    }

    /// Checked against the latest synced power levels, so a level lowered
    /// while a confirmation was open fails here without reaching the server.
    async fn ensure_allowed(
        &self,
        allows: impl Fn(&MemberActions) -> bool,
        action: &str,
    ) -> Result<(), HubError> {
        let failure = "Failed to load the member";
        complete_members(self.account, &self.session, &self.room, failure).await?;
        let (power_levels, membership) = self
            .session
            .rooms
            .target_of_action(&self.room, &self.user)
            .await
            .map_err(store_failure)?;
        let own_user_id = own_user(&self.session)?;
        let actions = member_actions(&power_levels, &own_user_id, &self.user, &membership);
        if allows(&actions) {
            Ok(())
        } else {
            Err(forbidden(&format!("{action} {}", self.user)))
        }
    }
}

pub(super) fn forbidden(action: &str) -> HubError {
    HubError::new(
        ErrorCode::Forbidden,
        format!("Your power level does not allow you to {action} in this room"),
    )
}

#[cfg(test)]
#[path = "rooms_members_tests.rs"]
mod tests;
