//! Stored events as the aggregator takes them in.

use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedTransactionId, OwnedUserId,
    events::AnySyncTimelineEvent, serde::Raw,
};
use serde_json::Value;

/// How an event reached the store. A decrypted event carries its clear type
/// and content in `raw`; `m.relates_to` stays where the wire event had it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Encryption {
    Plain,
    Decrypted,
    Undecryptable,
}

/// One event of the log.
#[derive(Clone, Debug)]
pub struct StoredEvent {
    pub raw: Raw<AnySyncTimelineEvent>,
    pub encryption: Encryption,
}

/// An `m.relates_to` of a kind that aggregates onto its target.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Relation {
    pub(crate) rel_type: String,
    pub(crate) target: OwnedEventId,
    /// The key of an annotation.
    pub(crate) key: Option<String>,
}

/// Orders the events aggregated onto a target the same on every device,
/// whatever order they arrived in.
pub(crate) type EventKey = (MilliSecondsSinceUnixEpoch, OwnedEventId);

/// What aggregation reads of every event. Parsed leniently, field by field:
/// senders control everything below `content`, and one odd field must only
/// cost that field, not the event, let alone the room.
#[derive(Clone, Debug)]
pub(crate) struct Header {
    pub(crate) event_id: OwnedEventId,
    pub(crate) sender: OwnedUserId,
    pub(crate) timestamp: MilliSecondsSinceUnixEpoch,
    pub(crate) event_type: String,
    pub(crate) is_state: bool,
    pub(crate) relation: Option<Relation>,
    pub(crate) redacts: Option<OwnedEventId>,
    /// The event a reply quotes.
    pub(crate) reply_to: Option<String>,
    pub(crate) transaction_id: Option<OwnedTransactionId>,
    /// The homeserver stripped this event for a redaction.
    pub(crate) is_stripped: bool,
}

impl Header {
    /// `None` for what cannot be placed at all: no usable id, sender or
    /// timestamp.
    pub(crate) fn parse(event: &Value) -> Option<Self> {
        let content = event.get("content");
        let unsigned = event.get("unsigned");
        Some(Self {
            event_id: event_id_at(event.get("event_id"))?,
            sender: event.get("sender")?.as_str()?.try_into().ok()?,
            timestamp: MilliSecondsSinceUnixEpoch(
                event.get("origin_server_ts")?.as_u64()?.try_into().ok()?,
            ),
            event_type: event.get("type")?.as_str()?.to_owned(),
            is_state: event.get("state_key").is_some(),
            relation: content.and_then(relation_of),
            redacts: event_id_at(event.get("redacts"))
                .or_else(|| event_id_at(content?.get("redacts"))),
            reply_to: content.and_then(meteor_rules::content::reply_to_event_id),
            transaction_id: unsigned
                .and_then(|unsigned| unsigned.get("transaction_id")?.as_str())
                .map(Into::into),
            is_stripped: unsigned
                .is_some_and(|unsigned| unsigned.get("redacted_because").is_some()),
        })
    }

    pub(crate) fn key(&self) -> EventKey {
        (self.timestamp, self.event_id.clone())
    }

    pub(crate) fn relates_as(&self, rel_type: &str) -> Option<&EventId> {
        self.relation
            .as_ref()
            .filter(|relation| relation.rel_type == rel_type)
            .map(|relation| relation.target.as_ref())
    }
}

fn event_id_at(value: Option<&Value>) -> Option<OwnedEventId> {
    value?.as_str()?.try_into().ok()
}

fn relation_of(content: &Value) -> Option<Relation> {
    let relates_to = content.get("m.relates_to")?;
    Some(Relation {
        rel_type: relates_to.get("rel_type")?.as_str()?.to_owned(),
        target: event_id_at(relates_to.get("event_id"))?,
        key: relates_to
            .get("key")
            .and_then(Value::as_str)
            .map(str::to_owned),
    })
}

/// Reads an event for what it says itself. What the server bundled with it
/// may be short of what ruma insists on, such as `current_user_participated`
/// of a thread, which then costs that summary and not the event.
pub fn read_event(raw: &Raw<AnySyncTimelineEvent>) -> serde_json::Result<AnySyncTimelineEvent> {
    #[cfg(test)]
    READS.with(|reads| reads.set(reads.get() + 1));
    raw.deserialize().or_else(|_| {
        let mut event: Value = raw.deserialize_as_unchecked()?;
        if let Some(unsigned) = event.get_mut("unsigned").and_then(Value::as_object_mut) {
            unsigned.remove("m.relations");
        }
        Raw::<AnySyncTimelineEvent>::from_json_string(event.to_string())?.deserialize()
    })
}

#[cfg(test)]
thread_local! {
    static READS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// How often this thread read an event in full since the last call.
#[cfg(test)]
pub(crate) fn take_reads() -> usize {
    READS.with(std::cell::Cell::take)
}
