//! The rooms connection: rooms, their timelines and account data. The order
//! within a round is what makes a crash harmless: the machine learns of the
//! members first, as nothing brings them up again, and then the whole response
//! goes into the store in one transaction with its position.

use super::{
    members,
    room_changes::SyncedChanges,
    sender_members::senders_of,
    status::Link,
    supervision::{PairEnd, Running, reload_members_of},
};
use crate::crypto::{RoomTimeline, pause};
use crate::ops::{ProfileSign, publish_account_changes};
use crate::rooms::{ApplyOutcome, RoomCountWatch, RowHolds};
use crate::rtc::{is_decline_type, is_notification_type};
use crate::timelines::Commit;
use meteor_dto::{OwnMembershipData, SpaceRoomMembershipData};
use meteor_net::SendOptions;
use meteor_rules::calls::CALL_MEMBER;
use meteor_store::SyncConnection;
use meteor_sync::{
    Connection, Generation, Recovery, RequestInput, RequestToken, SubscriptionChange, SyncBatch,
};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedRoomId, UserId,
    events::{AnySyncTimelineEvent, room::member::MembershipState},
    serde::Raw,
};
use std::{
    collections::{BTreeSet, VecDeque},
    sync::Arc,
    time::Instant,
};
use tokio::sync::mpsc;

use crate::accounts::AccountEvent;

const DEFAULT_KEY: &str = "m.secret_storage.default_key";
const MEMBER_EVENT: &str = "m.room.member";

/// What the rooms connection is asked to subscribe to.
pub(super) enum SubscriptionRequest {
    Open(OwnedRoomId),
    Pin(BTreeSet<OwnedRoomId>),
}

/// The subscriptions wanted, which outlive any one connection.
pub(super) struct RoomSubscriptions {
    requests: mpsc::UnboundedReceiver<SubscriptionRequest>,
    /// Latest last, as many as a connection keeps at most.
    opened: VecDeque<OwnedRoomId>,
    pinned: BTreeSet<OwnedRoomId>,
}

impl RoomSubscriptions {
    pub(super) fn new(requests: mpsc::UnboundedReceiver<SubscriptionRequest>) -> Self {
        Self {
            requests,
            opened: VecDeque::new(),
            pinned: BTreeSet::new(),
        }
    }

    fn take_in(
        &mut self,
        request: SubscriptionRequest,
        connection: &mut Connection,
    ) -> SubscriptionChange {
        match request {
            SubscriptionRequest::Open(room_id) => {
                let change = connection.open_room(&room_id);
                self.opened.retain(|opened| *opened != room_id);
                self.opened.push_back(room_id);
                if self.opened.len() > meteor_sync::MAX_OPENED_ROOMS {
                    self.opened.pop_front();
                }
                change
            }
            SubscriptionRequest::Pin(rooms) => {
                self.pinned = rooms.clone();
                connection.set_pinned_rooms(rooms)
            }
        }
    }

    /// Gives a new connection what the last one had.
    fn hand_to(&self, connection: &mut Connection) {
        connection.set_pinned_rooms(self.pinned.clone());
        for room_id in &self.opened {
            connection.open_room(room_id);
        }
    }
}

/// The answer to the request under way, unless a change of subscriptions
/// needed the request out of the way.
enum Exchange<T> {
    Answered(T),
    Interrupted,
}

/// Runs the connection until it goes down, which only stores failing or the
/// session ending do.
pub(super) async fn run(
    running: &Arc<Running>,
    generation: Generation,
    subscriptions: &mut RoomSubscriptions,
) -> PairEnd {
    let session = &running.session;
    let user_id = session.crypto.machine().user_id().to_owned();
    let pos = session
        .store
        .read(|tx| tx.sync_pos(SyncConnection::Rooms))
        .await;
    let pos = match pos {
        Ok(pos) => pos,
        Err(error) => return PairEnd::Failed(error.to_string()),
    };
    let mut connection = Connection::rooms(&user_id, pos, generation);
    subscriptions.hand_to(&mut connection);
    let mut count_watch = RoomCountWatch::default();
    let mut last_heard = Instant::now();
    let mut recovering = false;
    let mut resumed = true;

    loop {
        let outgoing = connection.next_request(RequestInput {
            to_device_since: None,
            quiet_for: last_heard.elapsed(),
        });
        let outgoing = match outgoing {
            Ok(outgoing) => outgoing,
            Err(busy) => return PairEnd::Failed(format!("{busy:?}")),
        };
        // Whole only here, with the commit that made it so handed on to
        // those who work on it.
        running
            .control()
            .note_whole_list(connection.has_whole_list());
        session.rooms.sync_request_leaves();
        let token = outgoing.token;
        let options = SendOptions::default().with_timeout(outgoing.deadline);
        let sending = session.net.send_with(outgoing.request, options);
        let exchange =
            answer_or_interruption(running, sending, token, &mut connection, subscriptions).await;
        let answer = match exchange {
            Exchange::Answered(answer) => answer,
            Exchange::Interrupted => continue,
        };

        let recovery = match answer {
            Ok(response) => {
                let received_at = MilliSecondsSinceUnixEpoch::now();
                let batch = match connection.on_response(token, response) {
                    Ok(batch) => Arc::new(batch),
                    Err(stale) => return PairEnd::Failed(stale.to_string()),
                };
                last_heard = Instant::now();
                match store_batch(running, batch.clone(), received_at).await {
                    Ok((outcome, holds)) => {
                        if let Err(stale) = connection.commit(batch.id()) {
                            return PairEnd::Failed(stale.to_string());
                        }
                        // A stop may drop this before the next request says so.
                        if !connection.has_whole_list() {
                            running.control().note_whole_list(false);
                            pause::at("rooms.sync.list_not_whole").await;
                        }
                        publish_account_changes(&running.account, session, &batch, &outcome).await;
                        let resumed = std::mem::take(&mut resumed);
                        after_commit(running, &batch, outcome, holds, resumed, &mut count_watch);
                        session.reads.retry_failed(std::mem::take(&mut recovering));
                        follow_security(running, &batch).await;
                        running.progressed(Link::Rooms, connection.is_running());
                        continue;
                    }
                    Err(reason) => {
                        // Kept from the store, so nothing of it counts.
                        let _ = connection.abandon(batch.id());
                        return PairEnd::Failed(reason);
                    }
                }
            }
            Err(error) => {
                let failure = crate::crypto::sync_failure(&error);
                match connection.on_failure(token, failure) {
                    Ok(recovery) => recovery,
                    Err(stale) => return PairEnd::Failed(stale.to_string()),
                }
            }
        };

        recovering = true;
        resumed = true;
        match recovery {
            Recovery::ResetConnection => {
                let cleared = session
                    .store
                    .write_replayable(|tx| tx.clear_sync_pos(SyncConnection::Rooms))
                    .await;
                if let Err(error) = cleared {
                    return PairEnd::Failed(error.to_string());
                }
            }
            Recovery::Retry(backoff) | Recovery::Rejected(backoff) => {
                running.wait_out(Link::Rooms, &connection, backoff).await;
                running.resuming(Link::Rooms, &connection);
            }
            Recovery::Offline => {
                running.until_reachable(Link::Rooms, &connection).await;
                connection.on_reachable();
                running.resuming(Link::Rooms, &connection);
            }
            Recovery::SessionInvalid => return PairEnd::SessionOver,
        }
    }
}

async fn answer_or_interruption<T>(
    running: &Arc<Running>,
    sending: impl Future<Output = T>,
    token: RequestToken,
    connection: &mut Connection,
    subscriptions: &mut RoomSubscriptions,
) -> Exchange<T> {
    tokio::pin!(sending);
    loop {
        tokio::select! {
            answer = &mut sending => return Exchange::Answered(answer),
            Some(request) = subscriptions.requests.recv() => {
                let change = subscriptions.take_in(request, connection);
                reload_members_of(running, change.added);
                if change.interrupt == Some(token) {
                    return match connection.cancel(token) {
                        Ok(()) | Err(_) => Exchange::Interrupted,
                    };
                }
            }
        }
    }
}

async fn store_batch(
    running: &Running,
    batch: Arc<SyncBatch>,
    received_at: MilliSecondsSinceUnixEpoch,
) -> Result<(ApplyOutcome, RowHolds), String> {
    let session = &running.session;
    let members_turns = members::follow_batch(session, &batch)
        .await
        .map_err(|error| error.to_string())?;
    pause::at("rooms.sync.followed").await;
    let applied = session
        .rooms
        .apply_held(batch.clone(), received_at)
        .await
        .map_err(|error| error.to_string())?;
    drop(members_turns);
    if let Err(error) = session.send.settle(&batch).await {
        eprintln!("meteor: taking sent rows off the queue failed: {error}");
    }
    Ok(applied)
}

fn after_commit(
    running: &Running,
    batch: &SyncBatch,
    mut outcome: ApplyOutcome,
    holds: RowHolds,
    resumed: bool,
    count_watch: &mut RoomCountWatch,
) {
    let sticky_rooms = std::mem::take(&mut outcome.sticky_rooms);
    running.session.rtc.sticky.synced(sticky_rooms);
    running
        .session
        .timelines
        .committed(Commit::of(batch, &mut outcome, holds));
    for (room_id, membership) in outcome.membership_changes {
        running
            .account
            .emit(AccountEvent::OwnMembershipChanged(OwnMembershipData {
                room_id: room_id.to_string(),
                membership: membership_data(&membership),
            }));
    }
    let machine = running.session.crypto.machine();
    let own_profile = own_profile_signs(batch, machine.user_id());
    running.session.account.own_profile.note_signs(own_profile);
    running.room_changes.tell(synced_changes(batch, resumed));
    let known = running.session.rooms.snapshot().rows.len();
    if count_watch.on_sync(batch.list_count, known) {
        running.left_elsewhere.request();
    }
}

/// Waits for what comes of the batch, as the next one may continue a
/// verification this one started.
async fn follow_security(running: &Running, batch: &SyncBatch) {
    let security = &running.session.security;
    let default_key_changed = batch
        .account_data
        .iter()
        .filter_map(|event| event.get_field::<String>("type").ok().flatten())
        .any(|event_type| event_type == DEFAULT_KEY);
    if default_key_changed {
        security.recheck_recovery();
    }
    for (room_id, room) in &batch.rooms {
        let Some(room) = &room.room else {
            continue;
        };
        security
            .on_room_timeline(RoomTimeline {
                room_id,
                events: &room.timeline,
                gap_before: room.prev_batch.as_deref().filter(|_| room.limited),
            })
            .await;
        if has_member_event(&room.required_state) || has_member_event(&room.timeline) {
            security.on_members_changed(room_id).await;
        }
    }
}

fn has_member_event<T>(events: &[Raw<T>]) -> bool {
    events.iter().any(|event| {
        event.get_field::<String>("type").ok().flatten().as_deref() == Some(MEMBER_EVENT)
    })
}

/// The state a room comes with tells nothing new, nor does the history a
/// room comes with at first, but a profile change goes into the timeline of
/// every room.
fn own_profile_signs(batch: &SyncBatch, user_id: &UserId) -> Vec<ProfileSign> {
    let told = batch.profiles.get(user_id);
    let from_extension = told.and_then(|update| ProfileSign::from_update(update, user_id));
    let rooms = batch.rooms.values().filter_map(|room| room.room.as_ref());
    let from_timelines = rooms
        .filter(|room| room.initial != Some(true))
        .flat_map(|room| room.timeline.iter())
        .filter_map(|event| ProfileSign::from_member_event(event, user_id));
    from_extension.into_iter().chain(from_timelines).collect()
}

fn synced_changes(batch: &SyncBatch, resumed: bool) -> SyncedChanges {
    let mut changes = SyncedChanges {
        resumed,
        ..SyncedChanges::default()
    };
    for (room_id, room) in &batch.rooms {
        let changed_state = room.room.as_ref().is_some_and(|room| {
            !room.required_state.is_empty() || room.timeline.iter().any(may_change_room_state)
        });
        if changed_state {
            changes.state.insert(room_id.clone());
        }
        if !room.account_data.is_empty() {
            changes.account_data.insert(room_id.clone());
        }
        if let Some(joined) = room
            .room
            .as_ref()
            .filter(|room| room.invite_state.is_none())
        {
            let senders = senders_of(&joined.timeline);
            if !senders.is_empty() {
                changes.senders.insert(room_id.clone(), senders);
            }
        }
        if room
            .room
            .as_ref()
            .is_some_and(|room| room.timeline.iter().any(may_ring))
        {
            changes.calls.insert(room_id.clone());
        }
        if room.room.as_ref().is_some_and(|room| {
            room.timeline.iter().any(may_change_calls)
                || room.required_state.iter().any(is_call_membership)
        }) {
            changes.call_events.insert(room_id.clone());
        }
    }
    changes
}

/// Events of calls, and redactions, which may take one back.
fn may_change_calls(event: &Raw<AnySyncTimelineEvent>) -> bool {
    matches!(
        event.get_field::<String>("type"),
        Ok(Some(event_type))
            if meteor_timeline::calls::is_call_type(&event_type) || event_type == "m.room.redaction"
    )
}

/// The call log reads the current call memberships too, which a sync that
/// skips events brings only as state.
fn is_call_membership<T>(event: &Raw<T>) -> bool {
    event.get_field::<String>("type").ok().flatten().as_deref() == Some(CALL_MEMBER)
}

/// A redaction carries no state key, yet redacting the current name, topic or
/// avatar clears it. Telling which event a redaction targets would take a
/// store lookup per sync, so every redaction counts: a needless reload of an
/// open details page is cheap.
fn may_change_room_state(event: &Raw<AnySyncTimelineEvent>) -> bool {
    let is_state = matches!(event.get_field::<String>("state_key"), Ok(Some(_)));
    is_state
        || matches!(
            event.get_field::<String>("type"),
            Ok(Some(event_type)) if event_type == "m.room.redaction"
        )
}

/// Notifications and declines, and what may hide one: an encrypted event,
/// or a redaction that takes one back.
fn may_ring(event: &Raw<AnySyncTimelineEvent>) -> bool {
    matches!(
        event.get_field::<String>("type"),
        Ok(Some(event_type)) if is_notification_type(&event_type)
            || is_decline_type(&event_type)
            || event_type == "m.room.encrypted"
            || event_type == "m.room.redaction"
    )
}

fn membership_data(membership: &MembershipState) -> SpaceRoomMembershipData {
    match membership {
        MembershipState::Join => SpaceRoomMembershipData::Joined,
        MembershipState::Invite => SpaceRoomMembershipData::Invited,
        MembershipState::Knock => SpaceRoomMembershipData::Knocked,
        MembershipState::Ban => SpaceRoomMembershipData::Banned,
        _ => SpaceRoomMembershipData::Left,
    }
}

#[cfg(test)]
#[path = "rooms_sync_tests.rs"]
mod tests;
