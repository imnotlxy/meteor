//! What Dart sends with each command: the argument object, one struct per
//! shape. Every one of them refuses a field it does not know, so that nothing
//! Dart means is dropped unseen.

mod account;
mod calls;
mod desktop;
mod encryption;
mod media;
mod messages;
mod push;
mod rooms;
mod search;
mod session;
mod share;
mod shared;
mod timeline;

pub use account::*;
pub use calls::*;
pub use desktop::*;
pub use encryption::*;
pub use media::*;
pub use messages::*;
pub use push::*;
pub use rooms::*;
pub use search::*;
pub use session::*;
pub use share::*;
pub use shared::*;
pub use timeline::*;
