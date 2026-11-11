//! The account manager and the per-account object.
//!
//! An [`AccountManager`] holds every open [`Account`] by [`meteor_dto::AccountId`],
//! and which of them is in the foreground. What belongs to one account lives in
//! its `Account` and goes with it, so two accounts share nothing mutable; what
//! belongs to the device is in [`GlobalSettings`] and the [`layout`] of its
//! files.

mod account;
mod card_identity;
pub mod events;
pub mod layout;
pub mod legacy_layout;
mod manager;
pub mod qr_login;
mod removal;
mod settings;
mod sign_in;
mod standalone;

pub use account::{Account, AccountOpenError};
pub use events::{AccountEvent, AppEvent, EventSink, TimelineChanged, TimelineHistoryGap};
#[cfg(test)]
pub(crate) use manager::BEHIND_CAUGHT_UP;
pub(crate) use manager::account_summary;
pub use manager::{AccountManager, AccountRuntime, Issued, SyncPolicy};
pub use meteor_net::AccountTasks;
pub use qr_login::{
    GrantStart as QrGrantStart, Input as QrLoginInput, LoginStart as QrLoginStart, QrGrantSupport,
};
pub use settings::GlobalSettings;
pub use sign_in::PasswordLogin;
pub(crate) use standalone::ActionAccount;
