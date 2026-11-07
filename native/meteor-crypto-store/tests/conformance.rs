//! What the crypto library asks of every store it runs on.

// The macro tests features of the crypto crate that are not features here.
#![allow(clippy::unwrap_used, clippy::expect_used, unexpected_cfgs)]

use matrix_sdk_crypto::{cryptostore_integration_tests, cryptostore_integration_tests_time};
use meteor_crypto_store::OlmStore;
use std::path::Path;

/// Under the build's folder rather than a temporary one: the tests reopen a
/// store by name, so its folder has to outlive the store that made it.
async fn get_store(name: &str, _passphrase: Option<&str>, clear_data: bool) -> OlmStore {
    let dir = Path::new(env!("CARGO_TARGET_TMPDIR"))
        .join("conformance")
        .join(name);
    if clear_data {
        let _ = tokio::fs::remove_dir_all(&dir).await;
    }
    OlmStore::open(dir, "test")
        .await
        .expect("opening the store")
}

cryptostore_integration_tests!();
cryptostore_integration_tests_time!();
