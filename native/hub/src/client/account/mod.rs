//! The signed-in account itself: its profile, devices, account data and the settings kept there,
//! and presence.

pub(super) mod data;
pub(super) mod devices;
pub(super) mod emoji_preferences;
#[cfg(test)]
pub(super) mod emoji_preferences_tests;
pub(super) mod presence;
pub(super) mod profile;
pub(super) mod read_receipt_privacy;
pub(super) mod uiaa;
