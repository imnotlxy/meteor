//! Requests to join a room ("knocks"): following the pending ones of rooms
//! whose live timeline is open, and answering them.
//!
//! The list comes from the SDK's `Room::subscribe_to_knock_requests`, which
//! re-reads the knocking members whenever a member event arrives, a request
//! is marked as seen, or sync leaves the members stale. The subscription
//! loads the room's members, so it only runs while the room accepts knocks
//! and the user's power level allows answering them.

use super::lookup::known_room;
use crate::client::session::registry;
use crate::client::session::registry::spawn;
use crate::client::session::registry::{SessionGuard, SessionLocal};
use crate::client::{
    rooms::members::{forbidden, reload_members},
    session::lifecycle::{check_issuing_session, current_client},
};
use crate::dto::{KnockRequestData, KnockRequestsData};
use crate::error::{HubError, HubResult};
use crate::ffi::events;
use futures_util::{StreamExt, pin_mut};
use matrix_sdk::{
    Room,
    room::knock_requests::KnockRequest,
    ruma::{
        OwnedUserId, UserId,
        events::room::{join_rules::JoinRule, power_levels::RoomPowerLevels},
    },
};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, MutexGuard, Weak},
};
use tokio::{select, task::JoinHandle};

/// What the current user's power level allows doing with one request.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(in crate::client) struct KnockRequestActions {
    pub can_accept: bool,
    pub can_decline: bool,
    pub can_ban: bool,
}

#[cfg(test)]
impl KnockRequestActions {
    fn any(self) -> bool {
        self.can_accept || self.can_decline || self.can_ban
    }
}

/// Accepting is an invite; declining kicks and banning bans the knocking
/// user, both of which need a higher level than theirs.
pub(in crate::client) fn knock_request_actions(
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
    requester: &UserId,
) -> KnockRequestActions {
    if own_user_id == requester {
        return KnockRequestActions::default();
    }
    KnockRequestActions {
        can_accept: power_levels.user_can_invite(own_user_id),
        can_decline: power_levels.user_can_kick_user(own_user_id, requester),
        can_ban: power_levels.user_can_ban_user(own_user_id, requester),
    }
}

/// Whether the user could answer any request at all: the invite, kick or ban
/// level, regardless of who knocks.
pub(in crate::client) fn may_answer_knocks(
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
) -> bool {
    power_levels.user_can_invite(own_user_id)
        || power_levels.user_can_kick(own_user_id)
        || power_levels.user_can_ban(own_user_id)
}

pub(in crate::client) fn accepts_knocks(join_rule: Option<&JoinRule>) -> bool {
    matches!(
        join_rule,
        Some(JoinRule::Knock | JoinRule::KnockRestricted(_))
    )
}

#[derive(Default)]
struct FollowedRequests {
    requests: Vec<KnockRequest>,
    published: Option<KnockRequestsData>,
}

/// Follows the requests to join one room while any holder keeps it alive.
pub(in crate::client) struct KnockRequestsFollower {
    task: JoinHandle<()>,
    state: Arc<Mutex<FollowedRequests>>,
}

impl Drop for KnockRequestsFollower {
    fn drop(&mut self) {
        self.task.abort();
    }
}

static FOLLOWERS: SessionLocal<parking_lot::Mutex<HashMap<String, Weak<KnockRequestsFollower>>>> =
    SessionLocal::new(Default::default);

fn followers() -> SessionGuard<HashMap<String, Weak<KnockRequestsFollower>>> {
    FOLLOWERS.current().lock_arc()
}

fn lock(state: &Mutex<FollowedRequests>) -> MutexGuard<'_, FollowedRequests> {
    state
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn follower(room_id: &str) -> Option<Arc<KnockRequestsFollower>> {
    followers().get(room_id).and_then(Weak::upgrade)
}

/// Starts following the requests to join `room`, or joins the follower that
/// already does.
pub(in crate::client) fn follow_room_knock_requests(room: &Room) -> Arc<KnockRequestsFollower> {
    let room_id = room.room_id().to_string();
    let mut followers = followers();
    if let Some(follower) = followers.get(&room_id).and_then(Weak::upgrade) {
        return follower;
    }
    followers.retain(|_, follower| follower.strong_count() > 0);
    let state = Arc::new(Mutex::new(FollowedRequests::default()));
    let follower = Arc::new(KnockRequestsFollower {
        task: spawn(follow_knock_requests(room.clone(), state.clone())),
        state,
    });
    followers.insert(room_id, Arc::downgrade(&follower));
    follower
}

async fn is_followed(room: &Room) -> bool {
    accepts_knocks(room.join_rule().as_ref())
        && may_answer_knocks(&room.power_levels_or_default().await, room.own_user_id())
}

async fn follow_knock_requests(room: Room, state: Arc<Mutex<FollowedRequests>>) {
    let mut room_info = room.subscribe_info();
    loop {
        if !is_followed(&room).await {
            lock(&state).requests.clear();
            publish(&room, &state, Vec::new());
            if room_info.next().await.is_none() {
                return;
            }
            continue;
        }
        let (requests, cleanup) = match room.subscribe_to_knock_requests().await {
            Ok(subscription) => subscription,
            Err(error) => {
                eprintln!(
                    "meteor: following the requests to join {} failed: {error}",
                    room.room_id()
                );
                if room_info.next().await.is_none() {
                    return;
                }
                continue;
            }
        };
        let _cleanup = AbortOnDrop(cleanup);
        pin_mut!(requests);
        loop {
            select! {
                next = requests.next() => match next {
                    Some(requests) => lock(&state).requests = requests,
                    None => break,
                },
                // Also how changed power levels reach the actions offered.
                info = room_info.next() => {
                    if info.is_none() {
                        return;
                    }
                    if !is_followed(&room).await {
                        break;
                    }
                }
            }
            let requests = lock(&state).requests.clone();
            let data = project(&room, &requests).await;
            publish(&room, &state, data);
        }
    }
}

struct AbortOnDrop(JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn project(room: &Room, requests: &[KnockRequest]) -> Vec<KnockRequestData> {
    let power_levels = room.power_levels_or_default().await;
    let mut data = requests
        .iter()
        .map(|request| {
            knock_request_data(
                request,
                knock_request_actions(
                    &power_levels,
                    room.own_user_id(),
                    &request.member_info.user_id,
                ),
            )
        })
        .collect::<Vec<_>>();
    sort_newest_first(&mut data);
    data
}

fn sort_newest_first(requests: &mut [KnockRequestData]) {
    requests.sort_by(|a, b| {
        b.timestamp_millis
            .cmp(&a.timestamp_millis)
            .then_with(|| a.user_id.cmp(&b.user_id))
    });
}

pub(in crate::client) fn knock_request_data(
    request: &KnockRequest,
    actions: KnockRequestActions,
) -> KnockRequestData {
    let member = &request.member_info;
    KnockRequestData {
        event_id: request.event_id.to_string(),
        user_id: member.user_id.to_string(),
        display_name: member
            .display_name
            .clone()
            .filter(|name| !name.trim().is_empty()),
        avatar_url: member.avatar_url.as_ref().map(ToString::to_string),
        reason: member
            .reason
            .clone()
            .filter(|reason| !reason.trim().is_empty()),
        timestamp_millis: request.timestamp.map(u64::from),
        is_seen: request.is_seen,
        can_accept: actions.can_accept,
        can_decline: actions.can_decline,
        can_ban: actions.can_ban,
    }
}

fn publish(room: &Room, state: &Mutex<FollowedRequests>, requests: Vec<KnockRequestData>) {
    let data = KnockRequestsData {
        room_id: room.room_id().to_string(),
        requests,
    };
    let mut state = lock(state);
    if state.published.as_ref() == Some(&data) {
        return;
    }
    // Emitted under the lock so two updates cannot reach Dart out of order.
    events::knock_requests(&registry::running(), &data);
    state.published = Some(data);
}

/// The latest requests of the room; changes arrive as `knock_requests` events
/// while its live timeline is open.
pub fn room_knock_requests(room_id: &str) -> KnockRequestsData {
    follower(room_id)
        .and_then(|follower| lock(&follower.state).published.clone())
        .unwrap_or_else(|| KnockRequestsData {
            room_id: room_id.to_owned(),
            requests: Vec::new(),
        })
}

/// The pending request of `user_id`, with what the user may do with it now.
async fn pending_request(
    room_id: &str,
    user_id: &str,
) -> HubResult<(KnockRequest, KnockRequestActions)> {
    let not_pending = || HubError::not_found("The request to join is no longer pending");
    let follower = follower(room_id).ok_or_else(not_pending)?;
    let request = lock(&follower.state)
        .requests
        .iter()
        .find(|request| request.member_info.user_id.as_str() == user_id)
        .cloned()
        .ok_or_else(not_pending)?;
    let room = request_room(&request).await?;
    let actions = knock_request_actions(
        &room.power_levels_or_default().await,
        room.own_user_id(),
        &request.member_info.user_id,
    );
    Ok((request, actions))
}

async fn request_room(request: &KnockRequest) -> HubResult<Room> {
    known_room(&*current_client().await?, request.room_id().as_str())
}

fn non_empty_reason(reason: Option<String>) -> Option<String> {
    reason
        .map(|reason| reason.trim().to_owned())
        .filter(|reason| !reason.is_empty())
}

pub async fn accept_knock_request(room_id: &str, user_id: &str) -> HubResult<()> {
    let (request, actions) = pending_request(room_id, user_id).await?;
    if !actions.can_accept {
        return Err(forbidden("accept requests to join"));
    }
    check_issuing_session()?;
    request
        .accept()
        .await
        .map_err(|error| HubError::sdk("Failed to accept the request to join", &error))?;
    reload_members(&request_room(&request).await?).await;
    Ok(())
}

pub async fn decline_knock_request(
    room_id: &str,
    user_id: &str,
    reason: Option<String>,
    ban: bool,
) -> HubResult<()> {
    let (request, actions) = pending_request(room_id, user_id).await?;
    let reason = non_empty_reason(reason);
    if ban {
        if !actions.can_ban {
            return Err(forbidden("ban users"));
        }
        check_issuing_session()?;
        request
            .decline_and_ban(reason.as_deref())
            .await
            .map_err(|error| HubError::sdk("Failed to decline and ban", &error))?;
    } else {
        if !actions.can_decline {
            return Err(forbidden("decline requests to join"));
        }
        check_issuing_session()?;
        request
            .decline(reason.as_deref())
            .await
            .map_err(|error| HubError::sdk("Failed to decline the request to join", &error))?;
    }
    reload_members(&request_room(&request).await?).await;
    Ok(())
}

/// Marks the requests of `user_ids` as seen, which the SDK keeps per knock
/// event: a later knock by the same user is new again.
pub async fn mark_knock_requests_seen(room_id: &str, user_ids: Vec<String>) -> HubResult<()> {
    let Some(follower) = follower(room_id) else {
        return Ok(());
    };
    let requests = lock(&follower.state).requests.clone();
    let user_ids = requests
        .iter()
        .filter(|request| !request.is_seen)
        .map(|request| request.member_info.user_id.clone())
        .filter(|user_id| user_ids.iter().any(|seen| seen == user_id.as_str()))
        .collect::<Vec<OwnedUserId>>();
    let Some(request) = requests.first() else {
        return Ok(());
    };
    if user_ids.is_empty() {
        return Ok(());
    }
    request_room(request)
        .await?
        .mark_knock_requests_as_seen(&user_ids)
        .await
        .map_err(|error| HubError::sdk("Failed to mark requests to join as seen", &error))
}

#[cfg(test)]
mod tests {
    use super::{
        KnockRequestActions, accepts_knocks, knock_request_actions, may_answer_knocks,
        sort_newest_first,
    };
    use crate::dto::KnockRequestData;
    use matrix_sdk::ruma::{
        events::room::{
            join_rules::{AllowRule, JoinRule, Restricted},
            power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent},
        },
        owned_room_id, owned_user_id,
        room_version_rules::AuthorizationRules,
    };
    use serde_json::{Value, json};

    fn power_levels(overrides: Value) -> RoomPowerLevels {
        let mut content = json!({
            "users": { "@admin:x": 100, "@mod:x": 50, "@high_knocker:x": 60 },
        });
        if let (Some(content), Some(overrides)) = (content.as_object_mut(), overrides.as_object()) {
            content.extend(overrides.clone());
        }
        let content = match serde_json::from_value::<RoomPowerLevelsEventContent>(content) {
            Ok(content) => content,
            Err(error) => panic!("invalid power levels: {error}"),
        };
        RoomPowerLevels::new(content.into(), &AuthorizationRules::V1, [])
    }

    #[test]
    fn answering_follows_the_invite_kick_and_ban_levels() {
        let levels = power_levels(json!({}));
        let admin = owned_user_id!("@admin:x");
        let moderator = owned_user_id!("@mod:x");
        let member = owned_user_id!("@member:x");
        let knocker = owned_user_id!("@knocker:x");

        let all = KnockRequestActions {
            can_accept: true,
            can_decline: true,
            can_ban: true,
        };
        assert_eq!(knock_request_actions(&levels, &admin, &knocker), all);
        assert_eq!(knock_request_actions(&levels, &moderator, &knocker), all);
        // Inviting needs level 0 by default, kicking and banning 50.
        assert_eq!(
            knock_request_actions(&levels, &member, &knocker),
            KnockRequestActions {
                can_accept: true,
                ..Default::default()
            }
        );
    }

    #[test]
    fn only_a_higher_level_may_decline_or_ban() {
        let levels = power_levels(json!({}));
        let moderator = owned_user_id!("@mod:x");
        let high_knocker = owned_user_id!("@high_knocker:x");
        assert_eq!(
            knock_request_actions(&levels, &moderator, &high_knocker),
            KnockRequestActions {
                can_accept: true,
                ..Default::default()
            }
        );
    }

    #[test]
    fn raised_thresholds_hide_the_actions() {
        let levels = power_levels(json!({ "invite": 50, "kick": 75, "ban": 100 }));
        let moderator = owned_user_id!("@mod:x");
        let member = owned_user_id!("@member:x");
        let knocker = owned_user_id!("@knocker:x");
        assert_eq!(
            knock_request_actions(&levels, &moderator, &knocker),
            KnockRequestActions {
                can_accept: true,
                ..Default::default()
            }
        );
        assert!(!knock_request_actions(&levels, &member, &knocker).any());
        assert!(may_answer_knocks(&levels, &moderator));
        assert!(!may_answer_knocks(&levels, &member));
    }

    #[test]
    fn nobody_answers_their_own_request() {
        let levels = power_levels(json!({}));
        let admin = owned_user_id!("@admin:x");
        assert!(!knock_request_actions(&levels, &admin, &admin).any());
    }

    #[test]
    fn only_knock_rules_are_followed() {
        let restricted =
            Restricted::new(vec![AllowRule::room_membership(owned_room_id!("!space:x"))]);
        assert!(accepts_knocks(Some(&JoinRule::Knock)));
        assert!(accepts_knocks(Some(&JoinRule::KnockRestricted(
            restricted.clone()
        ))));
        assert!(!accepts_knocks(Some(&JoinRule::Restricted(restricted))));
        assert!(!accepts_knocks(Some(&JoinRule::Invite)));
        assert!(!accepts_knocks(Some(&JoinRule::Public)));
        assert!(!accepts_knocks(None));
    }

    fn request(user_id: &str, timestamp_millis: Option<u64>) -> KnockRequestData {
        KnockRequestData {
            event_id: format!("$knock-{user_id}"),
            user_id: user_id.to_owned(),
            display_name: None,
            avatar_url: None,
            reason: None,
            timestamp_millis,
            is_seen: false,
            can_accept: true,
            can_decline: true,
            can_ban: true,
        }
    }

    #[test]
    fn requests_are_listed_newest_first() {
        let mut requests = vec![
            request("@a:x", Some(1)),
            request("@c:x", None),
            request("@b:x", Some(3)),
            request("@d:x", Some(3)),
        ];
        sort_newest_first(&mut requests);
        let order = requests
            .iter()
            .map(|request| request.user_id.as_str())
            .collect::<Vec<_>>();
        assert_eq!(order, ["@b:x", "@d:x", "@a:x", "@c:x"]);
    }
}
