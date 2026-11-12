//! A room key counts as backed up for the backup the store uses, and for no
//! other: what a replaced backup holds is still to be uploaded.

use matrix_sdk_crypto::{
    Account,
    olm::InboundGroupSession,
    store::{CryptoStore, types::Changes},
};
use meteor_crypto_store::OlmStore;
use ruma::{RoomId, device_id, room_id, user_id};
use std::error::Error;
use tempfile::{TempDir, tempdir};

type TestResult = Result<(), Box<dyn Error>>;

fn room() -> &'static RoomId {
    room_id!("!room:example.org")
}

async fn room_key() -> InboundGroupSession {
    let account = Account::with_device_id(user_id!("@alice:example.org"), device_id!("DEVICE"));
    let (_, room_key) = account
        .create_group_session_pair_with_defaults(room())
        .await;
    room_key
}

async fn uses_backup(store: &OlmStore, version: &str) -> TestResult {
    let changes = Changes {
        backup_version: Some(version.to_owned()),
        ..Changes::default()
    };
    Ok(store.save_changes(changes).await?)
}

async fn store_using_backup(version: &str) -> Result<(TempDir, OlmStore), Box<dyn Error>> {
    let dir = tempdir()?;
    let store = OlmStore::open(dir.path(), "main").await?;
    uses_backup(&store, version).await?;
    Ok((dir, store))
}

async fn taken_from_backup(store: &OlmStore, version: &str) -> TestResult {
    let room_key = room_key().await;
    room_key.mark_as_backed_up();
    Ok(store
        .save_inbound_group_sessions(vec![room_key], Some(version))
        .await?)
}

/// The copy of the only room key that whoever decrypts with it holds, and
/// saves whole after noting what it learnt of the sender.
async fn copy_read_for_decrypting(store: &OlmStore) -> Result<InboundGroupSession, Box<dyn Error>> {
    let mut room_keys = store.get_inbound_group_sessions().await?;
    assert_eq!(room_keys.len(), 1);
    Ok(room_keys.remove(0))
}

async fn saved_after_decrypting(store: &OlmStore, room_key: InboundGroupSession) -> TestResult {
    let changes = Changes {
        inbound_group_sessions: vec![room_key],
        ..Changes::default()
    };
    Ok(store.save_changes(changes).await?)
}

async fn waiting_for_upload(store: &OlmStore, version: &str) -> Result<usize, Box<dyn Error>> {
    let waiting = store.inbound_group_sessions_for_backup(version, 10).await?;
    let counts = store.inbound_group_session_counts(Some(version)).await?;
    assert_eq!(counts.total - counts.backed_up, waiting.len());
    for room_key in &waiting {
        let stored = store
            .get_inbound_group_session(room(), room_key.session_id())
            .await?;
        assert!(stored.is_some_and(|stored| !stored.backed_up()));
    }
    Ok(waiting.len())
}

#[tokio::test]
async fn a_key_taken_from_the_backup_in_use_is_not_uploaded_again() -> TestResult {
    let (_dir, store) = store_using_backup("2").await?;

    taken_from_backup(&store, "2").await?;

    assert_eq!(waiting_for_upload(&store, "2").await?, 0);
    Ok(())
}

#[tokio::test]
async fn a_key_taken_from_a_replaced_backup_waits_for_the_one_in_use() -> TestResult {
    let (_dir, store) = store_using_backup("2").await?;

    taken_from_backup(&store, "1").await?;

    assert_eq!(waiting_for_upload(&store, "2").await?, 1);
    Ok(())
}

#[tokio::test]
async fn an_upload_to_a_replaced_backup_leaves_its_keys_waiting() -> TestResult {
    let (_dir, store) = store_using_backup("2").await?;
    let room_key = room_key().await;
    let session_id = room_key.session_id().to_owned();
    store
        .save_inbound_group_sessions(vec![room_key], None)
        .await?;

    store
        .mark_inbound_group_sessions_as_backed_up("1", &[(room(), &session_id)])
        .await?;
    assert_eq!(waiting_for_upload(&store, "2").await?, 1);

    store
        .mark_inbound_group_sessions_as_backed_up("2", &[(room(), &session_id)])
        .await?;
    assert_eq!(waiting_for_upload(&store, "2").await?, 0);
    Ok(())
}

#[tokio::test]
async fn moving_on_to_another_backup_leaves_every_key_waiting() -> TestResult {
    let (_dir, store) = store_using_backup("1").await?;
    taken_from_backup(&store, "1").await?;

    uses_backup(&store, "1").await?;
    assert_eq!(waiting_for_upload(&store, "1").await?, 0);

    uses_backup(&store, "2").await?;
    assert_eq!(waiting_for_upload(&store, "2").await?, 1);
    Ok(())
}

#[tokio::test]
async fn a_copy_read_under_a_replaced_backup_and_saved_later_still_waits_for_the_one_in_use()
-> TestResult {
    let (_dir, store) = store_using_backup("1").await?;
    taken_from_backup(&store, "1").await?;
    let read_under_the_first = copy_read_for_decrypting(&store).await?;
    assert!(read_under_the_first.backed_up());

    uses_backup(&store, "2").await?;
    saved_after_decrypting(&store, read_under_the_first).await?;

    assert_eq!(waiting_for_upload(&store, "2").await?, 1);
    Ok(())
}

#[tokio::test]
async fn a_copy_saved_under_the_backup_it_was_read_under_is_not_uploaded_again() -> TestResult {
    let (_dir, store) = store_using_backup("1").await?;
    taken_from_backup(&store, "1").await?;

    let read = copy_read_for_decrypting(&store).await?;
    saved_after_decrypting(&store, read).await?;

    assert_eq!(waiting_for_upload(&store, "1").await?, 0);
    Ok(())
}

#[tokio::test]
async fn a_copy_that_learnt_more_of_an_uploaded_key_is_uploaded_again() -> TestResult {
    let (_dir, store) = store_using_backup("1").await?;
    taken_from_backup(&store, "1").await?;

    let more_complete = copy_read_for_decrypting(&store).await?;
    more_complete.reset_backup_state();
    saved_after_decrypting(&store, more_complete).await?;

    assert_eq!(waiting_for_upload(&store, "1").await?, 1);
    Ok(())
}
