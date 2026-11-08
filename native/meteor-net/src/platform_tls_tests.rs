use super::{ChainTrust, PlatformVerifier, trust_answer};
use rustls::{
    CertificateError, Error as TlsError,
    client::danger::ServerCertVerifier,
    pki_types::{CertificateDer, ServerName, UnixTime, pem::PemObject},
};
use std::sync::Mutex;

/// A server certificate for `localhost` and the intermediate CA that signed it.
const INTERMEDIATE: &str = r"-----BEGIN CERTIFICATE-----
MIIBqDCCAU6gAwIBAgIUJEv+SURbfg+4ZyDDE60yZVFq38UwCgYIKoZIzj0EAwIw
GzEZMBcGA1UEAwwQbWV0ZW9yLXRlc3Qtcm9vdDAgFw0yNjExMDgxNDUwMDVaGA8y
MTI2MTAxNTE0NTAwNVowIzEhMB8GA1UEAwwYbWV0ZW9yLXRlc3QtaW50ZXJtZWRp
YXRlMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE70u43hN5RcNeicZaBQu0yEWr
7fg48uz/6JwIqFo2m+w742uPihJ98XRgHWv3tAFWIJG9aMu0zcUlokg6OmqT+aNm
MGQwEgYDVR0TAQH/BAgwBgEB/wIBADAOBgNVHQ8BAf8EBAMCAQYwHQYDVR0OBBYE
FLdGhIwWkb32sRoj4yAQrVXkMyXYMB8GA1UdIwQYMBaAFOyyZzqAsWLK8vF4+rU2
eazefI2nMAoGCCqGSM49BAMCA0gAMEUCIE63waaw5UEnNBFGT/i2pcjF4cA5WL9X
eeIPUcEaKoHgAiEA+6N83tDt5HuquZzWTrX/vB8IKRF0A1ig4qQmCf7Yo8M=
-----END CERTIFICATE-----";
const LEAF: &str = r"-----BEGIN CERTIFICATE-----
MIIByDCCAW6gAwIBAgIUK2AzLVbv57tJv6fowriIdRkDIG0wCgYIKoZIzj0EAwIw
IzEhMB8GA1UEAwwYbWV0ZW9yLXRlc3QtaW50ZXJtZWRpYXRlMCAXDTI2MTEwODE0
NTAwNVoYDzIxMjYxMDE1MTQ1MDA1WjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTAT
BgcqhkjOPQIBBggqhkjOPQMBBwNCAAS3IE+B7IbklsllSY/VPe1bs91Nzmk1pzsA
6b8JTHcphzrug7NFFMtqlkeJ5nw7j8SuyffG5DI3ZgFB1RTVnaHpo4GMMIGJMAwG
A1UdEwEB/wQCMAAwDgYDVR0PAQH/BAQDAgeAMBMGA1UdJQQMMAoGCCsGAQUFBwMB
MBQGA1UdEQQNMAuCCWxvY2FsaG9zdDAdBgNVHQ4EFgQUxnZSaqkB/cQLSEYOI9Zj
ajvsx0cwHwYDVR0jBBgwFoAUt0aEjBaRvfaxGiPjIBCtVeQzJdgwCgYIKoZIzj0E
AwIDSAAwRQIhAJbEJ2COCW4BmIrf8t5gfV6uiycrxkMsUyP2Hk+VeKTCAiAKTmJr
M2di9zK/1w+Np1LRvo6y5FPXV6Nb65y9I7VLQQ==
-----END CERTIFICATE-----";

/// Answers like the platform would, and remembers what it was asked.
struct FakeTrust {
    answer: Result<(), TlsError>,
    asked: Mutex<Vec<(String, Vec<u8>)>>,
}

impl ChainTrust for FakeTrust {
    fn check(&self, host: &str, chain: &[u8]) -> Result<(), TlsError> {
        if let Ok(mut asked) = self.asked.lock() {
            asked.push((host.to_owned(), chain.to_vec()));
        }
        self.answer.clone()
    }
}

fn verifier(answer: Result<(), TlsError>) -> PlatformVerifier<FakeTrust> {
    PlatformVerifier {
        trust: FakeTrust {
            answer,
            asked: Mutex::new(Vec::new()),
        },
        algorithms: rustls::crypto::aws_lc_rs::default_provider().signature_verification_algorithms,
    }
}

fn certificate(pem: &str) -> CertificateDer<'static> {
    match CertificateDer::from_pem_slice(pem.as_bytes()) {
        Ok(certificate) => certificate,
        Err(error) => panic!("{error}"),
    }
}

fn verified(verifier: &impl ServerCertVerifier, name: &str) -> Result<(), TlsError> {
    let name = match ServerName::try_from(name.to_owned()) {
        Ok(name) => name,
        Err(error) => panic!("{error}"),
    };
    verifier
        .verify_server_cert(
            &certificate(LEAF),
            &[certificate(INTERMEDIATE)],
            &name,
            &[],
            UnixTime::now(),
        )
        .map(|_| ())
}

#[test]
fn a_chain_the_platform_trusts_is_verified_for_its_name() {
    let verifier = verifier(Ok(()));

    let result = verified(&verifier, "localhost");

    assert!(result.is_ok(), "{result:?}");
}

#[test]
fn the_platform_is_asked_about_the_whole_chain_leaf_first() {
    let verifier = verifier(Ok(()));

    let _ = verified(&verifier, "localhost.");

    let mut expected = certificate(LEAF).to_vec();
    expected.extend_from_slice(&certificate(INTERMEDIATE));
    let asked = verifier.trust.asked.lock().map(|asked| asked.clone());
    assert_eq!(asked.ok(), Some(vec![("localhost".to_owned(), expected)]));
}

#[test]
fn a_trusted_chain_is_refused_for_a_name_it_is_not_for() {
    let verifier = verifier(Ok(()));

    let result = verified(&verifier, "example.org");

    assert!(
        matches!(
            result,
            Err(TlsError::InvalidCertificate(
                CertificateError::NotValidForName | CertificateError::NotValidForNameContext { .. }
            ))
        ),
        "{result:?}"
    );
}

#[test]
fn the_platforms_refusal_stands() {
    let refusal = TlsError::InvalidCertificate(CertificateError::UnknownIssuer);
    let verifier = verifier(Err(refusal.clone()));

    let result = verified(&verifier, "localhost");

    assert_eq!(result, Err(refusal));
}

#[test]
fn the_platforms_answers_are_refusals_of_their_kind() {
    let refusal = |error| Err(TlsError::InvalidCertificate(error));

    assert_eq!(trust_answer(0), Ok(()));
    assert_eq!(trust_answer(1), refusal(CertificateError::UnknownIssuer));
    assert_eq!(trust_answer(2), refusal(CertificateError::Expired));
    assert_eq!(trust_answer(3), refusal(CertificateError::NotValidYet));
    assert_eq!(trust_answer(4), refusal(CertificateError::BadEncoding));
    assert!(matches!(trust_answer(5), Err(TlsError::General(_))));
}
