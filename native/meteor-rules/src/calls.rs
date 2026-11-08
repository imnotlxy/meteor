//! What the events of MatrixRTC calls say, read the same by the call that
//! is going on and by the history of calls in the timeline: memberships of a
//! room's call slot, as sticky `rtc.member` events (MSC4143) and as the
//! `call.member` state events of the call modes from before slots, the
//! notifications that ring others into a call (MSC4075), and their declines.
//!
//! The reference implementations differ from the MSCs in places, and events
//! are read the way of either: `m.call#ROOM` and `m.call#room` are the same
//! slot, the intent is `application.m.call.intent` or `application.intent`,
//! and a member's user is its sender, which `member.user_id` repeats. Their
//! notifications carry more than MSC4075 asks for: the `notification_type`,
//! `m.call.intent`, `slot_id` and a reference to the caller's membership.

use meteor_sync::sticky::{MAX_STICKY_DURATION, STICKY_KEY_FIELD};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, UInt, UserId, serde::JsonObject,
};
use serde_json::Value;
use std::{collections::BTreeSet, time::Duration};

/// The sticky member event of MSC4143, as servers and clients send it so far.
pub const RTC_MEMBER: &str = "org.matrix.msc4143.rtc.member";
/// The stable name, read but not sent: no server takes it yet.
pub const STABLE_RTC_MEMBER: &str = "m.rtc.member";
/// The member state event of the call modes from before slots.
pub const CALL_MEMBER: &str = "org.matrix.msc3401.call.member";
/// The notification event as servers and clients send it so far.
pub const RTC_NOTIFICATION: &str = "org.matrix.msc4075.rtc.notification";
const STABLE_RTC_INVITE: &str = "m.rtc.invite";
/// The decline event as servers and clients send it so far.
pub const RTC_DECLINE: &str = "org.matrix.msc4310.rtc.decline";
const STABLE_RTC_DECLINE: &str = "m.rtc.decline";

/// The application of calls (MSC4196).
pub const CALL_APPLICATION: &str = "m.call";
/// The slot of a room's call as the reference implementations name it, which
/// LiveKit room names are derived from, so it is the one to send.
pub const CALL_SLOT_ID: &str = "m.call#ROOM";
/// The slot as MSC4143 names it.
const MSC_CALL_SLOT_ID: &str = "m.call#room";

/// How long a `call.member` state event counts without an `expires` of its
/// own, as the reference implementation reads it.
const DEFAULT_STATE_EXPIRY_MS: u64 = 4 * 60 * 60 * 1000;

/// The longest a notification may ring, whatever it says.
pub const MAX_NOTIFICATION_LIFETIME: Duration = Duration::from_secs(120);
/// How far the sender's clock may be ahead of the server's before the
/// server's time of the event counts instead, as the reference
/// implementations allow.
pub const SENDER_CLOCK_SLACK: Duration = Duration::from_secs(20);

pub fn is_member_type(event_type: &str) -> bool {
    event_type == RTC_MEMBER || event_type == STABLE_RTC_MEMBER
}

pub fn is_notification_type(event_type: &str) -> bool {
    event_type == RTC_NOTIFICATION || event_type == STABLE_RTC_INVITE
}

pub fn is_decline_type(event_type: &str) -> bool {
    event_type == RTC_DECLINE || event_type == STABLE_RTC_DECLINE
}

/// Whether `slot_id` is the slot of the room's call.
pub fn is_call_slot(slot_id: &str) -> bool {
    slot_id == CALL_SLOT_ID || slot_id == MSC_CALL_SLOT_ID
}

/// What a member says it came for. Nothing follows from it for the others:
/// answering never turns a camera on by itself (MSC4196).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CallIntent {
    Audio,
    Video,
}

impl CallIntent {
    /// As the reference implementations write it.
    pub fn reference_name(self) -> &'static str {
        match self {
            Self::Audio => "audio",
            Self::Video => "video",
        }
    }

    pub fn parse(name: &str) -> Option<Self> {
        match name {
            "audio" | "m.audio" => Some(Self::Audio),
            "video" | "m.video" => Some(Self::Video),
            _ => None,
        }
    }
}

/// Which kind of event a membership is.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum MembershipKind {
    Sticky,
    State,
}

/// One event of a device's membership of the room's call: it joins, or
/// renews what it joined with, or it ends the membership of its key.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Membership {
    pub kind: MembershipKind,
    /// What a later event of the same sender and kind replaces this one
    /// under: the sticky key, or the state key.
    pub key: String,
    /// `None` for an event that ends the membership.
    pub joined: Option<Joined>,
}

/// A membership in the room's call.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Joined {
    /// Absent from members that follow MSC4143 to the letter.
    pub device_id: Option<String>,
    /// `member.id` of a sticky membership, `membershipID` of a state one, if
    /// it has one.
    pub member_id: Option<String>,
    pub intent: Option<CallIntent>,
    /// The transports the member publishes on, as it published them.
    pub transports: Vec<JsonObject>,
    /// When the member joined: the time of a sticky event, the `created_ts`
    /// of a state one, which renewals keep.
    pub joined_at: MilliSecondsSinceUnixEpoch,
    /// When a state membership runs out. A sticky one lasts as long as the
    /// event stays sticky.
    pub expires_at: Option<MilliSecondsSinceUnixEpoch>,
}

/// A sticky `rtc.member` event, `None` for one of another type or slot, or
/// without a key to be replaced under.
pub fn sticky_membership(
    event_type: &str,
    sender: &UserId,
    content: &JsonObject,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
) -> Option<Membership> {
    if !is_member_type(event_type) {
        return None;
    }
    let slot = content.get("slot_id").and_then(Value::as_str);
    if slot.is_some_and(|slot| !is_call_slot(slot)) {
        return None;
    }
    let member = content.get("member").and_then(Value::as_object);
    let member_id = member
        .and_then(|member| member.get("id")?.as_str())
        .map(str::to_owned);
    let key = sticky_key(content).or_else(|| member_id.clone())?;
    let joined = slot
        .and(member)
        .and_then(|member| sticky_join(sender, content, member, origin_server_ts));
    Some(Membership {
        kind: MembershipKind::Sticky,
        key,
        joined,
    })
}

fn sticky_join(
    sender: &UserId,
    content: &JsonObject,
    member: &JsonObject,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
) -> Option<Joined> {
    let joined = member
        .get("membership")
        .is_none_or(|membership| membership.as_str() == Some("join"));
    if !joined {
        return None;
    }
    // Nobody may say that someone else is in a call.
    if let Some(user_id) = member.get("user_id")
        && user_id.as_str() != Some(sender.as_str())
    {
        return None;
    }
    let application = content.get("application")?.as_object()?;
    if application.get("type")?.as_str()? != CALL_APPLICATION {
        return None;
    }
    let intent = ["m.call.intent", "intent"]
        .iter()
        .find_map(|field| CallIntent::parse(application.get(*field)?.as_str()?));
    let transports = content
        .get("transports")
        .and_then(|transports| transports.get("published"))
        .map(objects)
        .unwrap_or_default();
    let device_id = member
        .get("device_id")
        .or_else(|| member.get("claimed_device_id"))
        .and_then(Value::as_str)
        .map(str::to_owned);
    Some(Joined {
        device_id,
        member_id: Some(member.get("id")?.as_str()?.to_owned()),
        intent,
        transports,
        joined_at: origin_server_ts,
        expires_at: None,
    })
}

/// A `call.member` state event under `state_key`, `None` for one of another
/// type. Anything under the key that isn't a membership of the room's call
/// by the device the key names ends what was there.
pub fn state_membership(
    event_type: &str,
    sender: &UserId,
    state_key: &str,
    content: &JsonObject,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
) -> Option<Membership> {
    if event_type != CALL_MEMBER {
        return None;
    }
    Some(Membership {
        kind: MembershipKind::State,
        key: state_key.to_owned(),
        joined: state_join(sender, state_key, content, origin_server_ts),
    })
}

fn state_join(
    sender: &UserId,
    state_key: &str,
    content: &JsonObject,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
) -> Option<Joined> {
    if content.get("application")?.as_str()? != CALL_APPLICATION {
        return None;
    }
    if content
        .get("scope")
        .and_then(Value::as_str)
        .is_some_and(|scope| scope != "m.room")
    {
        return None;
    }
    let call_id = content.get("call_id")?.as_str()?;
    if !call_id.is_empty() && !is_call_slot(&format!("{CALL_APPLICATION}#{call_id}")) {
        return None;
    }
    let device_id = content.get("device_id")?.as_str()?.to_owned();
    // The state key names the device, which only its own user may send for.
    let own_key = format!("{sender}_{device_id}");
    if !state_key.starts_with(&own_key)
        && !state_key
            .strip_prefix('_')
            .is_some_and(|key| key.starts_with(&own_key))
    {
        return None;
    }
    let created = content
        .get("created_ts")
        .and_then(Value::as_u64)
        .and_then(UInt::new)
        .map_or(origin_server_ts, MilliSecondsSinceUnixEpoch);
    let expires = content
        .get("expires")
        .and_then(Value::as_u64)
        .unwrap_or(DEFAULT_STATE_EXPIRY_MS);
    Some(Joined {
        member_id: content
            .get("membershipID")
            .and_then(Value::as_str)
            .map(str::to_owned),
        device_id: Some(device_id),
        intent: content
            .get("m.call.intent")
            .and_then(Value::as_str)
            .and_then(CallIntent::parse),
        transports: content
            .get("foci_preferred")
            .map(objects)
            .unwrap_or_default(),
        joined_at: created,
        expires_at: Some(after(u64::from(created.0), expires)),
    })
}

/// How long a sticky event of `event` lasts, as its sender asked for it,
/// within what servers allow.
pub fn sticky_duration(event: &Value) -> Duration {
    let max = millis(MAX_STICKY_DURATION);
    let asked = ["msc4354_sticky", "sticky"]
        .iter()
        .find_map(|field| event.get(*field)?.get("duration_ms")?.as_u64());
    Duration::from_millis(asked.unwrap_or(max).min(max))
}

/// The sticky key of an event of the ephemeral map.
pub fn sticky_key(content: &JsonObject) -> Option<String> {
    [STICKY_KEY_FIELD, "sticky_key"]
        .iter()
        .find_map(|field| content.get(*field)?.as_str())
        .map(str::to_owned)
}

fn objects(value: &Value) -> Vec<JsonObject> {
    value
        .as_array()
        .map(|values| {
            values
                .iter()
                .filter_map(|value| value.as_object().cloned())
                .collect()
        })
        .unwrap_or_default()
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
    pub fn name(self) -> &'static str {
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

impl Invite {
    /// How the invite tells `user_id` of its call, as the push rules of
    /// MSC4075 do: when it mentions them, or the room and `sender_may_notify_room`.
    /// One that doesn't say how rings in a direct chat and only notifies
    /// elsewhere. `None` when it doesn't concern them.
    pub fn tells(
        &self,
        user_id: &UserId,
        sender_may_notify_room: bool,
        direct: bool,
    ) -> Option<NotificationKind> {
        let targeted = self.mentions.user_ids.contains(user_id)
            || (self.mentions.room && sender_may_notify_room);
        targeted.then(|| {
            self.kind.unwrap_or(match direct {
                true => NotificationKind::Ring,
                false => NotificationKind::Notification,
            })
        })
    }
}

/// The invite a notification's `content` makes, `None` for one without the
/// fields of a notification, which takes back the one it replaces, and for
/// one of another slot.
pub fn invite_of(
    content: &JsonObject,
    origin_server_ts: MilliSecondsSinceUnixEpoch,
) -> Option<Invite> {
    let slot = content
        .get("slot_id")
        .and_then(Value::as_str)
        .map(str::to_owned)
        .or_else(|| sticky_key(content));
    if slot.is_some_and(|slot| !is_call_slot(&slot)) {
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

/// The event a notification's content references: the caller's membership,
/// as the reference implementations send it.
pub fn referenced_event(content: &JsonObject) -> Option<OwnedEventId> {
    let relation = content.get("m.relates_to")?.as_object()?;
    if relation.get("rel_type")?.as_str()? != "m.reference" {
        return None;
    }
    EventId::parse(relation.get("event_id")?.as_str()?).ok()
}

pub fn millis(duration: Duration) -> u64 {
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

pub fn after(start: u64, ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(start.saturating_add(ms)))
}

#[cfg(test)]
#[path = "calls_tests.rs"]
mod tests;
