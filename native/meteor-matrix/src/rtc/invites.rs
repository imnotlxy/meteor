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

use super::members::{CALL_SLOT_ID, CallIntent, CallMember, CallMembers, Join};
pub use meteor_rules::calls::{
    Invite, MAX_NOTIFICATION_LIFETIME, Mentions, NotificationKind, RTC_DECLINE, RTC_NOTIFICATION,
    SENDER_CLOCK_SLACK, is_decline_type, is_notification_type,
};
use meteor_rules::calls::{after, expires_at, invite_of, millis, referenced_event, sticky_key};
use meteor_sync::sticky::STICKY_KEY_FIELD;
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, UserId,
    events::AnySyncTimelineEvent, serde::JsonObject, serde::Raw,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};

/// How long a notification sent here rings: as MSC4075 recommends, and as
/// Element Call sends them.
pub const NOTIFICATION_LIFETIME: Duration = Duration::from_secs(90);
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
    /// The membership of the caller that started the call, which the
    /// notification references.
    pub membership: Option<OwnedEventId>,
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

impl NotificationEvent {
    /// `None` for an event that isn't a notification.
    pub fn parse(raw: &Raw<AnySyncTimelineEvent>) -> Option<Self> {
        let event = envelope(raw)?;
        if !is_notification_type(&event.event_type) {
            return None;
        }
        let key = sticky_key(&event.content);
        let invite = invite_of(&event.content, event.origin_server_ts);
        let membership = referenced_event(&event.content);
        Some(Self {
            event_id: event.event_id,
            sender: event.sender,
            origin_server_ts: event.origin_server_ts,
            key,
            invite,
            membership,
        })
    }
}

/// The sender of a decline and the notification it declines, `None` for an
/// event that isn't a decline.
pub fn decline_of(raw: &Raw<AnySyncTimelineEvent>) -> Option<(OwnedUserId, OwnedEventId)> {
    let event = envelope(raw)?;
    if !is_decline_type(&event.event_type) {
        return None;
    }
    let target = referenced_event(&event.content)?;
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

/// The notification this device rang the others of a room with when it
/// started the call.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SentRing {
    pub event_id: OwnedEventId,
    /// Those a direct chat rang, all of whom declining ends the ring; none
    /// for a ring of the whole room, which declines don't end.
    pub mentioned: Vec<OwnedUserId>,
    /// By the lifetime the notification says, from when it was sent.
    pub expires_at: MilliSecondsSinceUnixEpoch,
}

/// What became of a [`SentRing`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SentRingState {
    Ringing,
    Declined,
    Unanswered,
}

impl SentRing {
    /// The ring of a notification sent at `sender_ts` that rings for
    /// `lifetime`, as [`notification_content`] makes it.
    pub fn of(
        event_id: OwnedEventId,
        mentioned: Vec<OwnedUserId>,
        sender_ts: MilliSecondsSinceUnixEpoch,
        lifetime: Duration,
    ) -> Self {
        let sent = u64::from(sender_ts.0);
        Self {
            event_id,
            mentioned,
            expires_at: expires_at(sent, sender_ts, millis(lifetime)),
        }
    }

    /// `None` once someone else is in the call, which answered it.
    /// `declined_by` are the senders of declines referencing it.
    pub fn state(
        &self,
        declined_by: &BTreeSet<OwnedUserId>,
        others_in_call: bool,
        now: MilliSecondsSinceUnixEpoch,
    ) -> Option<SentRingState> {
        if others_in_call {
            return None;
        }
        if !self.mentioned.is_empty()
            && self.mentioned.iter().all(|user| declined_by.contains(user))
        {
            return Some(SentRingState::Declined);
        }
        Some(match now >= self.expires_at {
            true => SentRingState::Unanswered,
            false => SentRingState::Ringing,
        })
    }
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
    /// What the memberships that notifications rang for tell, as far as
    /// known: the join of each, or `None` for one that is gone or is no
    /// membership of a join. A notification whose membership isn't known
    /// yet rings meanwhile: it is a valid notification that only lacks the
    /// evidence, which [`Self::unresolved`] asks for.
    pub joins: &'a BTreeMap<OwnedEventId, Option<Join>>,
    /// The notifications whose caller this device saw in the call and out
    /// of it since: leaving ends a join, so the caller's memberships after
    /// that are of another, whatever [`Self::joins`] doesn't tell yet.
    pub callers_left: &'a BTreeSet<OwnedEventId>,
    /// The senders of sticky events that aren't decrypted yet, any of which
    /// may be in the call.
    pub unreadable: &'a BTreeSet<OwnedUserId>,
    /// When the user's devices joined or left the call, as far as the room
    /// still tells: a notification sent before is one they answered.
    pub own_activity: &'a [MilliSecondsSinceUnixEpoch],
    /// The notifications a push told of that sync has not caught up with:
    /// neither they came in by it, nor anything their caller did in the
    /// call since. Whether their caller is still in the call, the room
    /// doesn't tell yet.
    pub ahead_of_sync: &'a BTreeSet<OwnedEventId>,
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
    /// The notifications this device answered, whose joins may have come
    /// to nothing the room tells of.
    pub answered_here: &'a BTreeSet<OwnedEventId>,
    pub now: MilliSecondsSinceUnixEpoch,
}

/// How the caller's membership in the call stands to the one a
/// notification rang for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CallerJoin {
    Same,
    Another,
    /// What the membership it rang for was is not known yet.
    Unknown,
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

/// Why a notification that rang for this user rings no longer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Silence {
    /// From one of the user's devices.
    Declined,
    /// One of the user's devices is in the call, or was since it rang.
    Answered,
    /// The caller is not in the call any more, or rang again.
    CallerLeft,
    /// Its lifetime is over, or it never was for this user.
    RangOut,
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
        self.standing()
            .into_iter()
            .filter(|event| event.sender != self.own_user_id)
            .filter(|event| !self.declined.contains(&event.event_id))
            .filter(|event| !self.answered_here.contains(&event.event_id))
            .filter(|event| !self.answered_since(event.origin_server_ts))
            .filter(|event| self.caller_still_calls(event))
            .filter_map(|event| {
                let invite = event.invite.as_ref()?;
                let told = invite.tells(
                    self.own_user_id,
                    self.room_notifiers.contains(&event.sender),
                    self.direct,
                );
                let kind = match told {
                    Some(kind) => kind,
                    None if self.push_notified.contains(&event.event_id) => {
                        NotificationKind::Notification
                    }
                    None => return None,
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

    /// Why `event_id` stopped ringing. `None` while it rings, for a
    /// notification the room doesn't tell of, and for one ahead of sync
    /// that nothing known here ended: its caller is not among the members
    /// for sync being behind, as far as that tells.
    pub fn silenced(&self, event_id: &EventId) -> Option<Silence> {
        let event = self
            .notifications
            .iter()
            .find(|event| event.event_id == event_id)?;
        if self.rings(event_id) {
            return None;
        }
        Some(if self.declined.contains(event_id) {
            Silence::Declined
        } else if self.in_call()
            || self.answered_here.contains(event_id)
            || self.answered_since(event.origin_server_ts)
        {
            Silence::Answered
        } else if !self.standing().contains(&event) {
            Silence::CallerLeft
        } else if self.ahead_of_sync.contains(event_id)
            && self.caller_still_calls_as(event).is_none()
        {
            return None;
        } else if !self.caller_still_calls(event) {
            Silence::CallerLeft
        } else {
            Silence::RangOut
        })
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

    /// The memberships that ringing notifications rang for and that
    /// [`Self::joins`] doesn't tell of yet, which tell whether they ring.
    pub fn unresolved(&self) -> BTreeSet<OwnedEventId> {
        let active = self.active();
        self.notifications
            .iter()
            .filter(|event| {
                active
                    .iter()
                    .any(|ringing| ringing.event_id == event.event_id)
            })
            .filter(|event| self.caller_still_calls_as(event) == Some(CallerJoin::Unknown))
            .filter_map(|event| event.membership.clone())
            .collect()
    }

    /// Whether the caller is still in the call as the join that `event`
    /// rang for: a membership that came since, of a join after hanging up,
    /// starts another call, which rings with a notification of its own.
    /// One that doesn't say which membership it rang for counts with any.
    fn caller_still_calls(&self, event: &NotificationEvent) -> bool {
        self.caller_still_calls_as(event)
            .is_some_and(|join| join != CallerJoin::Another)
    }

    /// `None` when the caller is not in the call at all.
    fn caller_still_calls_as(&self, event: &NotificationEvent) -> Option<CallerJoin> {
        if self.unreadable.contains(&event.sender) {
            // A caller seen to leave since the ring is back with whatever
            // cannot be read yet, which the notification never rang for.
            return Some(if self.callers_left.contains(&event.event_id) {
                CallerJoin::Another
            } else {
                CallerJoin::Same
            });
        }
        let callers: Vec<&CallMember> = self
            .members
            .members
            .iter()
            .filter(|member| member.user_id == event.sender)
            .collect();
        if callers.is_empty() {
            return None;
        }
        let Some(rang_for) = &event.membership else {
            return Some(CallerJoin::Same);
        };
        if callers.iter().any(|member| member.event_id == *rang_for) {
            return Some(CallerJoin::Same);
        }
        Some(match self.joins.get(rang_for) {
            None if self.callers_left.contains(&event.event_id) => CallerJoin::Another,
            None => CallerJoin::Unknown,
            Some(Some(join))
                if callers.iter().any(|member| {
                    member.join() == *join
                        || (rang_after_joining_anew(member, join, event.origin_server_ts)
                            && !self.callers_left.contains(&event.event_id))
                }) =>
            {
                CallerJoin::Same
            }
            Some(_) => CallerJoin::Another,
        })
    }

    fn answered_since(&self, sent: MilliSecondsSinceUnixEpoch) -> bool {
        self.own_activity.iter().any(|at| *at >= sent)
    }

    /// The notifications no later one of the same sender replaced: one of
    /// the same key, or one that rings for the call again, as every
    /// notification that rings at all is of the room's call.
    fn standing(&self) -> Vec<&NotificationEvent> {
        fn newest(event: &NotificationEvent) -> (MilliSecondsSinceUnixEpoch, &OwnedEventId) {
            (event.origin_server_ts, &event.event_id)
        }
        self.notifications
            .iter()
            .filter(|event| {
                !self.notifications.iter().any(|other| {
                    other.sender == event.sender
                        && (other.invite.is_some()
                            || (other.key.is_some() && other.key == event.key))
                        && newest(other) > newest(event)
                })
            })
            .collect()
    }
}

/// Whether `member` joined anew from the device of the earlier join
/// `rang_for` before a notification sent at `sent` that references the
/// earlier one. Element Call opened on a device whose state membership just
/// ended may still read that membership as its own and reference it in the
/// notification of its next join, and a notification sent once the caller
/// joined anew is of that join, whatever it references. Only a state
/// membership names its device in its join: a sticky one names the join.
/// `joined_at` may come from the caller's own clock, so a caller seen to
/// leave since the notification is checked apart from it.
fn rang_after_joining_anew(
    member: &CallMember,
    rang_for: &Join,
    sent: MilliSecondsSinceUnixEpoch,
) -> bool {
    let current = member.join();
    current.user_id == rang_for.user_id
        && current.kind == rang_for.kind
        && current.member_id == rang_for.member_id
        && member.joined_at <= sent
}

#[cfg(test)]
#[path = "invites_tests.rs"]
mod tests;
