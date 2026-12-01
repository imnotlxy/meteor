//! The driver around `OlmMachine`: requests out, sync data in, verification,
//! backup and recovery.
//!
//! [`CryptoDriver`] owns the machine and the lease on its store. Whatever
//! writes Olm state goes through [`CryptoDriver::guard`], which is where a
//! machine that another process has outdated gets replaced, and whatever
//! encrypts with Olm or takes keys out for the server through
//! [`CryptoDriver::guard_between_syncs`]. [`OutgoingRequests`]
//! and [`E2eeSync`] are the two loops of a running account.

mod account_data;
mod backup;
mod backup_stream;
mod bootstrap;
mod catch_up;
mod driver;
mod early_dones;
mod handover;
mod identity_reset;
mod identity_warnings;
mod kept_identities;
mod key_downloads;
mod key_queries;
mod lease_lock;
mod outgoing;
mod parked;
pub(crate) mod pause;
mod reader_store;
mod recovery;
mod refresh_lock;
mod room_messages;
mod secret_storage;
mod security;
mod security_error;
mod store;
mod store_forwarding;
mod sync;
#[cfg(test)]
pub(crate) mod test_server;
mod to_device;
mod tracking;
mod verification;
mod verification_timeout;

pub use backup::{BackedUpKey, BackupPhase, ImportedKeys};
pub use bootstrap::OwnVerification;
pub use catch_up::CatchUp;
pub use driver::{
    CryptoDriver, CryptoError, CryptoGuard, CryptoStoreAccess, Holder, LeaseLooks, Reader,
    VerificationHold,
};
#[cfg(test)]
pub(crate) use kept_identities::{kept_identities, new_identity_kept};
#[cfg(test)]
pub(crate) use key_downloads::UNDECRYPTABLE_GRACE;
pub use key_downloads::{
    DecryptedEvents, FetchedRoomKeys, KeyReport, KeyRequest, KeysOnScreen, RoomKeysOutcome,
};
pub use outgoing::{HoldBack, OutgoingHost, OutgoingRequests};
pub use reader_store::{ReaderTakesNoLease, Unsaved};
pub use recovery::RecoveryState;
pub use refresh_lock::LeaseRefreshLock;
pub use room_messages::RoomEvents;
pub use security::{IdentitiesChanged, Security};
pub use security_error::SecurityError;
pub use sync::{
    E2eeChanges, E2eeHost, E2eeSync, KeysTrouble, Round, SyncEnd, WaitingKeys, earliest_of,
    sync_failure, take_in_waiting_keys,
};
pub use to_device::{DeviceOf, KeyTrust, key_trust};
pub use tracking::{RoomMembersChange, changes_key_recipients};
pub use verification::RoomTimeline;

#[cfg(test)]
pub(crate) use processes_tests::take_in as take_in_for_test;

#[cfg(test)]
mod between_syncs_tests;
#[cfg(test)]
mod bootstrap_tests;
#[cfg(test)]
mod crash_tests;
#[cfg(test)]
mod driver_tests;
#[cfg(test)]
mod identity_reset_tests;
#[cfg(test)]
mod lease_lock_tests;
#[cfg(test)]
mod live_tests;
#[cfg(test)]
mod outgoing_tests;
#[cfg(test)]
mod power_cut_tests;
#[cfg(test)]
mod processes_tests;
#[cfg(test)]
mod reader_tests;
#[cfg(test)]
mod security_tests;
#[cfg(test)]
mod sync_tests;
#[cfg(test)]
mod to_device_tests;
#[cfg(test)]
mod tracking_tests;
#[cfg(test)]
mod verification_driving_tests;
#[cfg(test)]
mod verification_processes_tests;
#[cfg(test)]
mod verification_qr_tests;
#[cfg(test)]
mod verification_sas_tests;
#[cfg(test)]
mod write_cost_tests;
