//! Another store changes what backup the file is at right before a write that
//! names the replaced one begins its transaction: the write has to compare
//! with the version that is in the file by then.

use crate::{OlmStore, pause};
use matrix_sdk_crypto::{
    Account,
    olm::InboundGroupSession,
    store::{CryptoStore, types::Changes},
};
use ruma::{RoomId, device_id, room_id, user_id};
use std::{error::Error, future::Future};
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

fn backup(version: &str) -> Changes {
    Changes {
        backup_version: Some(version.to_owned()),
        ..Changes::default()
    }
}

/// Two stores on one file that uses the first backup, each written without a
/// lease: they stand in for two processes, not for the lease between them.
async fn stores() -> Result<(TempDir, OlmStore, OlmStore), Box<dyn Error>> {
    let dir = tempdir()?;
    let store = OlmStore::open_alone(dir.path()).await?;
    let other = OlmStore::open_alone(dir.path()).await?;
    store.save_changes(backup("1")).await?;
    Ok((dir, store, other))
}

/// Runs `write` up to its transaction, and `meanwhile` before it goes on.
async fn with_the_file_changed_before_the_transaction<E: Error + 'static, F: Error + 'static>(
    write: impl Future<Output = Result<(), E>>,
    meanwhile: impl Future<Output = Result<(), F>>,
) -> TestResult {
    let before_transaction = pause::arm();
    let (written, changed) = tokio::join!(write, async {
        before_transaction.until_arrived().await;
        let changed = meanwhile.await;
        before_transaction.release();
        changed
    });
    changed?;
    Ok(written?)
}

async fn waiting_for_the_second_backup(store: &OlmStore) -> Result<usize, Box<dyn Error>> {
    Ok(store
        .inbound_group_sessions_for_backup("2", 10)
        .await?
        .len())
}

#[tokio::test]
async fn a_key_of_a_backup_replaced_right_before_it_is_written_waits_for_the_next() -> TestResult {
    let (_dir, store, other) = stores().await?;
    let room_key = room_key().await;
    room_key.mark_as_backed_up();

    let saving = store.save_inbound_group_sessions(vec![room_key], Some("1"));
    with_the_file_changed_before_the_transaction(saving, other.save_changes(backup("2"))).await?;

    assert_eq!(waiting_for_the_second_backup(&store).await?, 1);
    Ok(())
}

#[tokio::test]
async fn an_upload_to_a_backup_replaced_right_before_it_is_marked_leaves_the_key_waiting()
-> TestResult {
    let (_dir, store, other) = stores().await?;
    let room_key = room_key().await;
    let session_id = room_key.session_id().to_owned();
    store
        .save_inbound_group_sessions(vec![room_key], None)
        .await?;

    let uploaded = [(room(), session_id.as_str())];
    let marking = store.mark_inbound_group_sessions_as_backed_up("1", &uploaded);
    with_the_file_changed_before_the_transaction(marking, other.save_changes(backup("2"))).await?;

    assert_eq!(waiting_for_the_second_backup(&store).await?, 1);
    Ok(())
}

/// Giving a backup up clears the marks before the next version is saved, and a
/// key of the old one may be written in between.
#[tokio::test]
async fn a_key_of_a_backup_given_up_right_before_it_is_written_waits_for_the_next() -> TestResult {
    let (_dir, store, other) = stores().await?;
    let room_key = room_key().await;
    room_key.mark_as_backed_up();

    let saving = store.save_inbound_group_sessions(vec![room_key], Some("1"));
    with_the_file_changed_before_the_transaction(saving, other.reset_backup_state()).await?;
    other.save_changes(backup("2")).await?;

    assert_eq!(waiting_for_the_second_backup(&store).await?, 1);
    Ok(())
}
