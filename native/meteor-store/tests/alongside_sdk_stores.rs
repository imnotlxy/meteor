//! The account's new database and the SDK's crypto store live side by side in
//! one process for as long as the crypto store stays `SqliteCryptoStore`, and
//! the importer also opens the SDK's state store. All of them link the same
//! SQLite.

use matrix_sdk_base::{StateStore, store::StateStoreDataKey};
use matrix_sdk_crypto::store::CryptoStore;
use matrix_sdk_sqlite::{SqliteCryptoStore, SqliteStateStore};
use meteor_store::{Store, SyncConnection};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[tokio::test(flavor = "multi_thread")]
async fn each_library_opens_and_uses_its_own_database_in_one_process() -> TestResult {
    let directory = tempfile::tempdir()?;
    let data = directory.path().join("data");

    let state = SqliteStateStore::open(&data, None).await?;
    let crypto = SqliteCryptoStore::open(&data, None).await?;
    let store = Store::open(directory.path().join("native/meteor.sqlite3")).await?;

    crypto
        .set_custom_value("key", b"from the crypto store".to_vec())
        .await?;
    store
        .write_replayable(|tx| tx.set_sync_pos(SyncConnection::Rooms, "from meteor-store"))
        .await?;
    state
        .set_custom_value(b"key", b"from the state store".to_vec())
        .await?;

    let from_crypto = crypto.get_custom_value("key").await?;
    let from_state = state.get_custom_value(b"key").await?;
    let from_store = store.read(|tx| tx.sync_pos(SyncConnection::Rooms)).await?;
    let sync_token = state.get_kv_data(StateStoreDataKey::SyncToken).await?;

    assert_eq!(from_crypto.as_deref(), Some(&b"from the crypto store"[..]));
    assert_eq!(from_state.as_deref(), Some(&b"from the state store"[..]));
    assert_eq!(from_store.as_deref(), Some("from meteor-store"));
    assert!(sync_token.is_none());
    Ok(())
}
