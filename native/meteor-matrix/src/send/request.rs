//! What a row of the send queue holds, in the encoding only this module reads.

use meteor_dto::{ErrorCode, HubError};
use meteor_store::{SendKind, SendRow, SendStage};
use ruma::{OwnedEventId, OwnedTransactionId};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashSet;

/// The event a request acts on.
#[derive(Clone, Debug, Hash, PartialEq, Eq, Serialize, Deserialize)]
pub(super) enum Target {
    Event(OwnedEventId),
    /// Still in the queue. The row of this request has an edge to it, and
    /// this becomes [`Self::Event`] in the transaction that marks it sent.
    Pending(OwnedTransactionId),
}

/// An event on its way, in the clear: encrypting happens for each attempt, as
/// ciphertext isn't worth keeping and the room's keys may have moved on.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct QueuedRequest {
    pub(super) event_type: String,
    pub(super) content: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) target: Option<Target>,
    /// What the server made of it, from [`SendStage::Sent`] on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) sent_as: Option<OwnedEventId>,
    /// The user took it back while it was on its way, so it can't be held
    /// back any more: it goes on being sent, for a redaction waiting behind
    /// it, and nothing shows it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(super) discarded: bool,
}

impl QueuedRequest {
    pub(super) fn new(event_type: impl Into<String>, content: Value) -> Self {
        Self {
            event_type: event_type.into(),
            content,
            target: None,
            sent_as: None,
            discarded: false,
        }
    }

    pub(super) fn acting_on(self, target: Target) -> Self {
        Self {
            target: Some(target),
            ..self
        }
    }

    pub(super) fn encoded(&self) -> Result<Vec<u8>, serde_json::Error> {
        serde_json::to_vec(self)
    }

    pub(super) fn of(row: &SendRow) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(&row.payload)
    }

    /// The event this acts on, once there is one.
    pub(super) fn target_event(&self) -> Option<&OwnedEventId> {
        match &self.target {
            Some(Target::Event(event_id)) => Some(event_id),
            _ => None,
        }
    }
}

/// Why a request stopped until the user does something about it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum SendFailure {
    /// The server said no, usually because the user is not in the room or may
    /// not do this there.
    Forbidden,
    /// The server's limit on what it takes.
    TooLarge,
    /// The room can't take messages from this account any more.
    NotJoined,
    /// Keys couldn't be prepared or the event not encrypted.
    Encryption,
    /// Any other answer that says trying again won't help.
    Refused,
}

impl SendFailure {
    /// `context` says what failed.
    pub fn to_hub(self, context: &str) -> HubError {
        let code = match self {
            Self::Forbidden | Self::NotJoined => ErrorCode::Forbidden,
            Self::TooLarge => ErrorCode::TooLarge,
            Self::Encryption | Self::Refused => ErrorCode::Unknown,
        };
        HubError::new(code, context)
    }

    pub(super) fn encoded(self) -> Vec<u8> {
        serde_json::to_vec(&self).unwrap_or_default()
    }

    /// Rows that fail to read as a failure failed for all that is known.
    pub(super) fn of(row: &SendRow) -> Self {
        let error = row.error.as_deref().unwrap_or_default();
        serde_json::from_slice(error).unwrap_or(Self::Refused)
    }
}

/// The two ways through a room's queue. Messages keep their order, so one that
/// failed holds up those behind it until the user decides. What only changes
/// an event that exists has no order to keep with messages, or with what acts
/// on something else, see [`OrderKey`].
#[derive(Clone, Copy, Debug, Hash, PartialEq, Eq)]
pub(super) enum Lane {
    Messages,
    Aggregations,
}

impl Lane {
    pub(super) fn of(kind: SendKind) -> Self {
        match kind {
            SendKind::Message | SendKind::Upload => Self::Messages,
            SendKind::Edit | SendKind::Reaction | SendKind::Redaction | SendKind::PollResponse => {
                Self::Aggregations
            }
        }
    }
}

/// What aggregations have in common if the later one has to come out on top:
/// the last edit or vote of an event wins, and so does what a reaction's key
/// was toggled to.
#[derive(Clone, Debug, Hash, PartialEq, Eq)]
pub(super) struct OrderKey {
    kind: SendKind,
    target: Target,
    reaction_key: Option<String>,
}

impl OrderKey {
    pub(super) fn of(row: &SendRow) -> Option<Self> {
        let request = QueuedRequest::of(row).ok()?;
        let reaction_key = request.content["m.relates_to"]["key"].as_str();
        Some(Self {
            kind: row.kind,
            target: request.target?,
            reaction_key: reaction_key.map(str::to_owned),
        })
    }
}

/// What can start now out of `rows`, the room's queue in order. `is_stuck`
/// tells whether a row can't start: it waits for another row, or is under way
/// or waiting for the server already.
pub(super) fn ready_rows(rows: &[SendRow], is_stuck: impl Fn(&SendRow) -> bool) -> Vec<&SendRow> {
    let unsent = || rows.iter().filter(|row| row.stage != SendStage::Sent);
    let mut ready = Vec::new();
    let first_message = unsent().find(|row| Lane::of(row.kind) == Lane::Messages);
    ready.extend(first_message.filter(|row| row.stage != SendStage::Failed && !is_stuck(row)));
    let mut ahead = HashSet::new();
    let aggregations = unsent().filter(|row| Lane::of(row.kind) == Lane::Aggregations);
    for row in aggregations.filter(|row| row.stage != SendStage::Failed) {
        let is_first = OrderKey::of(row).is_none_or(|key| ahead.insert(key));
        if is_first && !is_stuck(row) {
            ready.push(row);
        }
    }
    ready
}

#[cfg(test)]
#[path = "request_tests.rs"]
mod tests;
