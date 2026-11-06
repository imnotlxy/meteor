//! Signing in and out, the stored session, sync and push: the lifecycle of the account's session.

pub(super) mod card_identity;
pub(super) mod layout;
pub(super) mod legacy_layout;
mod legacy_password_refresh;
pub(super) mod lifecycle;
mod login_callback;
pub(super) mod notification_actions;
#[cfg(test)]
mod probe_tests;
pub(super) mod push;
pub(super) mod registry;
#[cfg(test)]
pub(super) mod stale_session_tests;
pub(super) mod store_repair;
pub(super) mod sync;
pub(super) mod tasks;
pub(super) mod validity;
