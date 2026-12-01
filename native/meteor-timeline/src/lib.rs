//! The timeline from stored events up to what Dart reads, in layers:
//! [`event`] is what the store hands over, [`aggregator`] (L2) turns events
//! into [`item`] models whatever order they came in, [`project`] (L3) turns
//! models into the messages Dart shows, and [`snapshot`] publishes those.
//! Where the timeline meets the store, sync and the room's state, it takes
//! plain data or asks a narrow trait, so it does no I/O.

pub mod aggregator;
pub mod calls;
pub mod event;
pub mod item;
pub mod project;
pub mod receipts;
pub mod snapshot;

#[cfg(test)]
mod aggregator_tests;
#[cfg(test)]
mod cache_tests;
#[cfg(test)]
mod calls_tests;
#[cfg(test)]
mod malformed_tests;
#[cfg(test)]
mod project_tests;
#[cfg(test)]
mod testing;
