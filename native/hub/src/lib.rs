#![recursion_limit = "256"]

//! Rust-side Matrix client hub, exposed to Flutter through the C ABI in `ffi`.

mod ffi;
#[cfg(feature = "headless")]
pub use ffi::headless;
#[cfg(feature = "memdebug")]
mod memdebug;
#[cfg(test)]
#[path = "client/testing/scratch.rs"]
mod scratch;
