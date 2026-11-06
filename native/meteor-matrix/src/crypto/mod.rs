//! The driver around `OlmMachine`: requests out, sync data in, verification,
//! backup and recovery.
//!
//! [`CryptoDriver`] owns the machine and the lease on its store. Whatever
//! writes Olm state goes through [`CryptoDriver::guard`], which is where a
//! machine that another process has outdated gets replaced. [`OutgoingRequests`]
//! and [`E2eeSync`] are the two loops of a running account.

mod bootstrap;
mod driver;
mod outgoing;
pub(crate) mod pause;
mod refresh_lock;
mod store;
mod sync;
#[cfg(test)]
pub(crate) mod test_server;
mod tracking;

pub use bootstrap::OwnVerification;
pub use driver::{CryptoDriver, CryptoError, CryptoGuard, Holder};
pub use outgoing::{OutgoingHost, OutgoingRequests};
pub use refresh_lock::LeaseRefreshLock;
pub use sync::{E2eeChanges, E2eeHost, E2eeSync, Round, SyncEnd, earliest_of, sync_failure};
pub use tracking::{RoomMembersChange, changes_key_recipients};

#[cfg(test)]
mod bootstrap_tests;
#[cfg(test)]
mod crash_tests;
#[cfg(test)]
mod driver_tests;
#[cfg(test)]
mod live_tests;
#[cfg(test)]
mod outgoing_tests;
#[cfg(test)]
mod processes_tests;
#[cfg(test)]
mod sync_tests;
#[cfg(test)]
mod tracking_tests;
