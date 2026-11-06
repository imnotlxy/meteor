//! Creating rooms and direct chats.

use crate::accounts::{Account, AccountEvent};
use crate::rooms::CreatedRoom;
use crate::runtime::{MembersError, Session, reload_members};
use meteor_dto::{
    CreatedRoomData, ErrorCode, HubError, JoinRuleData, NewRoomAccessData, OwnMembershipData,
    SpaceRoomMembershipData,
};
use meteor_net::{NetError, SendOptions};
use meteor_store::StoreError;
use ruma::{
    OwnedRoomId, OwnedServerName, OwnedUserId, RoomId, UserId,
    api::client::{
        config::{get_global_account_data, set_global_account_data},
        room::{
            Visibility,
            create_room::v3::{Request as CreateRoomRequest, RoomPreset},
        },
        state::send_state_event,
    },
    events::{
        AnyInitialStateEvent, GlobalAccountDataEventType, InitialStateEvent,
        direct::DirectEventContent,
        room::{
            encryption::RoomEncryptionEventContent,
            join_rules::{JoinRule, RoomJoinRulesEventContent},
            member::MembershipState,
        },
        space::{child::SpaceChildEventContent, parent::SpaceParentEventContent},
    },
    serde::Raw,
};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex, PoisonError, Weak},
};

/// Keeps direct chats from being created twice or lost.
#[derive(Default)]
pub struct DirectChatLocks {
    /// Held from looking for a chat with a user until the one created is
    /// marked, which can take long: a user's lock holds up nobody else.
    targets: Mutex<BTreeMap<OwnedUserId, Weak<tokio::sync::Mutex<()>>>>,
    /// Held while `m.direct` is read, changed and written back, which the
    /// server has no way of doing in one step.
    marking: tokio::sync::Mutex<()>,
}

impl DirectChatLocks {
    fn of(&self, user_id: &UserId) -> Arc<tokio::sync::Mutex<()>> {
        let mut targets = self.targets.lock().unwrap_or_else(PoisonError::into_inner);
        targets.retain(|_, lock| lock.strong_count() > 0);
        if let Some(lock) = targets.get(user_id).and_then(Weak::upgrade) {
            return lock;
        }
        let lock = Arc::default();
        targets.insert(user_id.to_owned(), Arc::downgrade(&lock));
        lock
    }

    #[cfg(test)]
    fn remembered(&self) -> usize {
        self.targets
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .len()
    }
}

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
    request.preset = Some(if join_rule == JoinRuleData::Public {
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
    let user_id = UserId::parse(user_id.trim())
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))?;
    let session = session_of(account)?;
    if own_user(&session)? == user_id {
        return Err(HubError::invalid(
            "Cannot create a direct chat with yourself",
        ));
    }

    let target = session.direct_chats.of(&user_id);
    let _one_at_a_time = target.lock().await;
    if let Some(room_id) = live_direct_chat(account, &session, &user_id).await? {
        return Ok(room_id.to_string());
    }

    let mut request = CreateRoomRequest::new();
    request.invite = vec![user_id.clone()];
    request.is_direct = true;
    request.preset = Some(RoomPreset::TrustedPrivateChat);
    request.initial_state = vec![encryption_state()];
    let room_id = send_creation(account, &session, request, "Failed to create direct chat").await?;

    let marking = mark_as_direct(&session, &room_id, &user_id);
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
            let options = SendOptions::waiting_out_rate_limits();
            let reload = reload_members(session, &chat.room_id, options);
            while_running(account, reload)
                .await?
                .map_err(members_failure)?;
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

fn members_failure(error: MembersError) -> HubError {
    match error {
        MembersError::Net(error) => error.to_hub("Failed to load direct chat members"),
        other => HubError::new(ErrorCode::Unknown, other.to_string()),
    }
}

/// `work`, unless the account ends first: nothing else ends what waits for as
/// long as the server asks.
pub(super) async fn while_running<T>(
    account: &Account,
    work: impl Future<Output = T>,
) -> Result<T, HubError> {
    let token = account.tasks().token();
    token
        .run_until_cancelled(work)
        .await
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

#[derive(Debug, thiserror::Error)]
enum StepError {
    #[error(transparent)]
    Net(#[from] NetError),
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("the session has ended")]
    SessionEnded,
}

/// Adds the room to `m.direct`. What sync last said of it can be behind, and
/// writing that back would lose chats, so this starts from the server's copy.
async fn mark_as_direct(
    session: &Session,
    room_id: &RoomId,
    user_id: &UserId,
) -> Result<(), StepError> {
    let own_user = own_user(session).map_err(|_| StepError::SessionEnded)?;
    let _read_change_write = session.direct_chats.marking.lock().await;
    let fetch = get_global_account_data::v3::Request::new(
        own_user.clone(),
        GlobalAccountDataEventType::Direct,
    );
    let persistent = SendOptions::until_cancelled();
    let mut content = match session.net.send_with(fetch, persistent).await {
        Ok(response) => response
            .account_data
            .deserialize_as_unchecked::<DirectEventContent>()?,
        Err(error) if error.code() == ErrorCode::NotFound => DirectEventContent::default(),
        Err(error) => return Err(error.into()),
    };
    content
        .entry(user_id.into())
        .or_default()
        .push(room_id.to_owned());
    let update = set_global_account_data::v3::Request::new(own_user, &content)?;
    session.net.send_with(update, persistent).await?;
    session.rooms.store_direct_chats(room_id, &content).await?;
    Ok(())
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
async fn send_creation(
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

pub(super) fn session_of(account: &Account) -> Result<Arc<Session>, HubError> {
    account
        .session()
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

pub(super) fn own_user(session: &Session) -> Result<OwnedUserId, HubError> {
    session
        .net
        .meta()
        .map(|meta| meta.user_id.clone())
        .ok_or_else(|| HubError::new(ErrorCode::SessionEnded, "Not logged in"))
}

fn own_server(session: &Session) -> Result<Vec<OwnedServerName>, HubError> {
    Ok(vec![own_user(session)?.server_name().to_owned()])
}

pub(super) fn store_failure(error: StoreError) -> HubError {
    HubError::new(ErrorCode::Unknown, error.to_string())
}

/// The localpart of an alias typed as `name`, `#name` or `#name:server`.
fn alias_localpart(alias: &str) -> Option<String> {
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
