//! What MatrixRTC calls are built on: the sticky events that say who is in a
//! call, and the delayed events that take a member out once its device stops
//! being heard from.

mod delayed;
#[cfg(test)]
mod live_tests;
mod requests;
mod sticky;
#[cfg(test)]
mod testing;

pub use delayed::{
    DelayedEvent, DelayedEventError, DelayedEventSupport, DelayedEvents, DelayedStateEvent,
};
pub use requests::DelayedAction;
pub use sticky::{StickyEntry, StickyError, StickyEvents, StickyMap};

use crate::crypto::{CryptoDriver, Security};
use crate::send::MachineMessages;
use meteor_net::Net;
use meteor_store::Store;
use std::sync::Arc;

/// The sticky and delayed events of an account.
pub struct Rtc {
    pub sticky: Arc<StickyEvents>,
    pub delayed: DelayedEvents,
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
            delayed: DelayedEvents::new(net, security, machine),
        }
    }
}
