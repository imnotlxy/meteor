//! What MatrixRTC calls are built on: the sticky events that say who is in a
//! call, the delayed events that take a member out once its device stops
//! being heard from, the LiveKit SFUs the media goes through, and the
//! notifications that ring others into a call.

mod delayed;
mod invites;
#[cfg(test)]
mod live_tests;
mod livekit;
#[cfg(test)]
mod livekit_live_tests;
mod livekit_requests;
mod media_keys;
mod members;
mod own;
mod power;
mod requests;
mod sfu;
mod slot;
mod sticky;
#[cfg(test)]
mod testing;
mod transports;

pub use delayed::{
    DelayedEvent, DelayedEventError, DelayedEventSupport, DelayedEvents, DelayedStateEvent,
};
pub use invites::{
    DECLINE_STICKY_DURATION, Invite, Mentions, NOTIFICATION_LIFETIME, NOTIFICATION_STICKY_DURATION,
    NotificationEvent, NotificationKind, RINGING_HORIZON, RTC_DECLINE, RTC_NOTIFICATION, Ringing,
    Rung, SentRing, SentRingState, Silence, decline_content, decline_of, is_decline_type,
    is_notification_type, notification_content,
};
pub use livekit::{
    LEGACY_SLOT_ID, LiveKitClaims, legacy_livekit_identity, livekit_identity, livekit_room_name,
};
pub use media_keys::{
    Deliveries, ELEMENT_ENCRYPTION_KEYS, Inbound, KeyMessage, KeySender, MEDIA_KEY_EVENT_TYPES,
    MediaKey, MembershipSeal, Outbound, Parcel, ParticipantKey, RTC_ENCRYPTION_KEY, ReceivedKey,
    Recipient, Rollout, Shipment, key_content, recipients, sealed_member,
};
pub use members::{
    CALL_MEMBER, CALL_SLOT_ID, CallIntent, CallMember, CallMembers, Join, MembershipKind,
    RTC_MEMBER, StateMembership, call_members, joined_membership, own_activity,
};
pub use own::{
    DELEGATED_LEAVE_DELAY, LEAVE_DELAY, LeaveReason, MEMBERSHIP_LIFETIME, OwnDevice, PublishMode,
    state_join, state_leave, sticky_join, sticky_leave, sticky_left_behind,
};
pub use power::{
    MEMBERSHIP_STATE_TYPES, creation_power_levels, may_open_to_members, opened_to_members,
    state_level,
};
pub use requests::DelayedAction;
pub use sfu::{DelayedLeave, LiveKit, LiveKitError, LiveKitToken, SfuRole, TokenRequest};
pub use slot::{
    RTC_SLOT, SLOT_PLACES, Slot, SlotAccess, SlotEncryption, SlotStatus, may_open_slot,
    open_slot_content,
};
pub use sticky::{StickyEntry, StickyError, StickyEvents, StickyMap};
pub(crate) use sticky::{decrypt_sticky_with, map_of};
pub use transports::{LiveKitAccess, LiveKitTransport};

use crate::crypto::{CryptoDriver, Security};
use crate::send::MachineMessages;
use meteor_net::Net;
use meteor_store::Store;
use std::sync::Arc;

/// The sticky and delayed events of an account, and its way into SFUs.
pub struct Rtc {
    pub sticky: Arc<StickyEvents>,
    pub delayed: DelayedEvents,
    pub livekit: LiveKit,
}

impl Rtc {
    pub(crate) fn new(
        net: Net,
        store: Arc<Store>,
        crypto: CryptoDriver,
        security: Arc<Security>,
        machine: Arc<MachineMessages>,
    ) -> Self {
        Self {
            sticky: Arc::new(StickyEvents::new(
                net.clone(),
                store,
                crypto,
                security.clone(),
                machine.clone(),
            )),
            delayed: DelayedEvents::new(net.clone(), security, machine),
            livekit: LiveKit::new(net),
        }
    }
}
