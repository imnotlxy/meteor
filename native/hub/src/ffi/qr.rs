//! The QR code decoder every platform's camera backend hands its frames to,
//! straight from the camera's thread: a backend gets a handle of its own
//! and the address of [`meteor_qr_decoder_offer`] and
//! [`meteor_qr_decoder_release`]. Codes are posted to the Dart port given
//! to [`meteor_qr_decoder_new`] as JSON, `{"text": …, "bytes": [...]}`.

use allo_isolate::Isolate;
use meteor_qr::{Decoder, ffi};

/// A decoder posting what it reads to `port`, or null when its thread could
/// not start. Released with [`meteor_qr_decoder_release`].
#[unsafe(no_mangle)]
pub extern "C" fn meteor_qr_decoder_new(port: i64) -> *const Decoder {
    let isolate = Isolate::new(port);
    let decoder = Decoder::new(move |code| {
        let message = serde_json::json!({ "text": code.text, "bytes": code.bytes });
        isolate.post(message.to_string());
    });
    decoder.map_or(std::ptr::null(), ffi::into_raw)
}

/// Another handle to the same decoder, for a camera backend to own.
///
/// # Safety
/// `decoder` must be null or a live handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_qr_decoder_retain(decoder: *const Decoder) -> *const Decoder {
    unsafe { ffi::retain(decoder) }
}

/// # Safety
/// `decoder` must be null or a live handle, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_qr_decoder_release(decoder: *const Decoder) {
    unsafe { ffi::release(decoder) }
}

/// Copies a grayscale plane in for decoding unless the decoder is still
/// busy with the last one, and returns whether it did. Never waits.
///
/// # Safety
/// `decoder` must be a live handle and `data` valid for reading `len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn meteor_qr_decoder_offer(
    decoder: *const Decoder,
    data: *const u8,
    len: usize,
    width: u32,
    height: u32,
    stride: usize,
) -> bool {
    unsafe { ffi::offer(decoder, data, len, width, height, stride) }
}
