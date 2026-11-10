//! GStreamer playback for Meteor on Linux and Windows, behind the
//! `video_player` and `just_audio` platform interfaces the Dart side of this
//! plugin implements.
//!
//! Each player is a `playbin` driven by its own control thread, so no
//! GStreamer state change ever runs on a Flutter thread. Video frames leave
//! through an `appsink` as RGBA into a [`texture::FrameSlot`] that the
//! plugin's C glue hands to Flutter as a pixel buffer texture. Everything
//! else Dart learns arrives as JSON events on the port given to
//! [`ffi::meteor_gst_init`].
//!
//! On Linux the same library opens cameras for the QR scanner, see
//! [`camera`]. On Windows it plays from the GStreamer libraries bundled next
//! to the app, see [`bundled`].

#![cfg(any(target_os = "linux", target_os = "windows"))]

#[cfg(any(target_os = "windows", test))]
mod bundled;
#[cfg(target_os = "linux")]
mod camera;
#[cfg(all(test, target_os = "linux"))]
mod camera_tests;
mod dart_port;
mod events;
mod failure;
pub mod ffi;
#[cfg(test)]
mod pipeline_tests;
mod player;
#[cfg(target_os = "linux")]
mod portal;
#[cfg(all(test, target_os = "linux"))]
mod portal_tests;
mod probe;
#[cfg(test)]
#[path = "../../../../native/meteor-net/src/testing/scratch.rs"]
mod scratch;
#[cfg(test)]
mod test_init;
mod texture;
