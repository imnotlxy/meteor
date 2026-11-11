//! Test infrastructure of the crates above this one. Nothing here needs a
//! real homeserver or knows about the rest of Meteor.

mod scratch;
#[cfg(test)]
mod scratch_tests;
mod server;
#[cfg(test)]
mod server_tests;

pub use scratch::{ScratchDir, scratch_dir, scratch_dir_in};
pub use server::{
    HeldAnswers, LateRequests, Requests, Route, plain_http_server, read_request, scripted_server,
};
