//! What the aggregator concludes about one timeline item, before it is
//! worded for Dart.

use crate::calls::{CallOutcome, CallSession};
use meteor_dto::{ChatSendFailureData, MessageDocumentData, MessageEmoteDocumentData};
use meteor_rules::{polls::ResolvedPoll, redactions::Redaction, room_events::RoomEventDraft};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedTransactionId, OwnedUserId,
    events::{AnySyncTimelineEvent, room::message::MessageType, sticker::StickerEventContent},
    serde::Raw,
};
use std::{collections::BTreeSet, sync::Arc};

/// An item of the timeline: an event, or a send queue row not yet back as
/// one.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ItemId {
    Event(OwnedEventId),
    Local(OwnedTransactionId),
}

/// The items a change touched, to project again.
pub type DirtySet = BTreeSet<ItemId>;

/// How far a send queue row has come.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LocalSendState {
    /// Waiting its turn, or retrying after a recoverable failure.
    Queued,
    /// Wedged until the user acts, for the reason given where the user has
    /// more to do about it than to retry or delete.
    Failed(Option<ChatSendFailureData>),
    /// The homeserver took it; its event has not come back yet.
    Sent(OwnedEventId),
}

#[derive(Clone, Debug, PartialEq)]
pub struct ReactionSender {
    pub user_id: OwnedUserId,
    pub timestamp: MilliSecondsSinceUnixEpoch,
}

/// The reactions of one key, the earliest first.
#[derive(Clone, Debug, PartialEq)]
pub struct ReactionGroup {
    pub key: String,
    pub shortcode: Option<String>,
    pub senders: Vec<ReactionSender>,
}

#[derive(Clone, Debug)]
pub enum ItemContent {
    /// With its latest edit applied and sanitized.
    Message(Box<MessageType>),
    Sticker(Box<StickerEventContent>),
    Poll(Box<ResolvedPoll>),
    UnableToDecrypt,
    /// `None` when only the stripped event says that it was deleted.
    Redacted(Option<Redaction>),
    RoomEvent(RoomEventDraft),
    /// The first event of a call, which shows for all of them.
    Call(Box<CallItem>),
}

#[derive(Clone, Debug)]
pub struct CallItem {
    pub session: CallSession,
    pub outcome: CallOutcome,
}

/// A change of an item, like an edit, that the send queue holds until the
/// user retries or deletes it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FailedChange {
    pub transaction_id: OwnedTransactionId,
    pub failure: Option<ChatSendFailureData>,
}

/// One item with everything aggregated onto it.
#[derive(Clone, Debug)]
pub struct ItemModel {
    pub id: ItemId,
    /// The id Dart keys the item by, fixed when the item first shows: a local
    /// echo and the event that replaces it share it, so the bubble is not
    /// remounted.
    pub display_id: String,
    pub event_id: Option<OwnedEventId>,
    pub sender: OwnedUserId,
    pub timestamp: MilliSecondsSinceUnixEpoch,
    pub content: ItemContent,
    /// The document of the HTML a message in `content` is left with, read
    /// when that was sanitized.
    pub document: Option<Arc<MessageDocumentData>>,
    /// The document an emote with HTML also has, with room for its sender.
    pub emote_document: Option<Arc<MessageEmoteDocumentData>>,
    pub original: Raw<AnySyncTimelineEvent>,
    /// The edit `content` shows. A local edit has no event yet, so it only
    /// sets `is_edited`.
    pub latest_edit: Option<Raw<AnySyncTimelineEvent>>,
    pub is_edited: bool,
    pub reply_to: Option<String>,
    pub reactions: Vec<ReactionGroup>,
    pub is_highlighted: bool,
    /// `None` for an event of the log.
    pub send_state: Option<LocalSendState>,
    /// The first of its changes that failed, which shows on it as it has no
    /// bubble of its own.
    pub failed_change: Option<FailedChange>,
}
