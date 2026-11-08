//! Entry points the Android app calls over JNI, outside the Dart surface.

use jni::{EnvUnowned, errors::ThrowRuntimeExAndDefault, objects::JObject};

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
