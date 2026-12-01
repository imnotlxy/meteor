//! What a row of the send queue holds, in the encoding only this module reads.

use crate::error::{OpError, Reported};
use meteor_dto::{ChangedIdentityData, ChatSendFailureData, ErrorCode};
use meteor_store::{SendKind, SendRow, SendStage};
use ruma::{OwnedEventId, OwnedTransactionId, OwnedUserId};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashSet;

/// The event a request acts on.
#[derive(Clone, Debug, Hash, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Target {
    Event(OwnedEventId),
    /// Still in the queue. The row of this request has an edge to it, and
    /// this becomes [`Self::Event`] in the transaction that marks it sent.
    Pending(OwnedTransactionId),
}

/// An event on its way, in the clear: encrypting happens for each attempt, as
/// ciphertext isn't worth keeping and the room's keys may have moved on.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct QueuedRequest {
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
    /// Of a large attachment: its upload takes as long as it takes, and the
    /// room's other messages don't wait for it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(super) travels_alone: bool,
    /// The content holds the keys of an encrypted file, so it only goes out
    /// encrypted, whatever else this client believes of the room.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) holds_keys: bool,
    /// Of a message with an attachment: its folder in the outbox. The upload's
    /// row goes when the server has the file, and until the message is out
    /// this is what ties it to its transfer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) attachment: Option<String>,
}

impl QueuedRequest {
    pub(crate) fn new(event_type: impl Into<String>, content: Value) -> Self {
        Self {
            event_type: event_type.into(),
            content,
            target: None,
            sent_as: None,
            discarded: false,
            travels_alone: false,
            holds_keys: false,
            attachment: None,
        }
    }

    pub(crate) fn with_attachment(self, folder: String) -> Self {
        Self {
            attachment: Some(folder),
            ..self
        }
    }

    pub(super) fn traveling_alone(self, travels_alone: bool) -> Self {
        Self {
            travels_alone,
            ..self
        }
    }

    pub(crate) fn acting_on(self, target: Target) -> Self {
        Self {
            target: Some(target),
            ..self
        }
    }

    pub(crate) fn encoded(&self) -> Result<Vec<u8>, serde_json::Error> {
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

/// The outbox folder of the attachment `row` is yet to bring to the room,
/// which a message on its way, or sent and taken back, has no more use for.
pub fn unsent_attachment(row: &SendRow) -> Option<String> {
    if row.kind != SendKind::Message || row.stage == SendStage::Sent {
        return None;
    }
    let request = QueuedRequest::of(row).ok()?;
    request.attachment.filter(|_| !request.discarded)
}

/// A member whose verified identity was replaced, named as the room knew them
/// when the message was held back.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChangedIdentity {
    pub user_id: OwnedUserId,
    pub display_name: String,
}

/// Why a request stopped until the user does something about it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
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
    /// The file is not what the user sent any more.
    FileChanged,
    /// Any other answer that says trying again won't help.
    Refused,
    /// Members the user verified have a new identity, which gets no key
    /// until the user verifies it or withdraws the verification.
    VerifiedIdentityChanged(Vec<ChangedIdentity>),
}

/// `context` says what failed, and is all that is said of it.
impl Reported for SendFailure {
    fn failed(&self, context: &str) -> OpError {
        let code = match self {
            Self::Forbidden | Self::NotJoined => ErrorCode::Forbidden,
            Self::TooLarge => ErrorCode::TooLarge,
            Self::FileChanged => ErrorCode::Invalid,
            Self::Encryption | Self::Refused | Self::VerifiedIdentityChanged(_) => {
                ErrorCode::Unknown
            }
        };
        OpError::new(code, context)
    }
}

impl SendFailure {
    pub(crate) fn encoded(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_default()
    }

    /// What the timeline says about it beyond that it failed.
    pub(super) fn shown(self) -> Option<ChatSendFailureData> {
        match self {
            Self::VerifiedIdentityChanged(changed) => {
                let users = changed.into_iter().map(|changed| ChangedIdentityData {
                    user_id: changed.user_id.to_string(),
                    display_name: changed.display_name,
                });
                Some(ChatSendFailureData::VerifiedIdentityChanged {
                    users: users.collect(),
                })
            }
            _ => None,
        }
    }

    /// Rows that fail to read as a failure failed for all that is known.
    pub fn of(row: &SendRow) -> Self {
        let error = row.error.as_deref().unwrap_or_default();
        serde_json::from_slice(error).unwrap_or(Self::Refused)
    }
}

/// The ways through a room's queue. Messages keep their order, so one that
/// failed holds up those behind it until the user decides. What only changes
/// an event that exists has no order to keep with messages, or with what acts
/// on something else, see [`OrderKey`]. Large media keeps no order at all: its
/// upload could take hours.
#[derive(Clone, Copy, Debug, Hash, PartialEq, Eq)]
pub(super) enum Lane {
    Messages,
    Aggregations,
    Uploads,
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

    pub(super) fn of_row(row: &SendRow) -> Self {
        match Self::of(row.kind) {
            Self::Messages if travels_alone(row) => Self::Uploads,
            lane => lane,
        }
    }
}

fn travels_alone(row: &SendRow) -> bool {
    QueuedRequest::of(row).is_ok_and(|request| request.travels_alone)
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
    let first_message = unsent().find(|row| Lane::of_row(row) == Lane::Messages);
    ready.extend(first_message.filter(|row| row.stage != SendStage::Failed && !is_stuck(row)));
    let mut ahead = HashSet::new();
    let aggregations = unsent().filter(|row| Lane::of(row.kind) == Lane::Aggregations);
    for row in aggregations.filter(|row| row.stage != SendStage::Failed) {
        let is_first = OrderKey::of(row).is_none_or(|key| ahead.insert(key));
        if is_first && !is_stuck(row) {
            ready.push(row);
        }
    }
    let uploads = unsent().filter(|row| Lane::of_row(row) == Lane::Uploads);
    ready.extend(uploads.filter(|row| row.stage != SendStage::Failed && !is_stuck(row)));
    ready
}

#[cfg(test)]
#[path = "request_tests.rs"]
mod tests;
