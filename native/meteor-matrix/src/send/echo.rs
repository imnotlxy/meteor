//! What the send queue tells about its rows, and what the timeline shows of it.

use super::{
    actions::{POLL_END, POLL_RESPONSE},
    request::{Lane, QueuedRequest, SendFailure, Target},
};
use meteor_store::{SendKind, SendRow, SendStage};
use meteor_timeline::{
    aggregator::{Aggregator, LocalAggregation, LocalEvent},
    item::{DirtySet, ItemId, LocalSendState},
};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedRoomId, OwnedTransactionId, OwnedUserId,
};
use serde_json::Value;

/// A row of the send queue, as far as it is anyone's business.
#[derive(Clone, Debug, PartialEq)]
pub struct LocalEcho {
    pub room_id: OwnedRoomId,
    pub transaction_id: OwnedTransactionId,
    pub kind: SendKind,
    pub event_type: String,
    pub content: Value,
    pub timestamp: MilliSecondsSinceUnixEpoch,
    pub state: LocalSendState,
    /// What it acts on, for what isn't a message of its own.
    pub target: Option<ItemId>,
    /// Where it stands among what goes out one after the other, which a
    /// failure ahead of it stops. `None` for what goes out by itself.
    pub place_in_line: Option<i64>,
}

impl LocalEcho {
    /// `None` for what nothing shows.
    pub(super) fn of(row: &SendRow) -> Option<Self> {
        let request = QueuedRequest::of(row).ok()?;
        if request.discarded || row.kind == SendKind::Upload {
            return None;
        }
        let state = match (row.stage, request.sent_as) {
            (SendStage::Failed, _) => LocalSendState::Failed(SendFailure::of(row).shown()),
            (SendStage::Sent, Some(event_id)) => LocalSendState::Sent(event_id),
            _ => LocalSendState::Queued,
        };
        let target = request.target.map(|target| match target {
            Target::Event(event_id) => ItemId::Event(event_id),
            Target::Pending(transaction_id) => ItemId::Local(transaction_id),
        });
        Some(Self {
            room_id: row.room_id.clone(),
            transaction_id: row.txn_id.clone(),
            kind: row.kind,
            event_type: request.event_type,
            content: request.content,
            timestamp: row.queued_at,
            state,
            target,
            place_in_line: (Lane::of_row(row) == Lane::Messages).then_some(row.seq),
        })
    }

    /// What this does to its target, for what doesn't show on its own.
    pub(super) fn aggregation(&self) -> Option<(ItemId, LocalAggregation)> {
        let target = self.target.clone()?;
        let timestamp = self.timestamp;
        let aggregation = match self.kind {
            SendKind::Edit => LocalAggregation::Edit {
                new_content: self.content.get("m.new_content")?.clone(),
                timestamp,
            },
            SendKind::Reaction => LocalAggregation::Reaction {
                key: self.content["m.relates_to"]["key"].as_str()?.to_owned(),
                shortcode: meteor_rules::reactions::shortcode_from_reaction_content(&self.content),
                timestamp,
            },
            SendKind::Redaction => LocalAggregation::Redaction,
            SendKind::PollResponse if self.event_type == POLL_END => LocalAggregation::PollEnd,
            SendKind::PollResponse => LocalAggregation::PollResponse {
                answers: serde_json::from_value(self.content[POLL_RESPONSE]["answers"].clone())
                    .ok()?,
                timestamp,
            },
            SendKind::Message | SendKind::Upload => return None,
        };
        Some((target, aggregation))
    }
}

/// A change of the send queue.
#[derive(Clone, Debug, PartialEq)]
pub enum SendUpdate {
    /// A row came up or changed.
    Echo(LocalEcho),
    /// The server took a row. Comes before the row goes.
    Sent {
        room_id: OwnedRoomId,
        transaction_id: OwnedTransactionId,
        event_id: OwnedEventId,
    },
    /// A row left the queue: its event came back, or the user discarded it.
    Gone {
        room_id: OwnedRoomId,
        transaction_id: OwnedTransactionId,
    },
    /// What is queued in the room is waiting for the server rather than going
    /// out, or going out again.
    Paused { room_id: OwnedRoomId, paused: bool },
}

/// Shows `update` in the timeline of its room. `own_user_id` sends all of this.
pub fn apply_to_aggregator(
    aggregator: &mut Aggregator,
    own_user_id: &OwnedUserId,
    update: SendUpdate,
) -> DirtySet {
    match update {
        SendUpdate::Echo(echo) => match echo.aggregation() {
            Some((target, aggregation)) => {
                let transaction_id = echo.transaction_id;
                let mut dirty =
                    aggregator.set_local_aggregation(target, transaction_id.clone(), aggregation);
                dirty.extend(aggregator.mark_local_aggregation(&transaction_id, &echo.state));
                dirty
            }
            None if echo.target.is_some() && echo.kind != SendKind::Message => DirtySet::new(),
            None => aggregator.set_local_event(LocalEvent {
                transaction_id: echo.transaction_id,
                sender: own_user_id.clone(),
                event_type: echo.event_type,
                content: echo.content,
                timestamp: echo.timestamp,
                send_state: echo.state,
            }),
        },
        SendUpdate::Sent {
            transaction_id,
            event_id,
            ..
        } => aggregator.mark_sent(transaction_id, event_id),
        SendUpdate::Gone { transaction_id, .. } => {
            let mut dirty = aggregator.remove_local_aggregation(&transaction_id);
            dirty.extend(aggregator.remove_local_event(&transaction_id));
            dirty
        }
        SendUpdate::Paused { .. } => DirtySet::new(),
    }
}
