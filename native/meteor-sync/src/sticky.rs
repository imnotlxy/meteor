//! MSC4354 sticky events as sync brings them: what makes an event sticky, how
//! long it stays so, and which of several events with the same key counts.
//!
//! Servers send the unstable names (`msc4354_sticky`, `msc4354_sticky_key`,
//! `unsigned.msc4354_sticky_duration_ttl_ms`), and the stable ones are read
//! as well for when they switch.
//!
//! What an event asked for doesn't tell whether it is still sticky: a server
//! keeps the sticky object of an event for good, but gives the remaining
//! duration only while the event is sticky, and the sticky events of sync only
//! hold events that are. Either is the server's word that an event is sticky
//! now. Without them an event, as one from a timeline after a gap or from
//! `/messages`, is taken as no longer sticky: its send time against a local
//! clock could make an event the server let expire sticky again.
//!
//! A sticky event with a sticky key is an entry of the room's ephemeral map,
//! keyed by sender, type and sticky key. Of the entries with the same key the
//! one meant to expire last counts, whatever order they arrived in, so every
//! client that saw the same events agrees.

use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, UInt, events::AnySyncTimelineEvent,
    serde::Raw,
};
use serde::Deserialize;
use serde_json::value::RawValue;
use std::{cmp::Ordering, collections::BTreeMap, time::Duration};

/// Servers cut every sticky duration to this, and so does the expiry here.
pub const MAX_STICKY_DURATION: Duration = Duration::from_secs(3600);

/// The query parameter of `/send` and the body field of `/delayed_event` that
/// make an event sticky. Synapse takes the stable name without complaint and
/// sends an event that isn't sticky, so this one has to be used.
pub const STICKY_DURATION_PARAMETER: &str = "org.matrix.msc4354.sticky_duration_ms";

/// The content field holding the sticky key of an event of the ephemeral map.
pub const STICKY_KEY_FIELD: &str = "msc4354_sticky_key";

/// Where an event came from, which decides what tells that it is still sticky.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Arrival {
    /// The sticky events of sync, which hold only events still sticky.
    StickyEvents,
    /// Anywhere else, like a timeline, where only the remaining duration the
    /// server gives tells that an event is still sticky.
    Elsewhere,
}

/// A sticky event, as far as its own fields tell.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StickyEvent {
    pub event_id: OwnedEventId,
    pub sender: OwnedUserId,
    /// `m.room.encrypted` until decrypted.
    pub event_type: String,
    /// `None` for an event outside the ephemeral map, and for one that is
    /// still encrypted, whose key is in the ciphertext.
    pub sticky_key: Option<String>,
    pub origin_server_ts: MilliSecondsSinceUnixEpoch,
    /// As the sender asked for it, which decides the order, see
    /// [`Self::outranks`].
    pub duration_ms: u64,
    /// After this the event is not sticky any more.
    pub expires_at: MilliSecondsSinceUnixEpoch,
}

#[derive(Deserialize)]
struct Head<'a> {
    event_id: OwnedEventId,
    sender: OwnedUserId,
    #[serde(rename = "type")]
    event_type: String,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
    #[serde(rename = "msc4354_sticky")]
    unstable_sticky: Option<StickyField>,
    sticky: Option<StickyField>,
    #[serde(default)]
    unsigned: Unsigned,
    #[serde(borrow)]
    content: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct StickyField {
    duration_ms: UInt,
}

#[derive(Default, Deserialize)]
struct Unsigned {
    #[serde(rename = "msc4354_sticky_duration_ttl_ms")]
    unstable_remaining_ms: Option<UInt>,
    #[serde(rename = "sticky_duration_remaining_ms")]
    remaining_ms: Option<UInt>,
}

impl StickyEvent {
    /// `None` if `event` wasn't sent sticky, or is too malformed to place.
    ///
    /// The server's remaining duration, counted from `received_at`, is what
    /// the event lasts: the server alone knows when it took the event in,
    /// which is where stickiness starts, and it holds against a local clock
    /// that is off. Without it an event of the sticky events of sync lasts
    /// from when it was sent, which can't be later than when it arrived, and
    /// any other event is expired on arrival.
    pub fn parse(
        event: &Raw<AnySyncTimelineEvent>,
        received_at: MilliSecondsSinceUnixEpoch,
        arrival: Arrival,
    ) -> Option<Self> {
        let head = event.deserialize_as_unchecked::<Head<'_>>().ok()?;
        let duration_ms = head.unstable_sticky.or(head.sticky)?.duration_ms;
        if duration_ms == UInt::MIN {
            return None;
        }
        let remaining_ms = head
            .unsigned
            .unstable_remaining_ms
            .or(head.unsigned.remaining_ms);
        let cap = |ms: UInt| u64::from(ms).min(MAX_STICKY_DURATION.as_millis() as u64);
        let expires_at = match (remaining_ms, arrival) {
            (Some(remaining_ms), _) => after(received_at, cap(remaining_ms)),
            (None, Arrival::StickyEvents) => {
                after(head.origin_server_ts.min(received_at), cap(duration_ms))
            }
            (None, Arrival::Elsewhere) => received_at,
        };
        Some(Self {
            sticky_key: head.content.and_then(sticky_key_of),
            event_id: head.event_id,
            sender: head.sender,
            event_type: head.event_type,
            origin_server_ts: head.origin_server_ts,
            duration_ms: duration_ms.into(),
            expires_at,
        })
    }

    /// When the sender's server meant the event to expire, which all clients
    /// see alike, unlike [`Self::expires_at`].
    pub fn intended_expiry(&self) -> u64 {
        u64::from(self.origin_server_ts.get()).saturating_add(self.duration_ms)
    }

    /// Whether this replaces `other` in the ephemeral map: the later intended
    /// expiry wins, and of two alike the greater event ID.
    pub fn outranks(&self, other: &Self) -> bool {
        self.rank_against(other) == Ordering::Greater
    }

    fn rank_against(&self, other: &Self) -> Ordering {
        self.intended_expiry()
            .cmp(&other.intended_expiry())
            .then_with(|| self.event_id.as_str().cmp(other.event_id.as_str()))
    }

    pub fn is_sticky_at(&self, now: MilliSecondsSinceUnixEpoch) -> bool {
        now < self.expires_at
    }

    /// Where the event goes in the ephemeral map, if it is part of it.
    pub fn key(&self) -> Option<EphemeralKey> {
        Some(EphemeralKey {
            sender: self.sender.clone(),
            event_type: self.event_type.clone(),
            sticky_key: self.sticky_key.clone()?,
        })
    }
}

fn after(start: MilliSecondsSinceUnixEpoch, ms: u64) -> MilliSecondsSinceUnixEpoch {
    let end = u64::from(start.get()).saturating_add(ms);
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(end))
}

/// The sticky key in an event's content, under its unstable or stable name.
pub fn sticky_key_of(content: &RawValue) -> Option<String> {
    #[derive(Deserialize)]
    struct Keys {
        #[serde(rename = "msc4354_sticky_key")]
        unstable: Option<serde_json::Value>,
        sticky_key: Option<serde_json::Value>,
    }
    let keys: Keys = serde_json::from_str(content.get()).ok()?;
    let as_string = |value: serde_json::Value| match value {
        serde_json::Value::String(key) => Some(key),
        _ => None,
    };
    keys.unstable
        .and_then(as_string)
        .or_else(|| keys.sticky_key.and_then(as_string))
}

/// A key of a room's ephemeral map.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct EphemeralKey {
    pub sender: OwnedUserId,
    pub event_type: String,
    pub sticky_key: String,
}

/// The entries of one room's ephemeral map at `now`, from all the sticky
/// events known of the room in any order. An entry that expired leaves the
/// one it outranked, if that is still sticky.
pub fn ephemeral_map<'a>(
    events: impl IntoIterator<Item = &'a StickyEvent>,
    now: MilliSecondsSinceUnixEpoch,
) -> BTreeMap<EphemeralKey, &'a StickyEvent> {
    let mut map: BTreeMap<EphemeralKey, &StickyEvent> = BTreeMap::new();
    for event in events {
        if !event.is_sticky_at(now) {
            continue;
        }
        let Some(key) = event.key() else {
            continue;
        };
        match map.get(&key) {
            Some(current) if !event.outranks(current) => {}
            _ => {
                map.insert(key, event);
            }
        }
    }
    map
}

/// When the next of `events` stops being sticky after `now`, which is when
/// a map read at `now` may read differently.
pub fn next_expiry<'a>(
    events: impl IntoIterator<Item = &'a StickyEvent>,
    now: MilliSecondsSinceUnixEpoch,
) -> Option<MilliSecondsSinceUnixEpoch> {
    events
        .into_iter()
        .map(|event| event.expires_at)
        .filter(|expires_at| *expires_at > now)
        .min()
}

#[cfg(test)]
#[path = "sticky_tests.rs"]
mod tests;
