//! What the crate's tests share.

#[path = "../../hub/src/client/testing/scratch.rs"]
mod scratch;

pub(crate) use scratch::scratch_dir;
