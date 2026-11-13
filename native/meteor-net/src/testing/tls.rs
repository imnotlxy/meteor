//! HTTPS for the scripted servers: a TLS front that hands each connection on
//! to one of them, with a certificate from a CA that only this crate's own
//! tests trust (see `with_platform_tls`).

use rustls::{
    ServerConfig,
    pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject},
};
use std::sync::{Arc, OnceLock};
use tokio::net::{TcpListener, TcpStream};
use tokio_rustls::TlsAcceptor;

/// Valid until 2126, for nothing but these tests: the key is in the open.
#[cfg(test)]
const TEST_ROOT: &str = r"-----BEGIN CERTIFICATE-----
MIIBmTCCAT+gAwIBAgIUQfohu3v3piu4xY1KoWM0pVoPUScwCgYIKoZIzj0EAwIw
GTEXMBUGA1UEAwwOTWV0ZW9yIHRlc3QgQ0EwIBcNMjYxMTEzMDEzNzI3WhgPMjEy
NjEwMjAwMTM3MjdaMBkxFzAVBgNVBAMMDk1ldGVvciB0ZXN0IENBMFkwEwYHKoZI
zj0CAQYIKoZIzj0DAQcDQgAEx9tjCK/Q387Vd/k/Bc9il4oNlXPOIWDauxh8DpVl
zAWNyclp4V9xPza1hwd8VQD3DUozYbUPIAZDnjGIVNiZi6NjMGEwHQYDVR0OBBYE
FDJP1TUWHcCJE2eGtbRMo+sVGWfSMB8GA1UdIwQYMBaAFDJP1TUWHcCJE2eGtbRM
o+sVGWfSMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgIEMAoGCCqGSM49
BAMCA0gAMEUCIQCCPfN874ajI8uD23Jl/Fc188RLm9Bq8wAxdBRoZD/bTAIgdnLp
FlV2y9uzpbWWZ1v+zPdyRvjq6IC54kw+z9X1U2M=
-----END CERTIFICATE-----";
const TEST_SERVER_CERTIFICATE: &str = r"-----BEGIN CERTIFICATE-----
MIIBxDCCAWqgAwIBAgIUMQXW5TEJyy/yiAvDagQ+X7XQiTcwCgYIKoZIzj0EAwIw
GTEXMBUGA1UEAwwOTWV0ZW9yIHRlc3QgQ0EwIBcNMjYxMTEzMDEzNzI3WhgPMjEy
NjEwMjAwMTM3MjdaMBQxEjAQBgNVBAMMCWxvY2FsaG9zdDBZMBMGByqGSM49AgEG
CCqGSM49AwEHA0IABAwyjm3c5I19ubOykZ7nx2UlbtANC6uRwiGi5kNhe2QhckWX
BATfKLr6WyT/MZ8CtBSdk8pYne8E6hwz9JBi78CjgZIwgY8wGgYDVR0RBBMwEYIJ
bG9jYWxob3N0hwR/AAABMAwGA1UdEwEB/wQCMAAwDgYDVR0PAQH/BAQDAgeAMBMG
A1UdJQQMMAoGCCsGAQUFBwMBMB0GA1UdDgQWBBR/qEpNwypQbhPoQxBM/ePyW37I
dTAfBgNVHSMEGDAWgBQyT9U1Fh3AiRNnhrW0TKPrFRln0jAKBggqhkjOPQQDAgNI
ADBFAiEA4GCzIyiAjs39ZmT53d0JgQwzKtAOi9e1ssdVLAyLaloCIEt1JhIaQ9Yc
K5+/NhBNM2VlE3CyAZ/FubVjNqSUwoHn
-----END CERTIFICATE-----";
const TEST_SERVER_KEY: &str = r"-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgAA495HDaFKdz3pW5
g2AGCfj/M/Tq2SPPr0ApiYxyQPChRANCAAQMMo5t3OSNfbmzspGe58dlJW7QDQur
kcIhouZDYXtkIXJFlwQE3yi6+lsk/zGfArQUnZPKWJ3vBOocM/SQYu/A
-----END PRIVATE KEY-----";

/// The root certificate the clients of this crate's tests trust alone.
#[cfg(test)]
pub(crate) fn test_root() -> CertificateDer<'static> {
    match CertificateDer::from_pem_slice(TEST_ROOT.as_bytes()) {
        Ok(root) => root,
        Err(error) => panic!("the test root is broken: {error}"),
    }
}

fn server_config() -> Arc<ServerConfig> {
    static CONFIG: OnceLock<Arc<ServerConfig>> = OnceLock::new();
    CONFIG
        .get_or_init(|| {
            let certificate = CertificateDer::from_pem_slice(TEST_SERVER_CERTIFICATE.as_bytes());
            let key = PrivateKeyDer::from_pem_slice(TEST_SERVER_KEY.as_bytes());
            let (Ok(certificate), Ok(key)) = (certificate, key) else {
                panic!("the test server's certificate or key is broken");
            };
            let config = ServerConfig::builder_with_provider(Arc::new(
                rustls::crypto::aws_lc_rs::default_provider(),
            ))
            .with_safe_default_protocol_versions()
            .and_then(|config| {
                config
                    .with_no_client_auth()
                    .with_single_cert(vec![certificate], key)
            });
            match config {
                Ok(config) => Arc::new(config),
                Err(error) => panic!("{error}"),
            }
        })
        .clone()
}

/// An `https://` URL on `host` (`localhost` or `127.0.0.1`, which count as
/// two hosts) whose connections reach the server at `plain`, an `http://`
/// URL of a scripted server.
pub async fn https_front(plain: &str, host: &str) -> String {
    let backend = plain
        .strip_prefix("http://")
        .unwrap_or_else(|| panic!("{plain} is no plain HTTP server"))
        .to_owned();
    let listener = match TcpListener::bind("127.0.0.1:0").await {
        Ok(listener) => listener,
        Err(error) => panic!("binding the HTTPS front failed: {error}"),
    };
    let port = match listener.local_addr() {
        Ok(address) => address.port(),
        Err(error) => panic!("the HTTPS front has no address: {error}"),
    };
    let acceptor = TlsAcceptor::from(server_config());
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let acceptor = acceptor.clone();
            let backend = backend.clone();
            tokio::spawn(async move {
                let (Ok(mut secured), Ok(mut plain)) = (
                    acceptor.accept(stream).await,
                    TcpStream::connect(&backend).await,
                ) else {
                    return;
                };
                let _ = tokio::io::copy_bidirectional(&mut secured, &mut plain).await;
            });
        }
    });
    format!("https://{host}:{port}")
}
