//! The connector side of UnifiedPush's D-Bus specification: distributors own
//! `org.unifiedpush.Distributor.*` names, and the app owns [`SERVICE`] with
//! an `org.unifiedpush.Connector2` object at `/org/unifiedpush/Connector`,
//! which they call with endpoints and pushes.
//!
//! Two processes answer to the name, never at once: the app while it runs
//! ([`Connector`]), and while it does not, the helper the bus starts for a
//! call ([`take_calls`]). How the name changes hands between them is all in
//! [`name`], and both keep the registration in the same file
//! ([`Registration`]).

mod calls;
mod connector;
mod name;
mod registration;

pub use calls::Call;
pub use connector::{Connector, Distributor, Event, Unavailable};
pub use name::take_calls;
pub use registration::Registration;

/// The name distributors call the app by on the session bus. Flatpak lets an
/// app own names under its ID without asking.
pub const SERVICE: &str = "cc.lxy.meteor.UnifiedPush";
pub const CONNECTOR_PATH: &str = "/org/unifiedpush/Connector";
pub const CONNECTOR_INTERFACE: &str = "org.unifiedpush.Connector2";
pub const DISTRIBUTOR_PREFIX: &str = "org.unifiedpush.Distributor.";
pub const DISTRIBUTOR_PATH: &str = "/org/unifiedpush/Distributor";
pub const DISTRIBUTOR_INTERFACE: &str = "org.unifiedpush.Distributor2";

/// The connector's own reasons for a registration that failed, next to the
/// specification's that a distributor gives.
pub mod failure {
    /// The distributor is not running, nor can the bus start it.
    pub const UNREACHABLE: &str = "UNREACHABLE";
    /// Another process holds the app's name on the bus, which distributors
    /// would hand the registration to.
    pub const NAME_TAKEN: &str = "NAME_TAKEN";
}
