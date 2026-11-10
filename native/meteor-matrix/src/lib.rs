//! The Matrix client: one independent [`accounts`] object per signed-in account,
//! each with its own network client, store, crypto, sync and models.

pub mod accounts;
pub mod crypto;
pub mod import;
pub mod media;
pub mod notify;
pub mod ops;
pub mod rooms;
pub mod rtc;
pub mod runtime;
pub mod search;
pub mod send;
pub mod share;
#[cfg(test)]
mod testing;
pub mod timelines;
mod uninterrupted;
