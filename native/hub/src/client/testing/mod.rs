//! Test infrastructure shared by the tests of every group.

#[cfg(test)]
pub(super) mod homeserver;
#[cfg(test)]
pub(super) mod slow_event_store;

#[cfg(test)]
mod scratch;
#[cfg(test)]
mod scratch_tests;

#[cfg(test)]
pub(super) use scratch::{ScratchDir, scratch_dir};
