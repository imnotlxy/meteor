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
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, UInt, UserId, serde::JsonObject,
};
use serde::Deserialize;
use serde_json::Value;
use std::collections::BTreeSet;

/// The sticky member event of MSC4143, as servers and clients send it so far.
pub const RTC_MEMBER: &str = "org.matrix.msc4143.rtc.member";
/// The stable name, read but not sent: no server takes it yet.
pub const STABLE_RTC_MEMBER: &str = "m.rtc.member";
/// The member state event of the call modes from before slots.
pub const CALL_MEMBER: &str = "org.matrix.msc3401.call.member";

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

    pub(crate) fn parse(name: &str) -> Option<Self> {
        match name {
            "audio" | "m.audio" => Some(Self::Audio),
            "video" | "m.video" => Some(Self::Video),
            _ => None,
        }
    }
}

/// Which kind of event a membership is.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum MembershipKind {
    Sticky,
    State,
}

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
        let of_call = (event.event_type == RTC_MEMBER || event.event_type == STABLE_RTC_MEMBER)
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

/// Whether `slot_id` is the slot of the room's call.
pub fn is_call_slot(slot_id: &str) -> bool {
    slot_id == CALL_SLOT_ID || slot_id == MSC_CALL_SLOT_ID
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
    if event.event_type != RTC_MEMBER && event.event_type != STABLE_RTC_MEMBER {
        return None;
    }
    let content = &event.content;
    if !is_call_slot(content.get("slot_id")?.as_str()?) {
        return None;
    }
    let member = content.get("member")?.as_object()?;
    let joined = member
        .get("membership")
        .is_none_or(|membership| membership.as_str() == Some("join"));
    if !joined {
        return None;
    }
    // Nobody may say that someone else is in a call.
    if let Some(user_id) = member.get("user_id")
        && user_id.as_str() != Some(event.sender.as_str())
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
    let member_id = member.get("id")?.as_str()?.to_owned();
    let device_id = member
        .get("device_id")
        .or_else(|| member.get("claimed_device_id"))
        .and_then(Value::as_str)
        .map(str::to_owned);
    Some(with_identities(CallMember {
        user_id: event.sender,
        device_id,
        member_id,
        kind: MembershipKind::Sticky,
        event_id: event.event_id,
        joined_at: event.origin_server_ts,
        intent,
        transports,
        livekit_identities: Vec::new(),
        encrypted_event: None,
    }))
}

/// The member and when its membership runs out, `None` for one that left or
/// isn't of the room's call.
fn state_member(
    membership: &StateMembership<'_>,
) -> Option<(CallMember, MilliSecondsSinceUnixEpoch)> {
    let event: Envelope = serde_json::from_value(Value::Object(membership.event.clone())).ok()?;
    let content = &event.content;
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
    let own_key = format!("{}_{device_id}", event.sender);
    let key = membership.state_key;
    if !key.starts_with(&own_key)
        && !key
            .strip_prefix('_')
            .is_some_and(|key| key.starts_with(&own_key))
    {
        return None;
    }
    let member_id = content
        .get("membershipID")
        .and_then(Value::as_str)
        .map_or_else(
            || legacy_livekit_identity(event.sender.as_str(), &device_id),
            str::to_owned,
        );
    let created = content
        .get("created_ts")
        .and_then(Value::as_u64)
        .and_then(UInt::new)
        .map_or(event.origin_server_ts, MilliSecondsSinceUnixEpoch);
    let expires = content
        .get("expires")
        .and_then(Value::as_u64)
        .unwrap_or(DEFAULT_STATE_EXPIRY_MS);
    let expires_at = UInt::new(u64::from(created.0).saturating_add(expires)).map_or(
        MilliSecondsSinceUnixEpoch(UInt::MAX),
        MilliSecondsSinceUnixEpoch,
    );
    let intent = content
        .get("m.call.intent")
        .and_then(Value::as_str)
        .and_then(CallIntent::parse);
    let transports = content
        .get("foci_preferred")
        .map(objects)
        .unwrap_or_default();
    let member = with_identities(CallMember {
        user_id: event.sender,
        device_id: Some(device_id),
        member_id,
        kind: MembershipKind::State,
        event_id: membership.event_id.clone(),
        joined_at: created,
        intent,
        transports,
        livekit_identities: Vec::new(),
        encrypted_event: None,
    });
    Some((member, expires_at))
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
