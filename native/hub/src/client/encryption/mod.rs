//! End-to-end encryption: verification, identity warnings and resetting the identity.

pub(super) mod identity_reset;
pub(super) mod identity_warnings;
#[cfg(test)]
pub(super) mod identity_warnings_tests;
pub(super) mod key_backup;
#[cfg(test)]
mod pushed_backup_key_tests;
pub(super) mod verification;
pub(super) mod verification_sync;
