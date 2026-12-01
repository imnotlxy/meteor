//! Data transfer objects shared with Dart.
//!
//! Every type here is serialized with `serde_json` using camelCase field names
//! and camelCase enum variants. Their Dart models in `lib/models/generated`
//! are written from these definitions by `just ffi-gen`: what a type, a field
//! or a variant says with `#[dart(...)]` is how it reads there, see
//! `docs/ffi.md`. The few marked `external` are classes Dart writes by hand.
//!
//! The crate also owns what every layer shares: [`AccountId`], the error codes
//! and the envelopes of the command protocol in `native/headless/PROTOCOL.md`.

mod account;
mod auth;
mod calls;
mod commands;
#[cfg(test)]
mod contract_tests;
mod desktop;
mod devices;
mod discover;
mod drafts;
mod edit_history;
mod envelope;
mod error;
mod event_source;
mod events;
mod image_packs;
mod knocks;
mod link_previews;
mod message_document;
mod messages;
mod power_levels;
mod presence;
mod previews;
mod push;
mod rooms;
mod security;
mod share;
mod spaces;
mod transfers;
mod typing;
mod users;
mod verification;

pub use meteor_dto_macros::Dart;

pub use account::*;
pub use auth::*;
pub use calls::*;
pub use commands::*;
pub use desktop::*;
pub use devices::*;
pub use discover::*;
pub use drafts::*;
pub use edit_history::*;
pub use envelope::*;
pub use error::*;
pub use event_source::*;
pub use events::*;
pub use image_packs::*;
pub use knocks::*;
pub use link_previews::*;
pub use message_document::*;
pub use messages::*;
pub use power_levels::*;
pub use presence::*;
pub use previews::*;
pub use push::*;
pub use rooms::*;
pub use security::*;
pub use share::*;
pub use spaces::*;
pub use transfers::*;
pub use typing::*;
pub use users::*;
pub use verification::*;
