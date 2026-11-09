//! Who is in the call of a room: the members of its call slot, as sticky
//! `rtc.member` events (MSC4143) and as the `call.member` state events of
//! the call modes from before slots, which Element Call still sends by
//! default. Both kinds make one list, and each member comes with the LiveKit
//! identities its media can arrive under.
//!
//! The reference implementations differ from MSC4143 in places, and members
//! are read the way of either: `m.call#ROOM` and `m.call#room` are the same
//! slot, the intent is `application.m.call.intent` or `application.intent`,
//! and a member's user is its sender, which `member.user_id` repeats.

use super::livekit::{legacy_livekit_identity, livekit_identity};
use super::sticky::StickyMap;
pub use meteor_rules::calls::{
    CALL_APPLICATION, CALL_MEMBER, CALL_SLOT_ID, CallIntent, MembershipKind, RTC_MEMBER,
    is_call_slot,
};
use meteor_rules::calls::{Joined, is_member_type, state_membership, sticky_membership};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, UserId, events::AnySyncTimelineEvent,
    serde::JsonObject, serde::Raw,
};
use serde::Deserialize;
use serde_json::Value;
use std::collections::BTreeSet;

/// One member of a room's call.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallMember {
    pub user_id: OwnedUserId,
    /// Absent from members that follow MSC4143 to the letter.
    pub device_id: Option<String>,
    /// `member.id` of a sticky membership, `membershipID` of a state one.
    pub member_id: String,
    pub kind: MembershipKind,
    pub event_id: OwnedEventId,
    /// When the member joined, which orders the members.
    pub joined_at: MilliSecondsSinceUnixEpoch,
    pub intent: Option<CallIntent>,
    /// The transports the member publishes on, as it published them.
    pub transports: Vec<JsonObject>,
    /// The LiveKit identities the member's media may come from, for telling
    /// which LiveKit participant is which member.
    pub livekit_identities: Vec<String>,
    /// The membership event as it came, Megolm-encrypted, for a sticky one
    /// that came so: its session tells which device sent it, which is the
    /// only device the membership can be held to.
    pub encrypted_event: Option<String>,
}

/// Which joining of the call a membership belongs to, the same for the
/// memberships that renew it and another for the next join: the reference
/// implementations tell a sticky membership by its `member.id`, which
/// Element Call makes anew each time it joins, and a state one by its
/// `created_ts`, which renewals keep and a new join leaves out.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Join {
    pub user_id: OwnedUserId,
    pub kind: MembershipKind,
    pub member_id: String,
    /// The `created_ts` of a state membership.
    pub created: Option<MilliSecondsSinceUnixEpoch>,
}

impl CallMember {
    pub fn join(&self) -> Join {
        Join {
            user_id: self.user_id.clone(),
            kind: self.kind,
            member_id: self.member_id.clone(),
            created: (self.kind == MembershipKind::State).then_some(self.joined_at),
        }
    }
}

/// The event ID and join of a membership event of the room's timeline,
/// `None` for any other event, and for one that ends a membership.
pub fn joined_membership(raw: &Raw<AnySyncTimelineEvent>) -> Option<(OwnedEventId, Join)> {
    let event: JsonObject = raw.deserialize_as_unchecked().ok()?;
    let member = match event.get("state_key").and_then(Value::as_str) {
        Some(state_key) => {
            let event_id: OwnedEventId =
                serde_json::from_value(event.get("event_id")?.clone()).ok()?;
            let membership = StateMembership {
                state_key,
                event_id: &event_id,
                event: &event,
            };
            state_member(&membership)?.0
        }
        None => sticky_member(serde_json::from_value(Value::Object(event.clone())).ok()?)?,
    };
    Some((member.event_id.clone(), member.join()))
}

/// The members of a room's call at one moment.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CallMembers {
    /// In the order they joined.
    pub members: Vec<CallMember>,
    /// When a state membership runs out and the list reads differently with
    /// nothing new arriving. Sticky ones run out at the map's own expiry.
    pub next_expiry: Option<MilliSecondsSinceUnixEpoch>,
}

/// A `call.member` state event, as the store has it.
pub struct StateMembership<'a> {
    pub state_key: &'a str,
    pub event_id: &'a OwnedEventId,
    pub event: &'a JsonObject,
}

/// The members of the call in a room with the sticky map `sticky` and the
/// `call.member` state events `state`. Users the room says aren't joined
/// to it are left out, as `is_gone` tells; the others count, as the members
/// a server leaves out of sync may well be joined.
///
/// A device with both a sticky and a state membership is in the call once,
/// as its sticky membership, which is the newer way.
pub fn call_members(
    sticky: &StickyMap,
    state: &[StateMembership<'_>],
    now: MilliSecondsSinceUnixEpoch,
    is_gone: impl Fn(&UserId) -> bool,
) -> CallMembers {
    let mut members: Vec<CallMember> = sticky
        .entries
        .values()
        .filter_map(|entry| {
            let member = sticky_member(entry.raw.deserialize_as_unchecked().ok()?)?;
            Some(CallMember {
                encrypted_event: entry
                    .encrypted
                    .as_ref()
                    .map(|raw| raw.json().get().to_owned()),
                ..member
            })
        })
        .collect();
    let sticky_devices: BTreeSet<(OwnedUserId, String)> = members
        .iter()
        .filter_map(|member| Some((member.user_id.clone(), member.device_id.clone()?)))
        .collect();
    let mut next_expiry = None;
    for membership in state {
        let Some((member, expires_at)) = state_member(membership) else {
            continue;
        };
        if expires_at <= now {
            continue;
        }
        let device = (
            member.user_id.clone(),
            member.device_id.clone().unwrap_or_default(),
        );
        if sticky_devices.contains(&device) {
            continue;
        }
        next_expiry = Some(
            next_expiry.map_or(expires_at, |next: MilliSecondsSinceUnixEpoch| {
                next.min(expires_at)
            }),
        );
        members.push(member);
    }
    members.retain(|member| !is_gone(&member.user_id));
    members.sort_by(|a, b| {
        (a.joined_at, &a.user_id, &a.device_id, &a.member_id, a.kind).cmp(&(
            b.joined_at,
            &b.user_id,
            &b.device_id,
            &b.member_id,
            b.kind,
        ))
    });
    CallMembers {
        members,
        next_expiry,
    }
}

/// When `own_user_id`'s devices joined or left the room's call, as far as
/// the sticky map and the `call.member` state events still tell.
pub fn own_activity(
    sticky: &StickyMap,
    state: &[StateMembership<'_>],
    own_user_id: &UserId,
) -> Vec<MilliSecondsSinceUnixEpoch> {
    let sticky = sticky.entries.values().filter_map(|entry| {
        let event: Envelope = entry.raw.deserialize_as_unchecked().ok()?;
        let of_call = is_member_type(&event.event_type)
            && is_call_slot(event.content.get("slot_id")?.as_str()?);
        (of_call && event.sender == own_user_id).then_some(event.origin_server_ts)
    });
    let state = state.iter().filter_map(|membership| {
        let event: Envelope =
            serde_json::from_value(Value::Object(membership.event.clone())).ok()?;
        // A left membership is empty: the room has one call to leave.
        let of_call = event.content.is_empty()
            || event.content.get("application")?.as_str()? == CALL_APPLICATION;
        (of_call && event.sender == own_user_id).then_some(event.origin_server_ts)
    });
    sticky.chain(state).collect()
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

fn sticky_member(event: Envelope) -> Option<CallMember> {
    let membership = sticky_membership(
        &event.event_type,
        &event.sender,
        &event.content,
        event.origin_server_ts,
    )?;
    let joined = membership.joined?;
    let member_id = joined.member_id.clone()?;
    Some(member_of(
        event.sender,
        event.event_id,
        MembershipKind::Sticky,
        member_id,
        joined,
    ))
}

/// The member and when its membership runs out, `None` for one that left or
/// isn't of the room's call.
fn state_member(
    membership: &StateMembership<'_>,
) -> Option<(CallMember, MilliSecondsSinceUnixEpoch)> {
    let event: Envelope = serde_json::from_value(Value::Object(membership.event.clone())).ok()?;
    let joined = state_membership(
        &event.event_type,
        &event.sender,
        membership.state_key,
        &event.content,
        event.origin_server_ts,
    )?
    .joined?;
    let expires_at = joined.expires_at?;
    let member_id = joined.member_id.clone().unwrap_or_else(|| {
        legacy_livekit_identity(
            event.sender.as_str(),
            joined.device_id.as_deref().unwrap_or_default(),
        )
    });
    let member = member_of(
        event.sender,
        membership.event_id.clone(),
        MembershipKind::State,
        member_id,
        joined,
    );
    Some((member, expires_at))
}

fn member_of(
    user_id: OwnedUserId,
    event_id: OwnedEventId,
    kind: MembershipKind,
    member_id: String,
    joined: Joined,
) -> CallMember {
    with_identities(CallMember {
        user_id,
        device_id: joined.device_id,
        member_id,
        kind,
        event_id,
        joined_at: joined.joined_at,
        intent: joined.intent,
        transports: joined.transports,
        livekit_identities: Vec::new(),
        encrypted_event: None,
    })
}

/// A member on a transport the homeserver hands out tokens for has the
/// hashed identity of MSC4195, one on a JWT service's the identity
/// `/sfu/get` gives, as the reference implementation matches them.
fn with_identities(mut member: CallMember) -> CallMember {
    let livekit: Vec<&JsonObject> = member
        .transports
        .iter()
        .filter(|transport| {
            matches!(
                transport.get("type").and_then(Value::as_str),
                Some("livekit" | "m.livekit")
            )
        })
        .collect();
    let mut identities = Vec::new();
    if livekit
        .iter()
        .any(|transport| transport.contains_key("url"))
    {
        identities.push(livekit_identity(member.user_id.as_str(), &member.member_id));
    }
    if let Some(device_id) = &member.device_id
        && livekit
            .iter()
            .any(|transport| transport.contains_key("livekit_service_url"))
    {
        identities.push(legacy_livekit_identity(member.user_id.as_str(), device_id));
    }
    member.livekit_identities = identities;
    member
}

#[cfg(test)]
#[path = "members_tests.rs"]
mod tests;
