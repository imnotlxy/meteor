//! Key backup across two verified devices of one account: Meteor's real hub
//! functions and a plain SDK client that owns the backup. They need a real
//! homeserver, see `live_tests` for how to run them.

use std::time::Duration;

use matrix_sdk::encryption::recovery::RecoveryState;
use matrix_sdk::ruma::{
    UserId,
    events::secret::request::{RequestAction, SecretName, ToDeviceSecretRequestEvent},
};
use tokio::sync::watch;

use super::super::key_backup::{
    check_is_due_for_tests, fail_check_for_tests, unsent_backup_key_requests_for_tests,
};
use super::{
    current_verification_status, enable_backup,
    live_tests::{
        ELEMENT_X, Peer, meteor_client, meteor_completes, self_verification_setup, within,
    },
    recover_with_key, refreshed_verification_status, start_sas_verification,
};
use crate::client::session::{
    lifecycle::{stop_session_for_tests, try_restore_session},
    sync::announce_sync_recovery_for_tests,
};
use crate::dto::KeyBackupStateData;

const PEER: &str = "AAAAPEER";
const METEOR: &str = "MMMMMETEOR";

/// Counts the requests for the backup key that the peer has processed.
fn watch_backup_key_requests(peer: &Peer) -> watch::Receiver<usize> {
    let (requests, seen) = watch::channel(0);
    peer.client
        .add_event_handler(move |event: ToDeviceSecretRequestEvent| {
            let requests = requests.clone();
            async move {
                if matches!(
                    event.content.action,
                    RequestAction::Request(request) if request.name == SecretName::RecoveryKey
                ) {
                    requests.send_modify(|count| *count += 1);
                }
            }
        });
    seen
}

async fn wait_for_backup_key_requests(requests: &mut watch::Receiver<usize>, count: usize) {
    let reached = within(
        &format!("the peer to process {count} backup key requests"),
        requests.wait_for(|seen| *seen >= count),
    )
    .await;
    if reached.is_err() {
        panic!("the peer stopped counting requests");
    }
}

/// Leaves Meteor verified with the one request the SDK makes when a
/// verification ends already answered with nothing, so that a backup created
/// afterwards cannot be shared by that request.
async fn verify_before_any_backup(peer: &Peer, user_id: &UserId) -> watch::Receiver<usize> {
    let mut requests = watch_backup_key_requests(peer);
    verify_meteor_with(peer, user_id).await;
    wait_for_backup_key_requests(&mut requests, 1).await;
    requests
}

async fn verify_meteor_with(peer: &Peer, user_id: &UserId) {
    let flow_id = match start_sas_verification(PEER.to_owned()).await {
        Ok(flow_id) => flow_id,
        Err(error) => panic!("starting failed: {}", error.message),
    };
    meteor_completes(peer, user_id, &flow_id).await;
}

/// Sets up the backup and its recovery key on the peer.
async fn peer_enables_backup(peer: &Peer) -> String {
    match peer.client.encryption().recovery().enable().await {
        Ok(recovery_key) => recovery_key,
        Err(error) => panic!("the peer could not enable backup: {error:?}"),
    }
}

/// The status snapshot is a plain read, so polling it is safe.
async fn wait_for_key_backup(expected: KeyBackupStateData) {
    within(&format!("the key backup to be {expected:?}"), async {
        while current_verification_status().await.key_backup_state != expected {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
}

async fn wait_for_recovery_state(expected: RecoveryState) {
    let client = meteor_client().await;
    within(&format!("the recovery state to be {expected:?}"), async {
        while client.encryption().recovery().state() != expected {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
}

/// Refreshing must not add a request, which only shows once the one before it
/// has left: the store holds just one unsent request per secret.
async fn wait_for_no_unsent_backup_key_request() {
    within("the backup key request to go out", async {
        while unsent_backup_key_requests_for_tests().await > 0 {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
}

async fn assert_meteor_uploads_to_backup() {
    let client = meteor_client().await;
    assert!(client.encryption().backups().are_enabled().await);
    wait_for_key_backup(KeyBackupStateData::Active).await;
}

/// Leaves Meteor without the key and without a reason to ask for it: a backup
/// made next to an existing secret store does not change the recovery state.
/// The attempt to ask then fails, as a full disk or a locked store would.
async fn fail_to_ask_for_a_backup_made_quietly(
    peer: &Peer,
    user_id: &UserId,
) -> watch::Receiver<usize> {
    let requests = verify_before_any_backup(peer, user_id).await;
    if let Err(error) = peer
        .client
        .encryption()
        .secret_storage()
        .create_secret_store()
        .await
    {
        panic!("the peer could not create secret storage: {error:?}");
    }
    wait_for_recovery_state(RecoveryState::Incomplete).await;
    if let Err(error) = peer.client.encryption().backups().create().await {
        panic!("the peer could not create a backup: {error:?}");
    }

    let client = meteor_client().await;
    fail_check_for_tests(&client).await;
    assert!(check_is_due_for_tests().await);
    assert_eq!(*requests.borrow(), 1);
    requests
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn verifying_after_the_backup_exists_shares_its_key() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    peer_enables_backup(&peer).await;
    assert_eq!(
        refreshed_verification_status().await.key_backup_state,
        KeyBackupStateData::MissingKey
    );

    verify_meteor_with(&peer, &user_id).await;

    wait_for_key_backup(KeyBackupStateData::Active).await;
    assert_meteor_uploads_to_backup().await;
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_backup_created_after_verifying_reaches_the_verified_device() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    let requests = verify_before_any_backup(&peer, &user_id).await;
    assert_eq!(
        refreshed_verification_status().await.key_backup_state,
        KeyBackupStateData::NotSetUp
    );

    peer_enables_backup(&peer).await;

    wait_for_key_backup(KeyBackupStateData::Active).await;
    assert_meteor_uploads_to_backup().await;
    assert_eq!(
        *requests.borrow(),
        2,
        "the SDK's request and one of Meteor's"
    );
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_device_left_without_the_key_asks_again_when_it_restarts() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    verify_before_any_backup(&peer, &user_id).await;
    if let Err(error) = peer
        .client
        .encryption()
        .secret_storage()
        .create_secret_store()
        .await
    {
        panic!("the peer could not create secret storage: {error:?}");
    }
    wait_for_recovery_state(RecoveryState::Incomplete).await;
    stop_session_for_tests().await;

    // Meteor restarts in the state it left, so no state change can ask for it.
    if let Err(error) = peer.client.encryption().backups().create().await {
        panic!("the peer could not create a backup: {error:?}");
    }
    try_restore_session().await;

    wait_for_key_backup(KeyBackupStateData::Active).await;
    assert_meteor_uploads_to_backup().await;
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_failed_request_is_made_again_when_sync_recovers() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    let mut requests = fail_to_ask_for_a_backup_made_quietly(&peer, &user_id).await;

    announce_sync_recovery_for_tests();

    wait_for_backup_key_requests(&mut requests, 2).await;
    wait_for_key_backup(KeyBackupStateData::Active).await;
    assert!(!check_is_due_for_tests().await);
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_failed_request_is_made_again_when_the_user_refreshes() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    let mut requests = fail_to_ask_for_a_backup_made_quietly(&peer, &user_id).await;

    refreshed_verification_status().await;

    wait_for_backup_key_requests(&mut requests, 2).await;
    wait_for_key_backup(KeyBackupStateData::Active).await;
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn the_key_arrives_once_an_offline_device_comes_back() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    let requests = verify_before_any_backup(&peer, &user_id).await;
    peer.stop_syncing();

    peer_enables_backup(&peer).await;
    wait_for_key_backup(KeyBackupStateData::MissingKey).await;
    wait_for_no_unsent_backup_key_request().await;
    refreshed_verification_status().await;
    refreshed_verification_status().await;

    peer.start_syncing();
    wait_for_key_backup(KeyBackupStateData::Active).await;
    assert_eq!(
        *requests.borrow(),
        2,
        "refreshing asks nobody once the request went out"
    );
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn the_recovery_key_opens_the_backup_while_no_device_answers() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    verify_before_any_backup(&peer, &user_id).await;
    peer.stop_syncing();
    let recovery_key = peer_enables_backup(&peer).await;
    wait_for_key_backup(KeyBackupStateData::MissingKey).await;

    if let Err(error) = recover_with_key(recovery_key).await {
        panic!("recovering failed: {}", error.message);
    }

    assert_meteor_uploads_to_backup().await;
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn enabling_backup_never_replaces_the_backup_of_another_device() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    verify_before_any_backup(&peer, &user_id).await;
    peer.stop_syncing();
    peer_enables_backup(&peer).await;
    wait_for_key_backup(KeyBackupStateData::MissingKey).await;

    assert!(enable_backup().await.is_err());

    assert!(peer.client.encryption().backups().are_enabled().await);
    assert_eq!(
        refreshed_verification_status().await.key_backup_state,
        KeyBackupStateData::MissingKey
    );
}
