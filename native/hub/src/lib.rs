#![recursion_limit = "256"]

//! Rust-side Matrix client hub, exposed to Flutter through the C ABI in `ffi`.

mod client;
mod dto;
mod error;
mod ffi;
#[cfg(feature = "memdebug")]
mod memdebug;
