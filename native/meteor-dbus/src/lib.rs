//! Meteor on the session bus of a Linux desktop: the notifications of rooms
//! and calls on `org.freedesktop.Notifications` ([`server`]), those that go
//! through the notification portal ([`portal`]), and the connector side of
//! UnifiedPush ([`unifiedpush`]).
//!
//! The app (through `hub`) and the helper the bus starts for a push while the
//! app does not run (`unifiedpush-helper`) both speak D-Bus with what is
//! here, so that a notification looks the same whoever shows it and the
//! app's name on the bus changes hands in one place.
//!
//! Desktop integration is a convenience: nothing here fails when there is no
//! bus or nobody on it answers. What can't be shown is dropped, and what is
//! asked next tries again, which is also how a bus or a server that starts
//! late is found without polling.
//!
//! The crate is empty on every system but Linux.

#![cfg(target_os = "linux")]

mod image;
mod link;
pub mod portal;
mod record;
pub mod server;
pub mod unifiedpush;
mod wire;

#[cfg(any(test, feature = "testing"))]
pub mod testing;

pub use image::Image;
pub use link::Bus;
pub use record::Record;

/// Both the installed desktop file's name and the themed icon's.
pub const APP_ID: &str = "cc.lxy.meteor";
pub const APP_NAME: &str = "Meteor";

/// A ringing call as its notification names it, which outlives a switch of
/// accounts and, through the portal, the app itself.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NotifiedCall {
    pub account_id: Option<String>,
    pub room_id: String,
    pub call_id: String,
}

/// What the user did with the notification of a ringing call.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CallPress {
    Open,
    Answer,
    Decline,
}

/// A press on the notification of a call, with the activation token a
/// desktop may hand along for what brings the app forward.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallPressed {
    pub call: NotifiedCall,
    pub press: CallPress,
    pub activation_token: Option<String>,
}

/// The words on the notification of a call.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallLabels {
    pub open: String,
    pub answer: String,
    pub decline: String,
}

/// Whether the process runs in a Flatpak sandbox, where notifications that
/// have to outlive it, or to be shown as calls, go through the portal.
pub fn in_flatpak() -> bool {
    std::env::var_os("FLATPAK_ID").is_some()
}
