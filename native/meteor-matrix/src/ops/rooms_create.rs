//! Creating rooms and direct chats.

use super::direct::mark_direct;
use super::rooms_settings::default_room_version;
use super::support::{
    StepError, complete_members, own_user, parse_user, session_of, store_failure, while_running,
};
use crate::accounts::{Account, AccountEvent};
use crate::rooms::CreatedRoom;
use crate::rtc::{CALL_SLOT_ID, RTC_SLOT, creation_power_levels, open_slot_content};
use crate::runtime::Session;
use meteor_dto::{
    CreatedRoomData, ErrorCode, HubError, JoinRuleData, NewRoomAccessData, OwnMembershipData,
    SpaceRoomMembershipData,
};
use meteor_net::SendOptions;
use ruma::{
    OwnedRoomId, OwnedServerName, RoomId, UserId,
    api::client::{
        room::{
            Visibility,
            create_room::{
                RoomPowerLevelsContentOverride,
                v3::{Request as CreateRoomRequest, RoomPreset},
            },
        },
        state::send_state_event,
    },
    events::{
        AnyInitialStateEvent, InitialStateEvent,
        room::{
            encryption::RoomEncryptionEventContent,
            join_rules::{JoinRule, RoomJoinRulesEventContent},
            member::MembershipState,
        },
        space::{child::SpaceChildEventContent, parent::SpaceParentEventContent},
    },
    serde::Raw,
};
use std::sync::Arc;

const MEMBERS_FAILURE: &str = "Failed to load direct chat members";

/// A room as the user described it.
pub struct NewRoom {
    pub name: String,
    pub topic: Option<String>,
    pub alias: Option<String>,
    pub invitees: Vec<String>,
    pub access: NewRoomAccessData,
    pub is_encrypted: bool,
    pub parent_space: Option<String>,
}

pub async fn create_room(
    account: &Arc<Account>,
    new: NewRoom,
) -> Result<CreatedRoomData, HubError> {
    let NewRoomAccessData {
        join_rule,
        publish_in_directory,
    } = new.access;
    let asks_to_join = match join_rule {
        JoinRuleData::Public | JoinRuleData::Invite => false,
        JoinRuleData::Knock => true,
        JoinRuleData::Restricted | JoinRuleData::KnockRestricted | JoinRuleData::Other => {
            return Err(HubError::invalid(
                "New rooms are open to anyone, invite-only, or ask to join",
            ));
        }
    };
    let name = new.name.trim();
    if name.is_empty() {
        return Err(HubError::invalid("Room name cannot be empty"));
    }
    let parent_space = new
        .parent_space
        .map(|space_id| {
            RoomId::parse(space_id)
                .map_err(|error| HubError::invalid(format!("Invalid space id: {error}")))
        })
        .transpose()?;
    let invite = new
        .invitees
        .iter()
        .map(|user_id| {
            UserId::parse(user_id.trim())
                .map_err(|error| HubError::invalid(format!("Invalid invitee user id: {error}")))
        })
        .collect::<Result<Vec<_>, _>>()?;

    let session = session_of(account)?;
    if let Some(space_id) = &parent_space
        && !session
            .rooms
            .can_manage_children(space_id)
            .await
            .map_err(store_failure)?
    {
        return Err(HubError::new(
            ErrorCode::Forbidden,
            "You cannot add rooms to this space",
        ));
    }

    let invited = u64::try_from(invite.len()).unwrap_or(u64::MAX);
    let mut request = CreateRoomRequest::new();
    request.name = Some(name.to_owned());
    request.topic = new
        .topic
        .map(|topic| topic.trim().to_owned())
        .filter(|topic| !topic.is_empty());
    request.room_alias_name = new.alias.as_deref().and_then(alias_localpart);
    request.invite = invite;
    let is_public = join_rule == JoinRuleData::Public;
    request.preset = Some(if is_public {
        RoomPreset::PublicChat
    } else {
        RoomPreset::PrivateChat
    });
    request.visibility = if publish_in_directory {
        Visibility::Public
    } else {
        Visibility::Private
    };
    if asks_to_join {
        request.initial_state.push(
            InitialStateEvent::with_empty_state_key(RoomJoinRulesEventContent::new(
                JoinRule::Knock,
            ))
            .to_raw_any(),
        );
    }
    if new.is_encrypted {
        request.initial_state.push(encryption_state());
    }
    if let Some(space_id) = &parent_space {
        let mut parent = SpaceParentEventContent::new(own_server(&session)?);
        parent.canonical = true;
        request
            .initial_state
            .push(InitialStateEvent::new(space_id.clone(), parent).to_raw_any());
    }

    if !is_public {
        request
            .initial_state
            .push(call_slot_state(new.is_encrypted)?);
    }
    request.power_level_content_override = Some(power_levels(&session).await?);
    let room_id = send_creation(account, &session, request, "Failed to create room").await?;
    let added_to_space = match &parent_space {
        Some(space_id) => {
            let linking = add_to_space(&session, space_id, &room_id);
            settled(account, linking, "added to its space").await
        }
        None => true,
    };
    let created = CreatedRoom {
        room_id: room_id.clone(),
        name: name.to_owned(),
        is_encrypted: new.is_encrypted,
        is_direct: false,
        invited,
    };
    list_created(account, &session, created).await?;
    Ok(CreatedRoomData {
        room_id: room_id.to_string(),
        added_to_space,
    })
}

/// The live direct chat with `user_id`, created if there is none. Runs one at
/// a time per person, so that two calls for them end up in the same room.
pub async fn create_direct_chat(account: &Arc<Account>, user_id: &str) -> Result<String, HubError> {
    let user_id = parse_user(user_id)?;
    let session = session_of(account)?;
    if own_user(&session)? == user_id {
        return Err(HubError::invalid(
            "Cannot create a direct chat with yourself",
        ));
    }

    let target = session.direct_chats.targets.of(&*user_id);
    let _one_at_a_time = target.lock().await;
    if let Some(room_id) = live_direct_chat(account, &session, &user_id).await? {
        return Ok(room_id.to_string());
    }

    let mut request = CreateRoomRequest::new();
    request.invite = vec![user_id.clone()];
    request.is_direct = true;
    request.preset = Some(RoomPreset::TrustedPrivateChat);
    request.initial_state = vec![encryption_state(), call_slot_state(true)?];
    request.power_level_content_override = Some(power_levels(&session).await?);
    let room_id = send_creation(account, &session, request, "Failed to create direct chat").await?;

    let marking = mark_direct(
        &session,
        &room_id,
        std::slice::from_ref(&user_id),
        SendOptions::until_cancelled(),
    );
    let is_direct = settled(account, marking, "marked as a direct chat").await;
    let created = CreatedRoom {
        room_id: room_id.clone(),
        name: user_id.to_string(),
        is_encrypted: true,
        is_direct,
        invited: 1,
    };
    list_created(account, &session, created).await?;
    Ok(room_id.to_string())
}

/// Whether a step after the creation went through. The room exists by now, so
/// these steps wait out rate limits and server errors instead of leaving it
/// half set up, and a step that fails for good doesn't take the room back. An
/// account that ends takes the step along, as nothing else ends it.
async fn settled<E: std::fmt::Display>(
    account: &Account,
    step: impl Future<Output = Result<(), E>>,
    done: &str,
) -> bool {
    match account.tasks().token().run_until_cancelled(step).await {
        Some(Ok(())) => true,
        Some(Err(error)) => {
            eprintln!("meteor: the new room could not be {done}: {error}");
            false
        }
        None => false,
    }
}

/// The direct chat with `user_id` that was active most recently among those
/// they are still in or invited to. `m.direct` keeps listing a chat they left,
/// where nobody would read the message any more. What the store says of them
/// only counts for a room whose members are all known.
async fn live_direct_chat(
    account: &Account,
    session: &Session,
    user_id: &UserId,
) -> Result<Option<OwnedRoomId>, HubError> {
    let chats = session
        .rooms
        .direct_chats_with(user_id)
        .await
        .map_err(store_failure)?;
    for chat in chats {
        if !chat.members_complete {
            complete_members(account, session, &chat.room_id, MEMBERS_FAILURE).await?;
        }
        let membership = session
            .rooms
            .membership_of(&chat.room_id, user_id)
            .await
            .map_err(store_failure)?;
        if matches!(
            membership,
            Some(MembershipState::Join | MembershipState::Invite)
        ) {
            return Ok(Some(chat.room_id));
        }
    }
    Ok(None)
}

async fn add_to_space(
    session: &Session,
    space_id: &RoomId,
    child_id: &RoomId,
) -> Result<(), StepError> {
    let server = own_server(session).map_err(|_| StepError::SessionEnded)?;
    let child = SpaceChildEventContent::new(server);
    let request =
        send_state_event::v3::Request::new(space_id.to_owned(), &child_id.to_owned(), &child)?;
    let persistent = SendOptions::until_cancelled();
    session.net.send_with(request, persistent).await?;
    Ok(())
}

/// A rate limit is the one failure that says no room came of the request, so
/// it alone is waited out: sending again after anything else could make two.
pub(super) async fn send_creation(
    account: &Account,
    session: &Session,
    request: CreateRoomRequest,
    failure: &str,
) -> Result<OwnedRoomId, HubError> {
    let options = SendOptions::waiting_out_rate_limits();
    let response = while_running(account, session.net.send_with(request, options)).await?;
    Ok(response.map_err(|error| error.to_hub(failure))?.room_id)
}

/// What sync would have told, had it been first.
async fn list_created(
    account: &Account,
    session: &Session,
    created: CreatedRoom,
) -> Result<(), HubError> {
    let room_id = created.room_id.to_string();
    let added = session
        .rooms
        .add_created(created)
        .await
        .map_err(store_failure)?;
    if added {
        account.emit(AccountEvent::OwnMembershipChanged(OwnMembershipData {
            room_id,
            membership: SpaceRoomMembershipData::Joined,
        }));
    }
    Ok(())
}

fn encryption_state() -> Raw<AnyInitialStateEvent> {
    InitialStateEvent::with_empty_state_key(RoomEncryptionEventContent::with_recommended_defaults())
        .to_raw_any()
}

/// Private rooms are open for calls from the start, public ones only once
/// an admin or moderator opens them.
fn call_slot_state(encrypted: bool) -> Result<Raw<AnyInitialStateEvent>, HubError> {
    let event = serde_json::json!({
        "type": RTC_SLOT,
        "state_key": CALL_SLOT_ID,
        "content": open_slot_content(encrypted),
    });
    serde_json::value::to_raw_value(&event)
        .map(Raw::from_json)
        .map_err(|error| HubError::invalid(error.to_string()))
}

/// The power levels of a new room, which let every member write call
/// memberships. Where room creators outrank admins, upgrading the room is
/// left to them, as the server would have it.
async fn power_levels(session: &Session) -> Result<Raw<RoomPowerLevelsContentOverride>, HubError> {
    let creators_outrank_admins = default_room_version(session)
        .await
        .and_then(|version| version.rules())
        .is_some_and(|rules| rules.authorization.explicitly_privilege_room_creators);
    let tombstone = if creators_outrank_admins { 150 } else { 100 };
    serde_json::value::to_raw_value(&creation_power_levels(tombstone))
        .map(Raw::from_json)
        .map_err(|error| HubError::invalid(error.to_string()))
}

fn own_server(session: &Session) -> Result<Vec<OwnedServerName>, HubError> {
    Ok(vec![own_user(session)?.server_name().to_owned()])
}

/// The localpart of an alias typed as `name`, `#name` or `#name:server`.
pub(super) fn alias_localpart(alias: &str) -> Option<String> {
    let localpart = alias
        .trim()
        .trim_start_matches('#')
        .split(':')
        .next()
        .unwrap_or_default()
        .trim();
    (!localpart.is_empty()).then(|| localpart.to_owned())
}

#[cfg(test)]
#[path = "rooms_create_tests.rs"]
mod tests;
