//! Entry points the Android app calls over JNI, outside the Dart surface.

use jni::{
    EnvUnowned,
    errors::{LogErrorAndDefault, ThrowRuntimeExAndDefault},
    objects::{JByteBuffer, JObject},
    sys::{jboolean, jint, jlong},
};
use meteor_qr::Decoder;

/// `MeteorApplication.initPlatformTls`, run once per process before Dart
/// starts, so every TLS connection, including those of a push woken in the
/// background, is trusted by Android's rules. A failure is thrown as a Java
/// exception; until it succeeds, no certificate is trusted.
#[unsafe(no_mangle)]
pub extern "system" fn Java_cc_lxy_meteor_MeteorApplication_initPlatformTls<'caller>(
    mut env: EnvUnowned<'caller>,
    _application: JObject<'caller>,
) {
    env.with_env(meteor_net::platform_tls::init)
        .resolve::<ThrowRuntimeExAndDefault>()
}

/// `QrFrames.offer` of the `meteor_media` plugin: a camera's analysis thread
/// offering the luma plane it holds, read where the camera wrote it. The
/// decoder copies it only when it is free to read it, and this never waits.
/// `offset` is where the visible part of the plane starts in `plane`, which
/// has to be a direct buffer.
///
/// # Safety
/// `decoder` must be a live handle from `meteor_qr_decoder_retain`.
#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_cc_lxy_meteor_media_QrFrames_offer<'caller>(
    mut env: EnvUnowned<'caller>,
    _frames: JObject<'caller>,
    decoder: jlong,
    plane: JByteBuffer<'caller>,
    offset: jint,
    width: jint,
    height: jint,
    stride: jint,
) -> jboolean {
    env.with_env(|env| -> Result<bool, jni::errors::Error> {
        let start = env.get_direct_buffer_address(&plane)?;
        let capacity = env.get_direct_buffer_capacity(&plane)?;
        let (Ok(offset), Ok(width), Ok(height), Ok(stride)) = (
            usize::try_from(offset),
            u32::try_from(width),
            u32::try_from(height),
            usize::try_from(stride),
        ) else {
            return Ok(false);
        };
        let Some(len) = capacity.checked_sub(offset) else {
            return Ok(false);
        };
        Ok(unsafe {
            meteor_qr::ffi::offer(
                decoder as *const Decoder,
                start.add(offset),
                len,
                width,
                height,
                stride,
            )
        })
    })
    .resolve::<LogErrorAndDefault>()
}

/// `QrFrames.release`: gives up the handle a camera was opened with.
///
/// # Safety
/// `decoder` must be a live handle, released once, that no thread offers
/// frames to any more.
#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_cc_lxy_meteor_media_QrFrames_release<'caller>(
    _env: EnvUnowned<'caller>,
    _frames: JObject<'caller>,
    decoder: jlong,
) {
    unsafe { meteor_qr::ffi::release(decoder as *const Decoder) }
}
