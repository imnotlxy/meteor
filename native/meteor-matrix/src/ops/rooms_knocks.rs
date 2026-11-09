//! Requests to join a room ("knocks"): the pending ones of a room, kept
//! current for whoever asked once, and answering them.

use super::rooms_members::forbidden;
use super::support::{
    complete_members, known_membership, own_user, parse_room, parse_user, reload_after_change,
    session_of, store_failure,
};
use crate::accounts::{Account, AccountEvent};
use crate::rooms::{PendingKnock, RoomKnocks};
use crate::runtime::Session;
use meteor_dto::{HubError, KnockRequestData, KnockRequestsData};
use meteor_rules::text::trimmed_non_empty;
use ruma::{
    OwnedRoomId, OwnedUserId, RoomId, UserId,
    api::client::membership::{ban_user, invite_user, kick_user},
    events::room::power_levels::RoomPowerLevels,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};

/// What was last said of the rooms someone asked about. Those are the rooms
/// worth working out again as sync moves on.
#[derive(Default)]
pub struct WatchedKnocks(tokio::sync::Mutex<BTreeMap<OwnedRoomId, KnockRequestsData>>);

/// What the user's power level allows doing with one request.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct KnockActions {
    can_accept: bool,
    can_decline: bool,
    can_ban: bool,
}

/// Accepting is an invite; declining kicks and banning bans the knocking
/// user, both of which need a higher level than theirs.
fn knock_actions(
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
    requester: &UserId,
) -> KnockActions {
    if own_user_id == requester {
        return KnockActions::default();
    }
    KnockActions {
        can_accept: power_levels.user_can_invite(own_user_id),
        can_decline: power_levels.user_can_kick_user(own_user_id, requester),
        can_ban: power_levels.user_can_ban_user(own_user_id, requester),
    }
}

/// Whether the user could answer any request at all: the invite, kick or ban
/// level, regardless of who knocks.
fn may_answer_knocks(power_levels: &RoomPowerLevels, own_user_id: &UserId) -> bool {
    power_levels.user_can_invite(own_user_id)
        || power_levels.user_can_kick(own_user_id)
        || power_levels.user_can_ban(own_user_id)
}

fn is_followed(knocks: &RoomKnocks, own_user_id: &UserId) -> bool {
    knocks.accepts_knocks && may_answer_knocks(&knocks.power_levels, own_user_id)
}

fn request_data(knock: PendingKnock, actions: KnockActions) -> KnockRequestData {
    KnockRequestData {
        event_id: knock.event_id.to_string(),
        user_id: knock.user_id.to_string(),
        display_name: knock.display_name.filter(|name| !name.trim().is_empty()),
        avatar_url: knock.avatar.map(|url| url.to_string()),
        reason: knock.reason.filter(|reason| !reason.trim().is_empty()),
        timestamp_millis: knock.timestamp_millis,
        is_seen: knock.is_seen,
        can_accept: actions.can_accept,
        can_decline: actions.can_decline,
        can_ban: actions.can_ban,
    }
}

fn sort_newest_first(requests: &mut [KnockRequestData]) {
    requests.sort_by(|a, b| {
        b.timestamp_millis
            .cmp(&a.timestamp_millis)
            .then_with(|| a.user_id.cmp(&b.user_id))
    });
}

fn requests_of(knocks: RoomKnocks, own_user_id: &UserId, room_id: &RoomId) -> KnockRequestsData {
    let followed = is_followed(&knocks, own_user_id);
    let power_levels = knocks.power_levels;
    let shown = knocks.pending.into_iter().filter(|_| followed);
    let mut requests: Vec<_> = shown
        .map(|knock| {
            let actions = knock_actions(&power_levels, own_user_id, &knock.user_id);
            request_data(knock, actions)
        })
        .collect();
    sort_newest_first(&mut requests);
    KnockRequestsData {
        room_id: room_id.to_string(),
        requests,
    }
}

/// The requests of the room as the store has them. The members are completed
/// first, but only where anything can come of it: it takes a request.
async fn current_requests(
    account: &Account,
    session: &Session,
    room_id: &RoomId,
) -> Result<KnockRequestsData, HubError> {
    let own_user_id = own_user(session)?;
    let knocks = session.rooms.knocks(room_id).await.map_err(store_failure)?;
    if !is_followed(&knocks, &own_user_id) {
        return Ok(requests_of(knocks, &own_user_id, room_id));
    }
    let failure = "Failed to load the requests to join";
    complete_members(account, session, room_id, failure).await?;
    let knocks = session.rooms.knocks(room_id).await.map_err(store_failure)?;
    Ok(requests_of(knocks, &own_user_id, room_id))
}

/// The latest requests of the room; changes arrive as `knock_requests` events
/// from here on.
pub async fn room_knock_requests(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<KnockRequestsData, HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let mut watched = session.knocks.0.lock().await;
    let requests = current_requests(account, &session, &room).await?;
    watched.insert(room, requests.clone());
    Ok(requests)
}

/// Works out the requests of the rooms among `rooms` someone asked about and
/// tells of those that read differently now.
pub(crate) async fn publish_knock_requests(
    account: &Account,
    session: &Session,
    rooms: &BTreeSet<OwnedRoomId>,
) {
    let mut watched = session.knocks.0.lock().await;
    for room_id in rooms {
        let Some(published) = watched.get_mut(room_id) else {
            continue;
        };
        match current_requests(account, session, room_id).await {
            Ok(requests) if requests == *published => {}
            Ok(requests) => {
                account.emit(AccountEvent::KnockRequests(requests.clone()));
                *published = requests;
            }
            Err(error) => {
                eprintln!(
                    "meteor: following the requests to join {room_id} failed: {}",
                    error.message
                );
            }
        }
    }
}

/// The pending request of `user_id`, with what the user may do with it now.
async fn pending_request(
    session: &Session,
    room_id: &RoomId,
    user_id: &UserId,
) -> Result<KnockActions, HubError> {
    known_membership(session, room_id).await?;
    let knocks = session.rooms.knocks(room_id).await.map_err(store_failure)?;
    if !knocks.pending.iter().any(|knock| knock.user_id == user_id) {
        return Err(HubError::not_found(
            "The request to join is no longer pending",
        ));
    }
    let own_user_id = own_user(session)?;
    Ok(knock_actions(&knocks.power_levels, &own_user_id, user_id))
}

async fn after_answer(account: &Account, session: &Session, room_id: OwnedRoomId) {
    reload_after_change(session, &room_id).await;
    publish_knock_requests(account, session, &BTreeSet::from([room_id])).await;
}

pub async fn accept_knock_request(
    account: &Arc<Account>,
    room_id: &str,
    user_id: &str,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let user = parse_user(user_id)?;
    let actions = pending_request(&session, &room, &user).await?;
    if !actions.can_accept {
        return Err(forbidden("accept requests to join"));
    }
    let recipient =
        invite_user::v3::InvitationRecipient::UserId(invite_user::v3::InviteUserId::new(user));
    session
        .send_waiting_out_limits(invite_user::v3::Request::new(room.clone(), recipient))
        .await
        .map_err(|error| error.to_hub("Failed to accept the request to join"))?;
    after_answer(account, &session, room).await;
    Ok(())
}

pub async fn decline_knock_request(
    account: &Arc<Account>,
    room_id: &str,
    user_id: &str,
    reason: Option<String>,
    ban: bool,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let user = parse_user(user_id)?;
    let actions = pending_request(&session, &room, &user).await?;
    let reason = trimmed_non_empty(reason);
    if ban {
        if !actions.can_ban {
            return Err(forbidden("ban users"));
        }
        let mut request = ban_user::v3::Request::new(room.clone(), user);
        request.reason = reason;
        session
            .send_waiting_out_limits(request)
            .await
            .map_err(|error| error.to_hub("Failed to decline and ban"))?;
    } else {
        if !actions.can_decline {
            return Err(forbidden("decline requests to join"));
        }
        let mut request = kick_user::v3::Request::new(room.clone(), user);
        request.reason = reason;
        session
            .send_waiting_out_limits(request)
            .await
            .map_err(|error| error.to_hub("Failed to decline the request to join"))?;
    }
    after_answer(account, &session, room).await;
    Ok(())
}

/// Marks the requests of `user_ids` as seen, which is kept per knock event: a
/// later knock by the same user is new again.
pub async fn mark_knock_requests_seen(
    account: &Arc<Account>,
    room_id: &str,
    user_ids: &[String],
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room = parse_room(room_id)?;
    let users: BTreeSet<OwnedUserId> = user_ids
        .iter()
        .filter_map(|user_id| UserId::parse(user_id).ok())
        .collect();
    session
        .rooms
        .mark_knocks_seen(&room, users)
        .await
        .map_err(store_failure)?;
    publish_knock_requests(account, &session, &BTreeSet::from([room])).await;
    Ok(())
}

#[cfg(test)]
#[path = "rooms_knocks_tests.rs"]
mod tests;
