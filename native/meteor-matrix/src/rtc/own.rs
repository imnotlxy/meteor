//! What this device publishes to be in a room's call, and in which form.
//!
//! Element Call reads both kinds of membership whatever mode it runs in, so
//! one is enough to be seen by all of them, and the newer one is taken where
//! the server allows: a sticky `rtc.member` event (MSC4143) where the server
//! makes events sticky, else the `call.member` state event of the call modes
//! from before slots, which every server takes. Both carry the fields the
//! reference implementations insist on, beyond those of MSC4143:
//! `member.user_id` and `member.device_id`, `m.call.intent`, the `livekit`
//! transport type and the slot `m.call#ROOM`.

use super::members::{CALL_APPLICATION, CALL_SLOT_ID, CallIntent, CallMember, MembershipKind};
use meteor_sync::sticky::STICKY_KEY_FIELD;
use ruma::{MilliSecondsSinceUnixEpoch, UserId, serde::JsonObject};
use serde_json::{Value, json};
use std::time::Duration;

/// How long a membership lasts unless it is sent again: the sticky duration
/// MSC4354 recommends, and the expiry of a state membership, which nothing
/// can take back on a server without delayed events.
pub const MEMBERSHIP_LIFETIME: Duration = Duration::from_secs(60 * 60);

/// The delay of the leave that takes this device out of a call once it stops
/// restarting it, from the 15 to 30 seconds MSC4143 recommends.
pub const LEAVE_DELAY: Duration = Duration::from_secs(20);

/// The delay of the leave handed to the SFU's JWT service, which restarts it
/// itself for as long as the media is connected: the hour MSC4195 asks for at
/// least, as a server may refuse a shorter one.
pub const DELEGATED_LEAVE_DELAY: Duration = Duration::from_secs(60 * 60);

/// The form the membership is published in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PublishMode {
    Sticky,
    State,
}

impl PublishMode {
    /// Sticky where the server advertises sticky events and hasn't been
    /// found to send them as ordinary ones.
    pub fn choose(sticky_advertised: bool, sticky_refused: bool) -> Self {
        match sticky_advertised && !sticky_refused {
            true => Self::Sticky,
            false => Self::State,
        }
    }
}

/// The device a membership is for.
#[derive(Clone, Copy, Debug)]
pub struct OwnDevice<'a> {
    pub user_id: &'a UserId,
    pub device_id: &'a str,
}

impl OwnDevice<'_> {
    /// The member ID of a state membership, which the reference
    /// implementation expects the LiveKit identity to be derived from.
    pub fn state_member_id(self) -> String {
        format!("{}:{}", self.user_id, self.device_id)
    }

    /// The state key of the device's state membership, in rooms whose
    /// version doesn't restrict state keys to their sender.
    pub fn state_key(self) -> String {
        format!("_{}_{}_{CALL_APPLICATION}", self.user_id, self.device_id)
    }
}

/// The content of a sticky membership as member `member_id`, published on
/// `transport`.
pub fn sticky_join(
    device: OwnDevice<'_>,
    member_id: &str,
    intent: CallIntent,
    transport: &JsonObject,
) -> Value {
    json!({
        "application": { "type": CALL_APPLICATION, "m.call.intent": intent.reference_name() },
        "slot_id": CALL_SLOT_ID,
        "member": {
            "id": member_id,
            "device_id": device.device_id,
            "user_id": device.user_id,
            "membership": "join",
        },
        STICKY_KEY_FIELD: member_id,
        "transports": { "published": [transport], "can_subscribe": ["livekit", "m.livekit"] },
    })
}

/// The sticky memberships of this device in the call other than `member_id`,
/// the one it is in the call as: those a process of it that ended without
/// leaving left behind, which stay until their delayed leave fires. A state
/// membership has the device's one state key, which the one it is in the call
/// with replaces.
pub fn sticky_left_behind(
    members: &[CallMember],
    device: OwnDevice<'_>,
    member_id: Option<&str>,
) -> Vec<String> {
    members
        .iter()
        .filter(|member| {
            member.kind == MembershipKind::Sticky
                && member.user_id == device.user_id
                && member.device_id.as_deref() == Some(device.device_id)
                && Some(member.member_id.as_str()) != member_id
        })
        .map(|member| member.member_id.clone())
        .collect()
}

/// Why a sticky membership ends.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeaveReason {
    /// The member hung up.
    Leave,
    /// The member stopped being heard from and its delayed leave was sent.
    DelayedLeave,
    /// The slot was closed, or counts as closed now (MSC4143 asks members to
    /// leave then, so that they don't come back when it opens).
    SlotClosed,
}

/// The content that ends the sticky membership `member_id`.
pub fn sticky_leave(member_id: &str, reason: LeaveReason) -> Value {
    let code = match reason {
        LeaveReason::Leave => "leave",
        LeaveReason::DelayedLeave => "delayed_leave",
        LeaveReason::SlotClosed => "slot_closed",
    };
    json!({
        "slot_id": CALL_SLOT_ID,
        "member": { "id": member_id, "membership": "leave" },
        STICKY_KEY_FIELD: member_id,
        "leave_reason": { "code": code },
    })
}

/// The content of a state membership created at `created`, which lasts
/// until `expires_at`, published on `transport`.
pub fn state_join(
    device: OwnDevice<'_>,
    intent: CallIntent,
    transport: &JsonObject,
    created: MilliSecondsSinceUnixEpoch,
    expires_at: MilliSecondsSinceUnixEpoch,
) -> Value {
    let expires = u64::from(expires_at.0).saturating_sub(u64::from(created.0));
    json!({
        "application": CALL_APPLICATION,
        "call_id": "",
        "scope": "m.room",
        "device_id": device.device_id,
        "membershipID": device.state_member_id(),
        "expires": expires,
        "created_ts": created,
        "m.call.intent": intent.reference_name(),
        "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
        "foci_preferred": [transport],
    })
}

/// The content that ends a state membership.
pub fn state_leave() -> Value {
    json!({})
}

#[cfg(test)]
#[path = "own_tests.rs"]
mod tests;
