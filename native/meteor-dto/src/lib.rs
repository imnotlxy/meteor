//! Data transfer objects shared with Dart.
//!
//! Every type here is serialized with `serde_json` using camelCase field names
//! and camelCase enum variants; the Dart side decodes them in
//! `lib/services/native/hub_models.dart`. Keep both in sync when editing.
//!
//! The crate also owns what every layer shares: [`AccountId`], the error codes
//! and the envelopes of the command protocol in `native/headless/PROTOCOL.md`.

mod account;
mod auth;
mod calls;
mod devices;
mod discover;
mod drafts;
mod edit_history;
mod envelope;
mod error;
mod event_source;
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

pub use account::*;
pub use auth::*;
pub use calls::*;
pub use devices::*;
pub use discover::*;
pub use drafts::*;
pub use edit_history::*;
pub use envelope::*;
pub use error::*;
pub use event_source::*;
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
