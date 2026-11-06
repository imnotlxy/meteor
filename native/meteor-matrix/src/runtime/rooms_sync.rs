//! The rooms connection: rooms, their timelines and account data. The order
//! within a round is what makes a crash harmless: the machine learns of the
//! members first, as nothing brings them up again, and then the whole response
//! goes into the store in one transaction with its position.

use super::{
    members,
    status::Link,
    supervision::{PairEnd, Running, reload_members_of},
};
use crate::ops::publish_account_changes;
use crate::rooms::{ApplyOutcome, RoomCountWatch};
use meteor_dto::{OwnMembershipData, SpaceRoomMembershipData};
use meteor_net::SendOptions;
use meteor_store::SyncConnection;
use meteor_sync::{
    Connection, Generation, Recovery, RequestInput, RequestToken, SubscriptionChange, SyncBatch,
};
use ruma::{MilliSecondsSinceUnixEpoch, OwnedRoomId, events::room::member::MembershipState};
use std::{
    collections::{BTreeSet, VecDeque},
    sync::Arc,
    time::Instant,
};
use tokio::sync::mpsc;

use crate::accounts::AccountEvent;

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

    loop {
        let outgoing = connection.next_request(RequestInput {
            to_device_since: None,
            quiet_for: last_heard.elapsed(),
        });
        let outgoing = match outgoing {
            Ok(outgoing) => outgoing,
            Err(busy) => return PairEnd::Failed(format!("{busy:?}")),
        };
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
                    Ok(outcome) => {
                        if let Err(stale) = connection.commit(batch.id()) {
                            return PairEnd::Failed(stale.to_string());
                        }
                        publish_account_changes(&running.account, session, &batch, &outcome).await;
                        after_commit(running, &batch, outcome, &mut count_watch);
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
) -> Result<ApplyOutcome, String> {
    let session = &running.session;
    members::follow_batch(session, &batch)
        .await
        .map_err(|error| error.to_string())?;
    let outcome = session
        .rooms
        .apply(batch.clone(), received_at)
        .await
        .map_err(|error| error.to_string())?;
    if let Err(error) = session.send.settle(&batch).await {
        eprintln!("meteor: taking sent rows off the queue failed: {error}");
    }
    Ok(outcome)
}

fn after_commit(
    running: &Running,
    batch: &SyncBatch,
    outcome: ApplyOutcome,
    count_watch: &mut RoomCountWatch,
) {
    for (room_id, membership) in outcome.membership_changes {
        running
            .account
            .emit(AccountEvent::OwnMembershipChanged(OwnMembershipData {
                room_id: room_id.to_string(),
                membership: membership_data(&membership),
            }));
    }
    let known = running.session.rooms.snapshot().rows.len();
    if count_watch.on_sync(batch.list_count, known) {
        running.left_elsewhere.request();
    }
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
