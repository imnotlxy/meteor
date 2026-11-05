//! Media of messages and rooms: thumbnails and images, downloads, the player cache and transfers.

pub(super) mod animation;
pub(super) mod blurhash;
pub(super) mod cache;
pub(super) mod download;
pub(super) mod image_metadata;
pub(super) mod images;
pub(super) mod outgoing_image;
pub(super) mod room_history;
pub(super) mod streamed_upload;
#[cfg(test)]
pub(super) mod transfer_tests;
pub(super) mod transfers;
