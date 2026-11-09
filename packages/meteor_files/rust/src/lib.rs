//! The clipboard of macOS and Windows for meteor_files: copying images to it
//! and reading the files or image a paste should attach. Dart calls the
//! exported functions on the platform thread, which Flutter runs the root
//! isolate on, and gets the outcome posted to a port.

#[cfg(any(target_os = "macos", windows))]
mod clipboard;
#[cfg(any(target_os = "macos", windows, test))]
#[cfg_attr(not(any(target_os = "macos", windows)), allow(dead_code))]
mod dart_port;
#[cfg(any(target_os = "macos", windows))]
mod ffi;
#[cfg(any(target_os = "macos", windows, test))]
#[cfg_attr(not(any(target_os = "macos", windows)), allow(dead_code))]
mod handoff;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(windows)]
mod windows;
