//! Test infrastructure of the crates above this one. Nothing here needs a
//! real homeserver or knows about the rest of Meteor.

mod device_grant;
mod open_stores;
mod rendezvous;
pub mod scope;
pub mod scoped;
mod scratch;
#[cfg(test)]
mod scratch_tests;
mod server;
#[cfg(test)]
mod server_tests;
mod spawn;
mod tls;
#[cfg(unix)]
mod umask;

pub use device_grant::{FakeDeviceGrant, USER_CODE};
pub use open_stores::OpenStores;
pub use rendezvous::FakeRendezvous;
pub use scratch::{ScratchDir, scratch_dir, scratch_dir_in};
pub use server::{
    Asked, HeldAnswers, LateRequests, Requests, Route, headed_server, plain_http_server,
    read_request, scripted_server,
};
pub use spawn::{Stream, Streams, spawn};
pub use tls::https_front;
#[cfg(test)]
pub(crate) use tls::test_root;
#[cfg(unix)]
pub use umask::let_others_read_new_files;
