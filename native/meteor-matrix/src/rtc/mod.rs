//! What MatrixRTC calls are built on: the sticky events that say who is in a
//! call, the delayed events that take a member out once its device stops
//! being heard from, and the LiveKit SFUs the media goes through.

mod delayed;
#[cfg(test)]
mod live_tests;
mod livekit;
#[cfg(test)]
mod livekit_live_tests;
mod livekit_requests;
mod requests;
mod sfu;
mod sticky;
#[cfg(test)]
mod testing;
mod transports;

pub use delayed::{
    DelayedEvent, DelayedEventError, DelayedEventSupport, DelayedEvents, DelayedStateEvent,
};
pub use livekit::{
    LEGACY_SLOT_ID, LiveKitClaims, legacy_livekit_identity, livekit_identity, livekit_room_name,
};
pub use requests::DelayedAction;
pub use sfu::{DelayedLeave, LiveKit, LiveKitError, LiveKitToken, SfuRole, TokenRequest};
pub use sticky::{StickyEntry, StickyError, StickyEvents, StickyMap};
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
