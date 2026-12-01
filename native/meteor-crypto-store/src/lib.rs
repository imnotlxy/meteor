//! The crypto store: what `OlmMachine` keeps of an account, and the lease that
//! says which process of the account may change it.
//!
//! The file is the one `matrix-sdk-sqlite` writes, table for table and byte for
//! byte, so stores from earlier versions open as they are. Nothing in it is
//! encrypted: neither the SDK's store nor this one was ever given a passphrase.

#[cfg(test)]
mod backup_switch_tests;
mod clock;
mod connections;
mod error;
mod fence;
mod hold;
#[cfg(test)]
mod lease_commit_tests;
mod migrations;
mod pause;
#[cfg(test)]
mod room_key_index_tests;
mod store;
#[cfg(any(test, feature = "test-scope"))]
mod write_counts;

pub use clock::{Clock, SystemClock};
pub use connections::WRITE_LOCK_NAME;
pub use error::{LeaseFault, StoreError};
pub use fence::{Fence, LOCK_KEY};
pub use hold::LeaseHold;
pub use store::{BetweenSyncs, CustomEdit, DATABASE_NAME, HeldSave, OlmStore};
#[cfg(any(test, feature = "test-scope"))]
pub use write_counts::WriteCost;
