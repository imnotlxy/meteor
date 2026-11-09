//! What a room's call reads as for this device, worked out from what the
//! store and the sticky map hold without asking anyone.

use crate::rooms::state;
use crate::rtc::{
    CALL_MEMBER, CallIntent, CallMember, CallMembers, OwnDevice, RTC_MEMBER, RTC_SLOT, SLOT_PLACES,
    SentRing, SentRingState, Slot, SlotAccess, StateMembership, StickyMap, call_members,
    may_open_slot, may_open_to_members, opened_to_members, own_activity, state_level,
};
use meteor_dto::{
    CallCapabilitiesData, CallEndReasonData, CallIntentData, CallMembershipData,
    CallParticipantData, CallSessionData, CallSlotData, CallSlotStatusData, ErrorCode,
    OutgoingRingData, OutgoingRingStateData, OwnCallData, OwnCallStateData,
};
use meteor_store::{ReadTx, RoomEncryption, StoreError};
use ruma::{
    Int, MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, RoomId, UInt, UserId,
    events::{MessageLikeEventType, StateEventType, room::power_levels::RoomPowerLevels},
    serde::JsonObject,
};
use serde_json::Value;
use std::collections::BTreeSet;

/// What this device says of the call in a room.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct OwnStatus {
    pub(crate) state: OwnCallStateData,
    pub(crate) intent: CallIntent,
    pub(crate) member_id: Option<String>,
    pub(crate) error: Option<ErrorCode>,
    pub(crate) ended: Option<CallEndReasonData>,
    /// The ring this device sent on starting the call.
    pub(crate) ring: Option<SentRing>,
}

/// What the server offers calls, once asked.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Capabilities {
    pub(crate) delayed_leave: bool,
    pub(crate) sticky: bool,
    pub(crate) sfu: bool,
}

/// What the store says of a room's call.
#[derive(Debug)]
pub(crate) struct RoomCall {
    pub(crate) slot: SlotAccess,
    /// Unknown counts as encrypted: only a room proven otherwise has media
    /// that isn't.
    pub(crate) room_encrypted: bool,
    pub(crate) members: CallMembers,
    pub(crate) may_open_slot: bool,
    pub(crate) may_publish_state: bool,
    pub(crate) may_publish_sticky: bool,
    pub(crate) members_may_publish_state: bool,
    pub(crate) members_may_publish_sticky: bool,
    /// The user may lower the membership levels to let every member publish.
    pub(crate) may_open_to_members: bool,
    /// The power levels as sent, which opening to members starts from.
    pub(crate) power_levels: Option<JsonObject>,
}

/// The `call.member` state events and the memberships of their senders, as
/// read in one transaction.
pub(crate) struct StoredCall {
    slot: Slot,
    room_encrypted: bool,
    state: Vec<(String, OwnedEventId, JsonObject)>,
    gone: BTreeSet<OwnedUserId>,
    power_levels: RoomPowerLevels,
    /// As sent, for the levels of the membership types, see
    /// [`crate::rtc::state_level`].
    power_levels_content: Option<JsonObject>,
}

/// Reads what the call of `room_id` needs of the store. `sticky_senders` are
/// the senders of the room's sticky events, whose membership counts too.
pub(crate) fn read_stored_call(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    sticky_senders: &BTreeSet<OwnedUserId>,
) -> Result<StoredCall, StoreError> {
    let room_encrypted = tx
        .room(room_id)?
        .is_none_or(|row| row.encryption != RoomEncryption::NotEncrypted);
    let mut slots = Vec::new();
    for (event_type, state_key) in SLOT_PLACES {
        let event_type = StateEventType::from(event_type);
        slots.push(state::content::<JsonObject>(
            tx,
            room_id,
            &event_type,
            state_key,
        )?);
    }
    let state: Vec<(String, OwnedEventId, JsonObject)> = tx
        .state_events_of_type(room_id, &StateEventType::from(CALL_MEMBER))?
        .into_iter()
        .filter_map(|row| {
            let event = serde_json::from_str::<JsonObject>(row.raw.json().get()).ok()?;
            Some((row.state_key, row.event_id, event))
        })
        .collect();
    let state_senders = state.iter().filter_map(|(_, _, event)| {
        event
            .get("sender")
            .and_then(Value::as_str)
            .and_then(|sender| UserId::parse(sender).ok())
    });
    let senders: BTreeSet<OwnedUserId> = sticky_senders
        .iter()
        .cloned()
        .chain(state_senders)
        .collect();
    let mut gone = BTreeSet::new();
    for sender in senders {
        let member = state::content::<JsonObject>(
            tx,
            room_id,
            &StateEventType::RoomMember,
            sender.as_str(),
        )?;
        let membership = member
            .as_ref()
            .and_then(|content| content.get("membership"))
            .and_then(Value::as_str);
        if membership.is_some_and(|membership| membership != "join") {
            gone.insert(sender);
        }
    }
    Ok(StoredCall {
        slot: Slot::of(slots),
        room_encrypted,
        state,
        gone,
        power_levels: state::power_levels(tx, room_id)?,
        power_levels_content: state::content::<JsonObject>(
            tx,
            room_id,
            &StateEventType::RoomPowerLevels,
            "",
        )?,
    })
}

impl StoredCall {
    fn memberships(&self) -> Vec<StateMembership<'_>> {
        self.state
            .iter()
            .map(|(state_key, event_id, event)| StateMembership {
                state_key,
                event_id,
                event,
            })
            .collect()
    }

    /// When `own_user_id`'s devices joined or left the call, as far as the
    /// room still tells.
    pub(crate) fn own_activity(
        &self,
        sticky: &StickyMap,
        own_user_id: &UserId,
    ) -> Vec<MilliSecondsSinceUnixEpoch> {
        own_activity(sticky, &self.memberships(), own_user_id)
    }

    /// Whether `user_id` may mention the whole room.
    pub(crate) fn may_notify_room(&self, user_id: &UserId) -> bool {
        self.power_levels
            .user_can_trigger_room_notification(user_id)
    }

    /// The room's call at `now`, with the members of `sticky` and what
    /// `own_user_id` may do in it.
    pub(crate) fn at(
        self,
        sticky: &StickyMap,
        now: MilliSecondsSinceUnixEpoch,
        own_user_id: &UserId,
    ) -> RoomCall {
        let state = self.memberships();
        let slot = self.slot.access(self.room_encrypted);
        let members = match slot.holds_members() {
            true => call_members(sticky, &state, now, |user| self.gone.contains(user)),
            false => CallMembers {
                members: Vec::new(),
                next_expiry: None,
            },
        };
        let sticky_type = match self.room_encrypted {
            true => MessageLikeEventType::RoomEncrypted,
            false => MessageLikeEventType::from(RTC_MEMBER),
        };
        let membership_level =
            Int::new_saturating(state_level(self.power_levels_content.as_ref(), CALL_MEMBER));
        let sticky_level = self.power_levels.for_message(sticky_type);
        let own_level = self.power_levels.for_user(own_user_id);
        let members_level = self.power_levels.users_default;
        RoomCall {
            slot,
            room_encrypted: self.room_encrypted,
            members,
            may_open_slot: may_open_slot(&self.power_levels, own_user_id) && slot.may_be_opened(),
            may_publish_state: own_level >= membership_level,
            may_publish_sticky: own_level >= sticky_level,
            members_may_publish_state: members_level >= membership_level,
            members_may_publish_sticky: members_level >= sticky_level,
            may_open_to_members: self
                .power_levels_content
                .as_ref()
                .is_some_and(|content| opened_to_members(content).is_some())
                && may_open_to_members(
                    &self.power_levels,
                    self.power_levels_content.as_ref(),
                    own_user_id,
                ),
            power_levels: self.power_levels_content,
        }
    }
}

impl RoomCall {
    /// Whether anyone but this device is in the call.
    pub(crate) fn is_ongoing(&self, own: OwnDevice<'_>) -> bool {
        self.members
            .members
            .iter()
            .any(|member| !is_own(own, member))
    }

    /// Whether this device may publish a membership the way `capabilities`
    /// say it would: as a state event until known otherwise.
    pub(crate) fn may_publish(&self, capabilities: Option<Capabilities>) -> bool {
        match capabilities {
            Some(Capabilities { sticky: true, .. }) => self.may_publish_sticky,
            Some(_) | None => self.may_publish_state,
        }
    }

    /// Whether every member may publish a membership as this device would.
    pub(crate) fn members_may_publish(&self, capabilities: Option<Capabilities>) -> bool {
        match capabilities {
            Some(Capabilities { sticky: true, .. }) => self.members_may_publish_sticky,
            Some(_) | None => self.members_may_publish_state,
        }
    }

    pub(crate) fn may_join(&self, own: OwnDevice<'_>, capabilities: Option<Capabilities>) -> bool {
        self.slot.allows_joining(self.is_ongoing(own)) && self.may_publish(capabilities)
    }
}

fn is_own(own: OwnDevice<'_>, member: &CallMember) -> bool {
    member.user_id == own.user_id && member.device_id.as_deref() == Some(own.device_id)
}

pub(crate) fn intent_data(intent: CallIntent) -> CallIntentData {
    match intent {
        CallIntent::Audio => CallIntentData::Audio,
        CallIntent::Video => CallIntentData::Video,
    }
}

pub(crate) fn intent_of(data: CallIntentData) -> CallIntent {
    match data {
        CallIntentData::Audio => CallIntent::Audio,
        CallIntentData::Video => CallIntent::Video,
    }
}

fn slot_status(slot: SlotAccess) -> CallSlotStatusData {
    match slot {
        SlotAccess::Absent => CallSlotStatusData::Absent,
        SlotAccess::Open { .. } => CallSlotStatusData::Open,
        SlotAccess::Closed => CallSlotStatusData::Closed,
        SlotAccess::EncryptionMissing => CallSlotStatusData::EncryptionMissing,
        SlotAccess::UnknownEncryption => CallSlotStatusData::UnknownEncryption,
    }
}

fn idle() -> OwnCallData {
    OwnCallData {
        state: OwnCallStateData::Idle,
        intent: None,
        member_id: None,
        error_code: None,
        end_reason: None,
    }
}

/// What became of the ring this device sent, while it is in the call it
/// started: `declined_by` are the senders of declines referencing it.
pub(crate) fn ring_data(
    call: &RoomCall,
    own_device: OwnDevice<'_>,
    own: Option<&OwnStatus>,
    declined_by: &BTreeSet<OwnedUserId>,
    now: MilliSecondsSinceUnixEpoch,
) -> Option<OutgoingRingData> {
    let own = own?;
    if !matches!(
        own.state,
        OwnCallStateData::Joining | OwnCallStateData::Joined
    ) {
        return None;
    }
    let ring = own.ring.as_ref()?;
    let state = ring.state(declined_by, call.is_ongoing(own_device), now)?;
    Some(OutgoingRingData {
        event_id: ring.event_id.to_string(),
        state: match state {
            SentRingState::Ringing => OutgoingRingStateData::Ringing,
            SentRingState::Declined => OutgoingRingStateData::Declined,
            SentRingState::Unanswered => OutgoingRingStateData::Unanswered,
        },
        expires_at_millis: ring.expires_at.0.into(),
    })
}

/// When `ring` reads differently by itself: when its lifetime runs out
/// while it still rings.
pub(crate) fn ring_change(ring: Option<&OutgoingRingData>) -> Option<MilliSecondsSinceUnixEpoch> {
    ring.filter(|ring| ring.state == OutgoingRingStateData::Ringing)
        .map(|ring| MilliSecondsSinceUnixEpoch(UInt::new_saturating(ring.expires_at_millis)))
}

/// The call of `room_id` as Dart is told of it.
pub(crate) fn session_data(
    room_id: &RoomId,
    call: &RoomCall,
    own_device: OwnDevice<'_>,
    own: Option<&OwnStatus>,
    capabilities: Option<Capabilities>,
    ring: Option<OutgoingRingData>,
) -> CallSessionData {
    let participants = call
        .members
        .members
        .iter()
        .map(|member| CallParticipantData {
            user_id: member.user_id.to_string(),
            device_id: member.device_id.clone(),
            member_id: member.member_id.clone(),
            intent: member.intent.map(intent_data),
            livekit_identities: member.livekit_identities.clone(),
            is_own_device: is_own(own_device, member),
            joined_at_millis: member.joined_at.0.into(),
        })
        .collect();
    let own = own.map_or_else(idle, |own| OwnCallData {
        state: own.state,
        intent: Some(intent_data(own.intent)),
        member_id: own.member_id.clone(),
        error_code: own.error,
        end_reason: own.ended,
    });
    let in_call = matches!(
        own.state,
        OwnCallStateData::Joining | OwnCallStateData::Joined | OwnCallStateData::Leaving
    );
    CallSessionData {
        room_id: room_id.to_string(),
        slot: CallSlotData {
            status: slot_status(call.slot),
            can_open: call.may_open_slot,
        },
        media_encrypted: call.slot.media_encrypted(call.room_encrypted),
        participants,
        own,
        can_join: !in_call && call.may_join(own_device, capabilities),
        membership: CallMembershipData {
            may_publish: call.may_publish(capabilities),
            members_may_publish: call.members_may_publish(capabilities),
            can_open_to_members: call.may_open_to_members,
        },
        capabilities: capabilities.map(|capabilities| CallCapabilitiesData {
            delayed_leave: capabilities.delayed_leave,
            sticky_membership: capabilities.sticky,
            sfu: capabilities.sfu,
        }),
        ring,
    }
}

/// The senders of the sticky events of `map`, whose room memberships say
/// whether their call memberships count.
pub(crate) fn sticky_senders(map: &StickyMap) -> BTreeSet<OwnedUserId> {
    map.entries
        .values()
        .map(|entry| entry.event.sender.clone())
        .collect()
}

/// When the call reads differently with nothing arriving: a state or a
/// sticky membership running out.
pub(crate) fn next_change(
    call: &RoomCall,
    sticky: &StickyMap,
) -> Option<MilliSecondsSinceUnixEpoch> {
    [call.members.next_expiry, sticky.next_expiry]
        .into_iter()
        .flatten()
        .min()
}

/// The slot type, for opening it.
pub(crate) fn slot_event_type() -> StateEventType {
    StateEventType::from(RTC_SLOT)
}

#[cfg(test)]
#[path = "calls_view_tests.rs"]
mod tests;
