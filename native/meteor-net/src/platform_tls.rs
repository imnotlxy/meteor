//! TLS on Android, trusted the way Android's own TLS trusts: rustls speaks the
//! protocol, and the platform's default trust manager decides on the chain, so
//! Meteor's network security config says which CAs count, user-installed ones
//! included, and nothing is fetched to check for revocation. The trust manager
//! is Java, reached over JNI through `PlatformTrust` in the app, which hands it
//! over once per process (`MeteorApplication`) before Dart loads anything.

use rustls::{
    CertificateError, DigitallySignedStruct, Error as TlsError, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto::{WebPkiSupportedAlgorithms, verify_tls12_signature, verify_tls13_signature},
    pki_types::{CertificateDer, ServerName, UnixTime},
    server::ParsedCertificate,
};
use std::fmt;

/// Whoever decides whether a chain is trusted for `host`. The chain is the
/// server's certificates in the order it sent them, DER, back to back.
pub(crate) trait ChainTrust: Send + Sync {
    fn check(&self, host: &str, chain: &[u8]) -> Result<(), TlsError>;
}

/// A server certificate verifier that leaves trust in the chain to
/// [`ChainTrust`] and checks the host name itself, as the platform's trust
/// manager does not.
pub(crate) struct PlatformVerifier<T> {
    pub(crate) trust: T,
    pub(crate) algorithms: WebPkiSupportedAlgorithms,
}

impl<T> fmt::Debug for PlatformVerifier<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PlatformVerifier").finish_non_exhaustive()
    }
}

impl<T: ChainTrust> ServerCertVerifier for PlatformVerifier<T> {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        let host = server_name.to_str();
        let host = host.strip_suffix('.').unwrap_or(&host);
        let chain: Vec<u8> = std::iter::once(end_entity)
            .chain(intermediates)
            .flat_map(|certificate| certificate.iter().copied())
            .collect();
        self.trust.check(host, &chain)?;
        rustls::client::verify_server_name(&ParsedCertificate::try_from(end_entity)?, server_name)?;
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls12_signature(message, cert, dss, &self.algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(message, cert, dss, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algorithms.supported_schemes()
    }
}

/// What `PlatformTrust.check` answers, as kept in step with its constants.
fn trust_answer(answer: i32) -> Result<(), TlsError> {
    let refusal = match answer {
        0 => return Ok(()),
        1 => CertificateError::UnknownIssuer,
        2 => CertificateError::Expired,
        3 => CertificateError::NotValidYet,
        4 => CertificateError::BadEncoding,
        other => {
            return Err(TlsError::General(format!(
                "unknown answer from the platform's trust manager: {other}"
            )));
        }
    };
    Err(TlsError::InvalidCertificate(refusal))
}

#[cfg(target_os = "android")]
pub use android::init;
#[cfg(target_os = "android")]
pub(crate) use android::with_platform_tls;

#[cfg(target_os = "android")]
mod android {
    use super::{ChainTrust, PlatformVerifier, trust_answer};
    use crate::NetError;
    use jni::{
        Env, JavaVM, jni_sig, jni_str,
        objects::{Global, JClass, JValue},
    };
    use rustls::{CertificateError, ClientConfig, Error as TlsError};
    use std::sync::{Arc, OnceLock};

    struct Platform {
        vm: JavaVM,
        trust: Global<JClass<'static>>,
    }

    static PLATFORM: OnceLock<Platform> = OnceLock::new();

    /// Remembers the JVM and the `PlatformTrust` class. Must run on a thread
    /// the app's class loader looks up classes for, i.e. in a native method
    /// of the app.
    pub fn init(env: &mut Env) -> Result<(), jni::errors::Error> {
        if PLATFORM.get().is_some() {
            return Ok(());
        }
        let class = env.find_class(jni_str!("cc/lxy/meteor/PlatformTrust"))?;
        let platform = Platform {
            vm: env.get_java_vm()?,
            trust: env.new_global_ref(class)?,
        };
        let _ = PLATFORM.set(platform);
        Ok(())
    }

    struct AndroidTrust;

    impl ChainTrust for AndroidTrust {
        fn check(&self, host: &str, chain: &[u8]) -> Result<(), TlsError> {
            // Before `init`, which the app runs first in every process, no
            // one is trusted rather than everyone.
            let Some(platform) = PLATFORM.get() else {
                return Err(TlsError::InvalidCertificate(
                    CertificateError::ApplicationVerificationFailure,
                ));
            };
            let answer = platform
                .vm
                .attach_current_thread(|env| -> Result<i32, jni::errors::Error> {
                    let host = env.new_string(host)?;
                    let chain = env.byte_array_from_slice(chain)?;
                    env.call_static_method(
                        &platform.trust,
                        jni_str!("check"),
                        jni_sig!((JString, byte[]) -> jint),
                        &[JValue::from(&host), JValue::from(&chain)],
                    )?
                    .i()
                })
                .map_err(|error| {
                    TlsError::General(format!("the platform's trust manager failed: {error}"))
                })?;
            trust_answer(answer)
        }
    }

    pub(crate) fn with_platform_tls(
        builder: reqwest::ClientBuilder,
    ) -> Result<reqwest::ClientBuilder, NetError> {
        let config = ClientConfig::builder();
        let verifier = PlatformVerifier {
            trust: AndroidTrust,
            algorithms: config.crypto_provider().signature_verification_algorithms,
        };
        let config = config
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(verifier))
            .with_no_client_auth();
        Ok(builder.tls_backend_preconfigured(config))
    }
}

#[cfg(test)]
#[path = "platform_tls_tests.rs"]
mod tests;
