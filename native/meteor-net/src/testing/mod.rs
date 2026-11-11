//! Test infrastructure of the crates above this one. Nothing here needs a
//! real homeserver or knows about the rest of Meteor.

mod device_grant;
mod rendezvous;
mod scratch;
#[cfg(test)]
mod scratch_tests;
mod server;
#[cfg(test)]
mod server_tests;

pub use scratch::{ScratchDir, scratch_dir, scratch_dir_in};
pub use device_grant::{FakeDeviceGrant, USER_CODE};
pub use rendezvous::FakeRendezvous;
pub use server::{
    Asked, HeldAnswers, LateRequests, Requests, Route, headed_server, plain_http_server,
    read_request, scripted_server,
};
