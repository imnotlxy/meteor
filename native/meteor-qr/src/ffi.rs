//! The decoder as a reference-counted C handle, for the library that
//! exports it to hand to a camera backend in another one: the backend gets
//! [`offer`] and [`release`] as function pointers along with a handle of
//! its own, so frames go from the camera's thread to the decoder without
//! passing through Dart.

use crate::{Decoder, GrayPlane};
use std::sync::Arc;

/// A handle owning one reference to `decoder`.
pub fn into_raw(decoder: Decoder) -> *const Decoder {
    Arc::into_raw(Arc::new(decoder))
}

/// Another handle to the decoder `decoder` refers to.
///
/// # Safety
/// `decoder` must be a live handle from [`into_raw`] or [`retain`].
pub unsafe extern "C" fn retain(decoder: *const Decoder) -> *const Decoder {
    if decoder.is_null() {
        return decoder;
    }
    unsafe { Arc::increment_strong_count(decoder) };
    decoder
}

/// Gives up a handle; the decoder stops with the last one.
///
/// # Safety
/// `decoder` must be null or a live handle, released once.
pub unsafe extern "C" fn release(decoder: *const Decoder) {
    if !decoder.is_null() {
        drop(unsafe { Arc::from_raw(decoder) });
    }
}

/// [`Decoder::offer`] for a plane of `len` bytes at `data`, which the
/// decoder copies before this returns.
///
/// # Safety
/// `decoder` must be a live handle and `data` valid for reading `len` bytes.
pub unsafe extern "C" fn offer(
    decoder: *const Decoder,
    data: *const u8,
    len: usize,
    width: u32,
    height: u32,
    stride: usize,
) -> bool {
    let Some(decoder) = (unsafe { decoder.as_ref() }) else {
        return false;
    };
    if data.is_null() {
        return false;
    }
    let data = unsafe { std::slice::from_raw_parts(data, len) };
    decoder.offer(&GrayPlane {
        data,
        width,
        height,
        stride,
    })
}
