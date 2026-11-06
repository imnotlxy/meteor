//! Key backup across two verified devices of one account: Meteor's real hub
//! functions and a plain SDK client that owns the backup. They need a real
//! homeserver, see `live_tests` for how to run them.
//!
//! A peer that calls `Backups::create` also pushes the key to Meteor, so the
//! tests of asking for the key let the peer make its backup by hand.

use std::time::Duration;

use matrix_sdk::encryption::{recovery::RecoveryState, secret_storage::SecretStore};
use matrix_sdk::ruma::{
    OwnedTransactionId, UserId,
    api::client::backup::create_backup_version,
    events::secret::{
        request::{RequestAction, SecretName, ToDeviceSecretRequestEvent},
        send::ToDeviceSecretSendEvent,
    },
    serde::Raw,
};
use matrix_sdk_crypto::store::types::BackupDecryptionKey;
use tokio::sync::watch;

use super::super::key_backup::{
    CHECKED_RECOVERY_STATE, check_is_due_for_tests, fail_check_for_tests,
    unsent_backup_key_requests_for_tests,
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

/// The ids of the requests for the backup key that the peer has processed.
type BackupKeyRequests = watch::Receiver<Vec<OwnedTransactionId>>;

fn watch_backup_key_requests(peer: &Peer) -> BackupKeyRequests {
    let (requests, seen) = watch::channel(Vec::new());
    peer.client
        .add_event_handler(move |event: ToDeviceSecretRequestEvent| {
            let requests = requests.clone();
            async move {
                if matches!(
                    event.content.action,
                    RequestAction::Request(request) if request.name == SecretName::RecoveryKey
                ) {
                    requests.send_modify(|ids| ids.push(event.content.request_id));
                }
            }
        });
    seen
}

async fn wait_for_backup_key_requests(requests: &mut BackupKeyRequests, count: usize) {
    let reached = within(
        &format!("the peer to process {count} backup key requests"),
        requests.wait_for(|seen| seen.len() >= count),
    )
    .await;
    if reached.is_err() {
        panic!("the peer stopped counting requests");
    }
}

/// The ids of the requests that Meteor got a secret for.
async fn watch_answers() -> watch::Receiver<Vec<OwnedTransactionId>> {
    let (answers, seen) = watch::channel(Vec::new());
    meteor_client()
        .await
        .add_event_handler(move |event: ToDeviceSecretSendEvent| {
            let answers = answers.clone();
            async move {
                answers.send_modify(|ids| ids.push(event.content.request_id));
            }
        });
    seen
}

/// How many requests the peer has seen, which stays put while it is offline.
/// The tests compare to this as the SDK may ask more than once around the end
/// of a verification, with the backup not there yet.
fn asked_so_far(requests: &BackupKeyRequests) -> usize {
    requests.borrow().len()
}

/// Checks that the peer answered the request following the `asked` it had seen
/// and that the backup opened.
async fn assert_answer_opens_the_backup(
    requests: &mut BackupKeyRequests,
    asked: usize,
    answers: &mut watch::Receiver<Vec<OwnedTransactionId>>,
) {
    wait_for_backup_key_requests(requests, asked + 1).await;
    let request_id = requests.borrow()[asked].clone();
    if within(
        "the peer to answer the request",
        answers.wait_for(|ids| ids.contains(&request_id)),
    )
    .await
    .is_err()
    {
        panic!("Meteor stopped counting answers");
    }
    wait_for_key_backup(KeyBackupStateData::Active).await;
    assert_meteor_uploads_to_backup().await;
}

/// Leaves Meteor verified with the one request the SDK makes when a
/// verification ends already answered with nothing, so that a backup created
/// afterwards cannot be shared by that request.
async fn verify_before_any_backup(peer: &Peer, user_id: &UserId) -> BackupKeyRequests {
    let mut requests = watch_backup_key_requests(peer);
    verify_meteor_with(peer, user_id).await;
    wait_for_backup_key_requests(&mut requests, 1).await;
    wait_for_verification_to_settle().await;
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

async fn peer_creates_secret_store(peer: &Peer) -> SecretStore {
    match peer
        .client
        .encryption()
        .secret_storage()
        .create_secret_store()
        .await
    {
        Ok(store) => store,
        Err(error) => panic!("the peer could not create secret storage: {error:?}"),
    }
}

/// Adds a backup to the server without going through `Backups::create`.
async fn peer_adds_backup_silently(peer: &Peer) -> BackupDecryptionKey {
    let key = BackupDecryptionKey::new();
    let algorithm = match Raw::new(&key.to_backup_info()) {
        Ok(algorithm) => algorithm.cast_unchecked(),
        Err(error) => panic!("serializing the backup failed: {error}"),
    };
    let added = peer
        .client
        .send(create_backup_version::v3::Request::new(algorithm))
        .await;
    if let Err(error) = added {
        panic!("the peer could not add a backup: {error}");
    }
    key
}

/// Lets the peer hold the key, which is what it answers requests from.
async fn peer_takes_backup_key(store: &SecretStore, key: &BackupDecryptionKey) {
    if let Err(error) = store
        .put_secret(SecretName::RecoveryKey, &key.to_base64())
        .await
    {
        panic!("the peer could not store the key: {error:?}");
    }
    if let Err(error) = store.import_secrets().await {
        panic!("the peer could not take the key: {error:?}");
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

/// Waits for what verifying sets off to arrive. A check that finds the device
/// unverified asks nobody. And creating a backup while a shared secret is being
/// imported deadlocks the SDK: the first takes the private identity and then the
/// store cache, the second the other way round. The master key is left out, as
/// it does not always arrive.
async fn wait_for_verification_to_settle() {
    let client = meteor_client().await;
    within("the verification to settle", async {
        loop {
            let has_keys = client
                .encryption()
                .cross_signing_status()
                .await
                .is_some_and(|status| status.has_self_signing && status.has_user_signing);
            let own_device = client.encryption().get_own_device().await;
            if has_keys
                && matches!(own_device, Ok(Some(device)) if device.is_verified_with_cross_signing())
            {
                return;
            }
            // The signature on this device shows only in a new key query, and
            // nothing has to cause one by itself.
            if let Some(user_id) = client.user_id() {
                let _ = client.encryption().request_user_identity(user_id).await;
            }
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

async fn wait_for_failed_check_to_rerun() {
    within("the failed check to run again", async {
        while check_is_due_for_tests().await {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
}

/// Leaves Meteor without the key and without a reason to ask for it: a backup
/// made next to an existing secret store does not change the recovery state.
/// The attempt to ask then fails, as a full disk or a locked store would. The
/// listener's check of the new recovery state has to end before the backup
/// exists, or it would ask successfully and overwrite that failure.
async fn fail_to_ask_for_a_backup_made_quietly(
    peer: &Peer,
    user_id: &UserId,
) -> (BackupKeyRequests, usize) {
    let requests = verify_before_any_backup(peer, user_id).await;
    let mut checked = CHECKED_RECOVERY_STATE.subscribe();
    let store = peer_creates_secret_store(peer).await;
    wait_for_recovery_state(RecoveryState::Incomplete).await;
    if within(
        "the check of the new recovery state",
        checked.wait_for(|state| *state == Some(RecoveryState::Incomplete)),
    )
    .await
    .is_err()
    {
        panic!("nothing reports the checks any more");
    }
    peer.stop_syncing();
    let asked = asked_so_far(&requests);
    let key = peer_adds_backup_silently(peer).await;
    peer_takes_backup_key(&store, &key).await;

    let client = meteor_client().await;
    fail_check_for_tests(&client).await;
    assert!(check_is_due_for_tests().await);
    (requests, asked)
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
    let mut requests = watch_backup_key_requests(&peer);
    let mut answers = watch_answers().await;

    verify_meteor_with(&peer, &user_id).await;

    assert_answer_opens_the_backup(&mut requests, 0, &mut answers).await;
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_backup_created_after_verifying_reaches_the_verified_device() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    verify_before_any_backup(&peer, &user_id).await;
    assert_eq!(
        refreshed_verification_status().await.key_backup_state,
        KeyBackupStateData::NotSetUp
    );

    peer_enables_backup(&peer).await;

    wait_for_key_backup(KeyBackupStateData::Active).await;
    assert_meteor_uploads_to_backup().await;
}

/// The peer is a plain SDK client, which never asks for the key on its own.
#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_backup_created_here_reaches_the_verified_peer() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    verify_before_any_backup(&peer, &user_id).await;

    if let Err(error) = within("backup to be enabled", enable_backup()).await {
        panic!("enabling backup failed: {}", error.message);
    }

    within("the peer to get the backup key", async {
        while !peer.client.encryption().backups().are_enabled().await {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_device_left_without_the_key_asks_again_when_it_restarts() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    let mut requests = verify_before_any_backup(&peer, &user_id).await;
    let store = peer_creates_secret_store(&peer).await;
    wait_for_recovery_state(RecoveryState::Incomplete).await;
    stop_session_for_tests().await;

    // Meteor restarts in the state it left, so no state change can ask for it.
    let key = peer_adds_backup_silently(&peer).await;
    peer_takes_backup_key(&store, &key).await;
    // The answer has to wait for what watches it on the restored client.
    peer.stop_syncing();
    let asked = asked_so_far(&requests);
    try_restore_session().await;
    let mut answers = watch_answers().await;
    wait_for_key_backup(KeyBackupStateData::MissingKey).await;
    wait_for_no_unsent_backup_key_request().await;

    peer.start_syncing();
    assert_answer_opens_the_backup(&mut requests, asked, &mut answers).await;
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_failed_request_is_made_again_when_sync_recovers() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    let (mut requests, asked) = fail_to_ask_for_a_backup_made_quietly(&peer, &user_id).await;
    let mut answers = watch_answers().await;

    announce_sync_recovery_for_tests();
    wait_for_failed_check_to_rerun().await;
    wait_for_no_unsent_backup_key_request().await;

    peer.start_syncing();
    assert_answer_opens_the_backup(&mut requests, asked, &mut answers).await;
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn a_failed_request_is_made_again_when_the_user_refreshes() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    let (mut requests, asked) = fail_to_ask_for_a_backup_made_quietly(&peer, &user_id).await;
    let mut answers = watch_answers().await;

    refreshed_verification_status().await;
    wait_for_no_unsent_backup_key_request().await;

    peer.start_syncing();
    assert_answer_opens_the_backup(&mut requests, asked, &mut answers).await;
}

#[tokio::test]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn the_key_arrives_once_an_offline_device_comes_back() {
    let (user_id, peer, _app) = self_verification_setup(PEER, METEOR, ELEMENT_X).await;
    let mut requests = verify_before_any_backup(&peer, &user_id).await;
    let mut answers = watch_answers().await;
    peer.stop_syncing();
    let asked = asked_so_far(&requests);

    let key = peer_adds_backup_silently(&peer).await;
    let store = peer_creates_secret_store(&peer).await;
    peer_takes_backup_key(&store, &key).await;
    wait_for_key_backup(KeyBackupStateData::MissingKey).await;
    wait_for_no_unsent_backup_key_request().await;
    refreshed_verification_status().await;
    refreshed_verification_status().await;

    peer.start_syncing();
    assert_answer_opens_the_backup(&mut requests, asked, &mut answers).await;
    assert_eq!(
        asked_so_far(&requests),
        asked + 1,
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
