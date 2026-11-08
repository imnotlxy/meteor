//! Ringing others into a call and being rung (MSC4075), and declining.
//!
//! Whoever starts a call sends a notification: `ring` in a direct chat,
//! `notification` elsewhere, as Element Call does. It is sticky for a little
//! longer than its lifetime where the server makes events sticky, keyed by
//! the call's slot, so that another notification of the same caller and call
//! replaces it, and one without the fields of a notification takes it back.
//!
//! A notification rings a user it mentions, or everyone when it mentions the
//! room and its sender may notify the room. It rings for as long as its
//! lifetime lasts, counted from the sender's clock unless that is more than
//! [`SENDER_CLOCK_SLACK`] ahead of the server's, and never longer than
//! [`MAX_NOTIFICATION_LIFETIME`], nor longer than that after it arrived. It
//! stops before then once the user declined it, from any of their devices,
//! once any of their devices joined or left the call after it was sent, and
//! once its caller is not in the call: the caller hung up, or the call ended.
//!
//! The reference implementations name the events as MSC4075 and MSC4310 did
//! before they were merged, and send what is read here beyond the MSC: the
//! `notification_type`, `m.call.intent`, `slot_id` and a reference to the
//! caller's membership. The stable names are read as well.

use super::members::{CALL_SLOT_ID, CallIntent, CallMembers, is_call_slot};
use meteor_sync::sticky::STICKY_KEY_FIELD;
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, UInt, UserId,
    events::AnySyncTimelineEvent, serde::JsonObject, serde::Raw,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};

/// The notification event as servers and clients send it so far.
pub const RTC_NOTIFICATION: &str = "org.matrix.msc4075.rtc.notification";
const STABLE_RTC_INVITE: &str = "m.rtc.invite";
/// The decline event as servers and clients send it so far.
pub const RTC_DECLINE: &str = "org.matrix.msc4310.rtc.decline";
const STABLE_RTC_DECLINE: &str = "m.rtc.decline";

/// How long a notification sent here rings: as MSC4075 recommends, and as
/// Element Call sends them.
pub const NOTIFICATION_LIFETIME: Duration = Duration::from_secs(90);
/// The longest a notification may ring, whatever it says.
pub const MAX_NOTIFICATION_LIFETIME: Duration = Duration::from_secs(120);
/// How far the sender's clock may be ahead of the server's before the
/// server's time of the event counts instead, as the reference
/// implementations allow.
pub const SENDER_CLOCK_SLACK: Duration = Duration::from_secs(20);
/// A notification stays sticky past its lifetime by the clock slack, as
/// Element Call's do, so that it is still there for a receiver whose
/// lifetime counts from a sender clock that is ahead.
pub const NOTIFICATION_STICKY_DURATION: Duration =
    NOTIFICATION_LIFETIME.saturating_add(SENDER_CLOCK_SLACK);
/// How long a decline stays sticky, as Element Call sends them: as long as
/// any notification may ring.
pub const DECLINE_STICKY_DURATION: Duration = MAX_NOTIFICATION_LIFETIME;
/// No notification sent before this long ago may ring any more, whatever
/// the clocks said.
pub const RINGING_HORIZON: Duration = MAX_NOTIFICATION_LIFETIME.saturating_add(SENDER_CLOCK_SLACK);

pub fn is_notification_type(event_type: &str) -> bool {
    event_type == RTC_NOTIFICATION || event_type == STABLE_RTC_INVITE
}

pub fn is_decline_type(event_type: &str) -> bool {
    event_type == RTC_DECLINE || event_type == STABLE_RTC_DECLINE
}

/// How a notification asks to be told of.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotificationKind {
    /// Audibly, as an incoming call.
    Ring,
    /// Visibly only.
    Notification,
}

impl NotificationKind {
    fn name(self) -> &'static str {
        match self {
            Self::Ring => "ring",
            Self::Notification => "notification",
        }
    }

    fn parse(name: &str) -> Option<Self> {
        match name {
            "ring" => Some(Self::Ring),
            "notification" => Some(Self::Notification),
            _ => None,
        }
    }
}

/// Whom a notification is for.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Mentions {
    pub user_ids: BTreeSet<OwnedUserId>,
    /// Everyone in the room, if its sender may notify the room.
    pub room: bool,
}

/// What a valid notification asks for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Invite {
    /// `None` leaves it to the room: MSC4075 no longer says.
    pub kind: Option<NotificationKind>,
    pub intent: Option<CallIntent>,
    pub mentions: Mentions,
    /// When it stops ringing by itself, however long ago it arrived.
    pub expires_at: MilliSecondsSinceUnixEpoch,
}

/// A notification event of a room, whether or not it is a valid one: one
/// without the fields of a notification takes back the one it replaces.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NotificationEvent {
    pub event_id: OwnedEventId,
    pub sender: OwnedUserId,
    pub origin_server_ts: MilliSecondsSinceUnixEpoch,
    /// The sticky key, the slot of the call, which a later notification of
    /// the same sender replaces this one under.
    pub key: Option<String>,
    /// `None` for a notification taken back, or of another slot.
    pub invite: Option<Invite>,
}

#[derive(Deserialize)]
struct Envelope {
    #[serde(rename = "type")]
    event_type: String,
    event_id: OwnedEventId,
    sender: OwnedUserId,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
    #[serde(default)]
    content: JsonObject,
}

fn envelope(raw: &Raw<AnySyncTimelineEvent>) -> Option<Envelope> {
    raw.deserialize_as_unchecked().ok()
}

fn sticky_key(content: &JsonObject) -> Option<String> {
    [STICKY_KEY_FIELD, "sticky_key"]
        .iter()
        .find_map(|field| content.get(*field)?.as_str())
        .map(str::to_owned)
}

impl NotificationEvent {
    /// `None` for an event that isn't a notification.
    pub fn parse(raw: &Raw<AnySyncTimelineEvent>) -> Option<Self> {
        let event = envelope(raw)?;
        if !is_notification_type(&event.event_type) {
            return None;
        }
        let key = sticky_key(&event.content);
        let invite = invite_of(&event.content, event.origin_server_ts);
        Some(Self {
            event_id: event.event_id,
            sender: event.sender,
            origin_server_ts: event.origin_server_ts,
            key,
            invite,
        })
    }
}

fn invite_of(content: &JsonObject, origin_server_ts: MilliSecondsSinceUnixEpoch) -> Option<Invite> {
    let slot = content.get("slot_id").and_then(Value::as_str).or_else(|| {
        [STICKY_KEY_FIELD, "sticky_key"]
            .iter()
            .find_map(|field| content.get(*field)?.as_str())
    });
    if slot.is_some_and(|slot| !is_call_slot(slot)) {
        return None;
    }
    let sender_ts = content.get("sender_ts")?.as_u64()?;
    let lifetime = content.get("lifetime")?.as_u64()?;
    let mentions = mentions_of(content.get("m.mentions")?.as_object()?)?;
    let kind = content
        .get("notification_type")
        .and_then(Value::as_str)
        .and_then(NotificationKind::parse);
    let intent = content
        .get("m.call.intent")
        .and_then(Value::as_str)
        .and_then(CallIntent::parse);
    Some(Invite {
        kind,
        intent,
        mentions,
        expires_at: expires_at(sender_ts, origin_server_ts, lifetime),
    })
}

/// `None` for mentions of nobody, which MSC4075 makes the notification
/// invalid for.
fn mentions_of(mentions: &JsonObject) -> Option<Mentions> {
    let user_ids: BTreeSet<OwnedUserId> = mentions
        .get("user_ids")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|user| UserId::parse(user.as_str()?).ok())
        .collect();
    let room = mentions.get("room").and_then(Value::as_bool) == Some(true);
    (room || !user_ids.is_empty()).then_some(Mentions { user_ids, room })
}

fn millis(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

/// When a notification stops ringing: its lifetime, never more than the
/// longest allowed, after the sender's time. A sender's clock too far ahead
/// of the server's can't make it ring longer: the server's time counts then.
/// One behind it only makes it ring shorter, so that a notification the
/// server got late doesn't ring as if it were new.
pub fn expires_at(
    sender_ts: u64,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
    lifetime_ms: u64,
) -> MilliSecondsSinceUnixEpoch {
    let origin = u64::from(origin_server_ts.0);
    let start = match sender_ts > origin.saturating_add(millis(SENDER_CLOCK_SLACK)) {
        true => origin,
        false => sender_ts,
    };
    let lifetime = lifetime_ms.min(millis(MAX_NOTIFICATION_LIFETIME));
    after(start, lifetime)
}

fn after(start: u64, ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(start.saturating_add(ms)))
}

/// The sender of a decline and the notification it declines, `None` for an
/// event that isn't a decline.
pub fn decline_of(raw: &Raw<AnySyncTimelineEvent>) -> Option<(OwnedUserId, OwnedEventId)> {
    let event = envelope(raw)?;
    if !is_decline_type(&event.event_type) {
        return None;
    }
    let relation = event.content.get("m.relates_to")?.as_object()?;
    if relation.get("rel_type")?.as_str()? != "m.reference" {
        return None;
    }
    let target = EventId::parse(relation.get("event_id")?.as_str()?).ok()?;
    Some((event.sender, target))
}

/// The content of the notification that rings `mentioned` into the call
/// this device just joined with the membership `membership`.
pub fn notification_content(
    kind: NotificationKind,
    intent: CallIntent,
    membership: &EventId,
    mentioned: &[OwnedUserId],
    sender_ts: MilliSecondsSinceUnixEpoch,
) -> Value {
    json!({
        "slot_id": CALL_SLOT_ID,
        STICKY_KEY_FIELD: CALL_SLOT_ID,
        "notification_type": kind.name(),
        "m.mentions": { "user_ids": mentioned, "room": true },
        "m.relates_to": { "rel_type": "m.reference", "event_id": membership },
        "sender_ts": sender_ts,
        "lifetime": millis(NOTIFICATION_LIFETIME),
        "m.call.intent": intent.reference_name(),
    })
}

/// The content of the decline of `notification`, keyed by it so that a
/// decline from another device of the same user takes its place.
pub fn decline_content(notification: &EventId) -> Value {
    json!({
        "m.relates_to": { "rel_type": "m.reference", "event_id": notification },
        STICKY_KEY_FIELD: notification,
    })
}

/// What a room's notifications say to this user.
pub struct Rung<'a> {
    /// Every notification of the room that may still ring, with those that
    /// replaced them.
    pub notifications: &'a [NotificationEvent],
    /// The notifications the user declined.
    pub declined: &'a BTreeSet<OwnedEventId>,
    /// The notifications the account's push rules notify of, which tell of
    /// the call without ringing when they don't mention the user.
    pub push_notified: &'a BTreeSet<OwnedEventId>,
    pub members: &'a CallMembers,
    /// The senders of sticky events that aren't decrypted yet, any of which
    /// may be in the call.
    pub unreadable: &'a BTreeSet<OwnedUserId>,
    /// When the user's devices joined or left the call, as far as the room
    /// still tells: a notification sent before is one they answered.
    pub own_activity: &'a [MilliSecondsSinceUnixEpoch],
    pub own_user_id: &'a UserId,
    /// The senders that may notify the whole room.
    pub room_notifiers: &'a BTreeSet<OwnedUserId>,
    /// A direct chat rings what doesn't say how to be told of.
    pub direct: bool,
    /// When this device first saw the notifications it saw before: none
    /// rings for longer than the longest lifetime after that.
    pub first_seen: &'a BTreeMap<OwnedEventId, MilliSecondsSinceUnixEpoch>,
    /// This device is joining the call or in it, which members don't show
    /// before sync brings its membership back.
    pub answering: bool,
    pub now: MilliSecondsSinceUnixEpoch,
}

/// A notification ringing for this user.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Ringing {
    pub event_id: OwnedEventId,
    pub sender: OwnedUserId,
    pub kind: NotificationKind,
    pub intent: Option<CallIntent>,
    pub expires_at: MilliSecondsSinceUnixEpoch,
}

impl Rung<'_> {
    /// The newest notification ringing in the room.
    pub fn ringing(&self) -> Option<Ringing> {
        let order = |ringing: &Ringing| {
            let origin = self
                .notifications
                .iter()
                .find(|event| event.event_id == ringing.event_id)
                .map(|event| event.origin_server_ts);
            (origin, ringing.event_id.clone())
        };
        self.active().into_iter().max_by_key(order)
    }

    /// Whether `event_id` rings.
    pub fn rings(&self, event_id: &EventId) -> bool {
        self.active()
            .iter()
            .any(|ringing| ringing.event_id == event_id)
    }

    /// Every notification ringing in the room.
    pub fn active(&self) -> Vec<Ringing> {
        if self.in_call() {
            return Vec::new();
        }
        let caller_in_call = |user: &UserId| {
            self.unreadable.contains(user)
                || self
                    .members
                    .members
                    .iter()
                    .any(|member| member.user_id == user)
        };
        self.standing()
            .into_iter()
            .filter(|event| event.sender != self.own_user_id)
            .filter(|event| !self.declined.contains(&event.event_id))
            .filter(|event| !self.answered_since(event.origin_server_ts))
            .filter(|event| caller_in_call(&event.sender))
            .filter_map(|event| {
                let invite = event.invite.as_ref()?;
                let kind = if self.targets_user(&event.sender, &invite.mentions) {
                    invite.kind.unwrap_or(match self.direct {
                        true => NotificationKind::Ring,
                        false => NotificationKind::Notification,
                    })
                } else if self.push_notified.contains(&event.event_id) {
                    NotificationKind::Notification
                } else {
                    return None;
                };
                let seen = self.first_seen.get(&event.event_id).unwrap_or(&self.now);
                let expires_at = invite
                    .expires_at
                    .min(after(u64::from(seen.0), millis(MAX_NOTIFICATION_LIFETIME)));
                (self.now < expires_at).then(|| Ringing {
                    event_id: event.event_id.clone(),
                    sender: event.sender.clone(),
                    kind,
                    intent: invite.intent,
                    expires_at,
                })
            })
            .collect()
    }

    /// Whether the user is in the call or on the way in, from this device or
    /// any other.
    fn in_call(&self) -> bool {
        self.answering
            || self
                .members
                .members
                .iter()
                .any(|member| member.user_id == self.own_user_id)
    }

    fn answered_since(&self, sent: MilliSecondsSinceUnixEpoch) -> bool {
        self.own_activity.iter().any(|at| *at >= sent)
    }

    fn targets_user(&self, sender: &UserId, mentions: &Mentions) -> bool {
        mentions.user_ids.contains(self.own_user_id)
            || (mentions.room && self.room_notifiers.contains(sender))
    }

    /// The notifications no later one of the same sender and key replaced.
    fn standing(&self) -> Vec<&NotificationEvent> {
        fn newest(event: &NotificationEvent) -> (MilliSecondsSinceUnixEpoch, &OwnedEventId) {
            (event.origin_server_ts, &event.event_id)
        }
        self.notifications
            .iter()
            .filter(|event| {
                event.key.is_none()
                    || !self.notifications.iter().any(|other| {
                        other.sender == event.sender
                            && other.key == event.key
                            && newest(other) > newest(event)
                    })
            })
            .collect()
    }
}

#[cfg(test)]
#[path = "invites_tests.rs"]
mod tests;
