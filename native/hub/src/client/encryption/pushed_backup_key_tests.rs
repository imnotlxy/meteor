//! A backup key pushed by another device of the account, sealed by a real
//! `OlmMachine` standing in for that device and delivered by a mock server.
//! The push is written out by hand so that these tests pin the event on the
//! wire and show what happens in builds without the SDK's push support.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use http::Response;
use matrix_sdk::{
    Client,
    config::SyncSettings,
    encryption::{LocalTrust, backups::BackupState, recovery::RecoveryState},
    ruma::{
        OwnedUserId,
        api::{
            IncomingResponse,
            client::keys::{claim_keys, get_keys, upload_keys},
        },
        device_id,
        events::secret::request::SecretName,
        owned_user_id,
    },
};
use matrix_sdk_crypto::{
    CollectStrategy, OlmMachine, secret_storage::SecretStorageKey,
    store::types::BackupDecryptionKey, types::requests::AnyOutgoingRequest,
};
use serde_json::{Value, json};
use tokio::sync::watch;

use super::key_backup::{
    BackupKeyDownloads, hold_checks_for_tests, key_backup_state, spawn_key_backup_listener,
};
use super::verification::{STATUS_EMISSIONS, recover_with_key};
use crate::client::{
    session::{
        lifecycle::{MAIN_SESSION_TESTS, replace_client_for_tests},
        tasks::SessionTasks,
    },
    testing::homeserver::{ROOM_ID, Requests, Route, routed_client_with_room},
    timeline::{ensure_room_timeline, wait_for_decryption_retries_for_tests},
};
use crate::dto::KeyBackupStateData;
use crate::ffi::events::posted_events_for_tests;

const PEER_DEVICE: &str = "PEERDEVICE";
const METEOR_DEVICE: &str = "DEVICE";
const SESSION_ID: &str = "undecryptable-session";
/// Only guards against a hang, so that a failure names what it waited for.
const STEP_LIMIT: Duration = Duration::from_secs(20);

fn own_user() -> OwnedUserId {
    owned_user_id!("@me:localhost")
}

fn undecryptable_message() -> Value {
    json!({
        "type": "m.room.encrypted",
        "sender": "@me:localhost",
        "event_id": "$undecryptable",
        "origin_server_ts": 10,
        "content": {
            "algorithm": "m.megolm.v1.aes-sha2",
            "ciphertext": "AwgAEhAAAAAA",
            "device_id": PEER_DEVICE,
            "sender_key": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "session_id": SESSION_ID,
        },
    })
}

/// What the mock server hands out beyond what the test harness answers itself.
#[derive(Default)]
struct Served {
    next_sync: Option<Value>,
    syncs: u64,
    own_device_keys: Option<Value>,
    backup: Value,
    account_data: HashMap<String, Value>,
}

struct MockServer {
    served: Arc<Mutex<Served>>,
    room_key_downloads: watch::Receiver<u64>,
}

fn lock(served: &Mutex<Served>) -> MutexGuard<'_, Served> {
    served.lock().unwrap_or_else(PoisonError::into_inner)
}

impl MockServer {
    fn deliver(&self, to_device_event: Value) {
        self.deliver_sync(json!({ "to_device": { "events": [to_device_event] } }));
    }

    fn deliver_sync(&self, mut response: Value) {
        let mut served = lock(&self.served);
        served.syncs += 1;
        response["next_batch"] = json!(format!("push{}", served.syncs));
        served.next_sync = Some(response);
    }

    fn replace_backup(&self, key: &BackupDecryptionKey, version: &str) {
        lock(&self.served).backup = backup_version(key, version);
    }

    /// Secret storage holding `key`, opened by the recovery key this returns.
    fn store_backup_key(&self, key: &BackupDecryptionKey) -> String {
        let storage_key = SecretStorageKey::new();
        let key_id = storage_key.key_id().to_owned();
        let secret = storage_key.encrypt(key.to_base64().into_bytes(), &SecretName::RecoveryKey);
        let (key_info, secret) = match (
            serde_json::to_value(storage_key.event_content()),
            serde_json::to_value(secret),
        ) {
            (Ok(key_info), Ok(secret)) => (key_info, secret),
            other => panic!("serializing secret storage failed: {other:?}"),
        };
        lock(&self.served).account_data.extend([
            (
                "m.secret_storage.default_key".to_owned(),
                json!({ "key": key_id }),
            ),
            (format!("m.secret_storage.key.{key_id}"), key_info),
            (
                "m.megolm_backup.v1".to_owned(),
                json!({ "encrypted": { key_id: secret } }),
            ),
        ]);
        storage_key.to_base58()
    }

    /// Answers with secret storage and tells the client through a sync, which
    /// the recovery state follows.
    async fn announce_secret_storage(&self, client: &Client, key: &BackupDecryptionKey) {
        self.store_backup_key(key);
        let default_key = lock(&self.served).account_data["m.secret_storage.default_key"].clone();
        self.deliver_sync(json!({
            "account_data": { "events": [
                { "type": "m.secret_storage.default_key", "content": default_key },
            ] },
        }));
        sync(client).await;
    }

    fn room_key_downloads(&self) -> u64 {
        *self.room_key_downloads.borrow()
    }

    async fn wait_for_room_key_downloads(&mut self, count: u64) {
        let reached = tokio::time::timeout(
            STEP_LIMIT,
            self.room_key_downloads.wait_for(|seen| *seen >= count),
        )
        .await;
        if !matches!(reached, Ok(Ok(_))) {
            panic!("room keys were never downloaded from the backup");
        }
    }

    /// Delivers `key` once more, which changes nothing, and checks that all
    /// that happened so far downloaded `expected` times.
    async fn assert_room_key_downloads(
        &self,
        client: &Client,
        peer: &OlmMachine,
        key: &BackupDecryptionKey,
        expected: u64,
    ) {
        let mut emissions = STATUS_EMISSIONS.subscribe();
        let before = *emissions.borrow_and_update();
        self.deliver(pushed_key(peer, key).await);
        sync(client).await;
        // One for each of the SDK's states, enabling and enabled, the latter
        // after the listener decided about the download.
        let handled = tokio::time::timeout(
            STEP_LIMIT,
            emissions.wait_for(|emitted| *emitted >= before + 2),
        )
        .await;
        if !matches!(handled, Ok(Ok(_))) {
            panic!("the repeated key went unnoticed");
        }
        wait_for_decryption_retries_for_tests().await;
        assert_eq!(self.room_key_downloads(), expected);
    }
}

fn backup_version(key: &BackupDecryptionKey, version_id: &str) -> Value {
    let mut version = match serde_json::to_value(key.to_backup_info()) {
        Ok(info) => info,
        Err(error) => panic!("serializing the backup failed: {error}"),
    };
    version["count"] = json!(0);
    version["etag"] = json!("1");
    version["version"] = json!(version_id);
    version
}

async fn peer_device_keys(peer: &OlmMachine) -> Value {
    let device = match peer
        .get_device(&own_user(), device_id!("PEERDEVICE"), None)
        .await
    {
        Ok(Some(device)) => device,
        other => panic!("the peer has no device of its own: {other:?}"),
    };
    match serde_json::to_value(device.as_device_keys()) {
        Ok(keys) => keys,
        Err(error) => panic!("serializing the device keys failed: {error}"),
    }
}

/// A client with an undecryptable message and a backup on the server, as a
/// device has it after the peer created that backup.
async fn meteor_seeing_a_backup_of(
    peer: &OlmMachine,
    key: &BackupDecryptionKey,
) -> (Client, Requests, MockServer) {
    let served = Arc::new(Mutex::new(Served {
        backup: backup_version(key, "1"),
        ..Served::default()
    }));
    let (downloads, room_key_downloads) = watch::channel(0);
    let peer_keys = peer_device_keys(peer).await;
    let routed = served.clone();
    let (client, requests) = routed_client_with_room(
        vec![undecryptable_message()],
        Vec::new(),
        Vec::new(),
        move |line| {
            if line.contains("/keys/upload") {
                Some(Route::ok(
                    json!({ "one_time_key_counts": { "signed_curve25519": 50 } }),
                ))
            } else if line.contains("/keys/query") {
                let mut devices = json!({ PEER_DEVICE: peer_keys });
                if let Some(own_keys) = &lock(&routed).own_device_keys {
                    devices[METEOR_DEVICE] = own_keys.clone();
                }
                Some(Route::ok(
                    json!({ "device_keys": { "@me:localhost": devices } }),
                ))
            } else if line.contains("/room_keys/version") {
                Some(Route::ok(lock(&routed).backup.clone()))
            } else if line.contains("/keys/device_signing/upload")
                || line.contains("/keys/signatures/upload")
            {
                Some(Route::ok(json!({})))
            } else if let Some(event_type) = account_data_type(line) {
                lock(&routed)
                    .account_data
                    .get(event_type)
                    .cloned()
                    .map(Route::ok)
            } else if line.contains("/room_keys/keys") {
                downloads.send_modify(|count| *count += 1);
                None
            } else if line.contains("/sync") {
                lock(&routed).next_sync.take().map(Route::ok)
            } else {
                None
            }
        },
    )
    .await;
    let server = MockServer {
        served,
        room_key_downloads,
    };
    (client, requests, server)
}

fn account_data_type(request_line: &str) -> Option<&str> {
    let (_, path) = request_line.split_once("/account_data/")?;
    path.split([' ', '?']).next()
}

fn incoming<R: IncomingResponse>(body: Value) -> R
where
    R::EndpointError: std::fmt::Debug,
{
    match R::try_from_http_response(Response::new(body.to_string().into_bytes())) {
        Ok(response) => response,
        Err(error) => panic!("the response did not parse: {error:?}"),
    }
}

/// Gives the peer an Olm session with Meteor from the keys Meteor uploaded.
async fn connect_peer_to_meteor(peer: &OlmMachine, requests: &Requests, server: &MockServer) {
    let Some(upload) = requests.json_body("/keys/upload") else {
        panic!("Meteor never uploaded its keys");
    };
    let own_keys = upload["device_keys"].clone();
    let Some((key_id, one_time_key)) = upload["one_time_keys"]
        .as_object()
        .and_then(|keys| keys.iter().next())
    else {
        panic!("Meteor uploaded no one-time key");
    };
    lock(&server.served).own_device_keys = Some(own_keys.clone());

    let own_user = own_user();
    if let Err(error) = peer.update_tracked_users([own_user.as_ref()]).await {
        panic!("tracking the user failed: {error}");
    }
    let outgoing = match peer.outgoing_requests().await {
        Ok(outgoing) => outgoing,
        Err(error) => panic!("reading the peer's requests failed: {error}"),
    };
    for request in outgoing {
        let marked = match request.request() {
            AnyOutgoingRequest::KeysUpload(_) => {
                let response: upload_keys::v3::Response =
                    incoming(json!({ "one_time_key_counts": { "signed_curve25519": 50 } }));
                peer.mark_request_as_sent(request.request_id(), &response)
                    .await
            }
            AnyOutgoingRequest::KeysQuery(_) => {
                let response: get_keys::v3::Response = incoming(json!({
                    "device_keys": { "@me:localhost": { METEOR_DEVICE: own_keys } },
                }));
                peer.mark_request_as_sent(request.request_id(), &response)
                    .await
            }
            _ => Ok(()),
        };
        if let Err(error) = marked {
            panic!("the peer could not process its request: {error}");
        }
    }

    let claim = match peer
        .get_missing_sessions([own_user.as_ref()].into_iter())
        .await
    {
        Ok(Some(claim)) => claim,
        other => panic!("the peer had no session to claim: {other:?}"),
    };
    let response: claim_keys::v3::Response = incoming(json!({
        "one_time_keys": { "@me:localhost": { METEOR_DEVICE: { key_id: one_time_key } } },
    }));
    if let Err(error) = peer.mark_request_as_sent(&claim.0, &response).await {
        panic!("the peer could not create the session: {error}");
    }
}

/// The to-device event a verified device sends when it creates a backup.
async fn pushed_key(peer: &OlmMachine, key: &BackupDecryptionKey) -> Value {
    let device = match peer
        .get_device(&own_user(), device_id!("DEVICE"), None)
        .await
    {
        Ok(Some(device)) => device,
        other => panic!("the peer does not know Meteor: {other:?}"),
    };
    let content = json!({ "name": "m.megolm_backup.v1", "secret": key.to_base64() });
    let encrypted = device
        .encrypt_event_raw(
            "io.element.msc4385.secret.push",
            &content,
            CollectStrategy::AllDevices,
        )
        .await;
    let encrypted = match encrypted {
        Ok(encrypted) => encrypted,
        Err(error) => panic!("sealing the key failed: {error}"),
    };
    json!({ "type": "m.room.encrypted", "sender": "@me:localhost", "content": encrypted })
}

async fn trust_peer(client: &Client) {
    if let Err(error) = client.encryption().request_user_identity(&own_user()).await {
        panic!("querying the devices failed: {error}");
    }
    let device = client
        .encryption()
        .get_device(&own_user(), device_id!("PEERDEVICE"))
        .await;
    let device = match device {
        Ok(Some(device)) => device,
        other => panic!("Meteor does not know the peer: {other:?}"),
    };
    if let Err(error) = device.set_local_trust(LocalTrust::Verified).await {
        panic!("trusting the peer failed: {error}");
    }
}

async fn sync(client: &Client) {
    if let Err(error) = client.sync_once(SyncSettings::new()).await {
        panic!("syncing failed: {error}");
    }
}

async fn new_peer() -> (OlmMachine, BackupDecryptionKey) {
    let peer = OlmMachine::new(&own_user(), device_id!("PEERDEVICE")).await;
    (peer, BackupDecryptionKey::new())
}

/// Starts what runs in a session once it signed in, with an open timeline.
async fn listen(client: &Arc<Client>, tasks: &SessionTasks) {
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;
    spawn_key_backup_listener(client.clone(), tasks);
    if let Err(error) = ensure_room_timeline(ROOM_ID).await {
        panic!("opening the timeline failed: {}", error.message);
    }
}

fn reported_backup_states() -> Vec<String> {
    posted_events_for_tests("verification_status")
        .iter()
        .filter_map(|status| status["keyBackupState"].as_str().map(str::to_owned))
        .collect()
}

async fn wait_for_reported_active_backup() {
    let mut emissions = STATUS_EMISSIONS.subscribe();
    let reported = tokio::time::timeout(
        STEP_LIMIT,
        emissions.wait_for(|_| {
            reported_backup_states()
                .iter()
                .any(|state| state == "active")
        }),
    )
    .await;
    if !matches!(reported, Ok(Ok(_))) {
        panic!(
            "the status never reported an active backup: {:?}",
            reported_backup_states()
        );
    }
}

#[tokio::test]
async fn a_key_pushed_by_a_verified_device_opens_the_backup_once() {
    let _main_session = MAIN_SESSION_TESTS.lock().await;
    let (peer, key) = new_peer().await;
    let (client, requests, mut server) = meteor_seeing_a_backup_of(&peer, &key).await;
    let client = Arc::new(client);
    replace_client_for_tests(Some(client.clone())).await;
    let tasks = SessionTasks::new();
    trust_peer(&client).await;
    connect_peer_to_meteor(&peer, &requests, &server).await;
    listen(&client, &tasks).await;
    assert_eq!(
        key_backup_state(&client).await,
        KeyBackupStateData::MissingKey
    );

    server.deliver(pushed_key(&peer, &key).await);
    sync(&client).await;

    assert_eq!(key_backup_state(&client).await, KeyBackupStateData::Active);
    wait_for_reported_active_backup().await;
    server.wait_for_room_key_downloads(1).await;

    server
        .assert_room_key_downloads(&client, &peer, &key, 1)
        .await;
    assert_eq!(key_backup_state(&client).await, KeyBackupStateData::Active);

    tasks.end().await;
    replace_client_for_tests(None).await;
}

/// A session with an open timeline and the backup's key in use, its first
/// download done.
async fn meteor_using_a_backup(
    peer: &OlmMachine,
    key: &BackupDecryptionKey,
) -> (Arc<Client>, MockServer, SessionTasks) {
    let (client, requests, mut server) = meteor_seeing_a_backup_of(peer, key).await;
    let client = Arc::new(client);
    replace_client_for_tests(Some(client.clone())).await;
    let tasks = SessionTasks::new();
    trust_peer(&client).await;
    connect_peer_to_meteor(peer, &requests, &server).await;
    listen(&client, &tasks).await;
    server.deliver(pushed_key(peer, key).await);
    sync(&client).await;
    server.wait_for_room_key_downloads(1).await;
    (client, server, tasks)
}

#[tokio::test]
async fn a_new_backup_version_is_fetched_from_once() {
    let _main_session = MAIN_SESSION_TESTS.lock().await;
    let (peer, key) = new_peer().await;
    let (client, mut server, tasks) = meteor_using_a_backup(&peer, &key).await;

    let new_key = BackupDecryptionKey::new();
    server.replace_backup(&new_key, "2");
    server.deliver(pushed_key(&peer, &new_key).await);
    sync(&client).await;
    server.wait_for_room_key_downloads(2).await;

    server
        .assert_room_key_downloads(&client, &peer, &new_key, 2)
        .await;

    tasks.end().await;
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn a_backup_disabled_and_enabled_again_behind_the_listeners_back_is_fetched_from() {
    let _main_session = MAIN_SESSION_TESTS.lock().await;
    let (peer, key) = new_peer().await;
    let (client, mut server, tasks) = meteor_using_a_backup(&peer, &key).await;

    let listener_held = hold_checks_for_tests().await;
    server.announce_secret_storage(&client, &key).await;
    if let Err(error) = client.encryption().backups().disable().await {
        panic!("disabling the backup failed: {error}");
    }
    server.deliver(pushed_key(&peer, &key).await);
    sync(&client).await;
    assert!(client.encryption().backups().are_enabled().await);
    drop(listener_held);

    server.wait_for_room_key_downloads(2).await;

    tasks.end().await;
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn missing_some_states_fetches_from_the_backup_again() {
    let _main_session = MAIN_SESSION_TESTS.lock().await;
    let (peer, key) = new_peer().await;
    let (client, mut server, tasks) = meteor_using_a_backup(&peer, &key).await;
    let mut downloads = BackupKeyDownloads::default();
    downloads
        .follow::<()>(&client, Ok(BackupState::Enabled))
        .await;
    server.wait_for_room_key_downloads(2).await;

    downloads.follow(&client, Err(())).await;

    server.wait_for_room_key_downloads(3).await;

    tasks.end().await;
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn recovering_fetches_from_the_backup_once() {
    let _main_session = MAIN_SESSION_TESTS.lock().await;
    let (peer, key) = new_peer().await;
    let (client, requests, mut server) = meteor_seeing_a_backup_of(&peer, &key).await;
    let client = Arc::new(client);
    replace_client_for_tests(Some(client.clone())).await;
    let tasks = SessionTasks::new();
    trust_peer(&client).await;
    connect_peer_to_meteor(&peer, &requests, &server).await;
    listen(&client, &tasks).await;
    if let Err(error) = client.encryption().bootstrap_cross_signing(None).await {
        panic!("bootstrapping cross-signing failed: {error}");
    }
    let recovery_key = server.store_backup_key(&key);

    if let Err(error) = recover_with_key(recovery_key).await {
        panic!("recovering failed: {}", error.message);
    }

    assert_eq!(
        client.encryption().recovery().state(),
        RecoveryState::Enabled,
        "the recovery state has to change along with the backup's for this to show anything"
    );
    server.wait_for_room_key_downloads(1).await;
    server
        .assert_room_key_downloads(&client, &peer, &key, 1)
        .await;

    tasks.end().await;
    replace_client_for_tests(None).await;
}

#[tokio::test]
async fn a_key_pushed_by_an_unverified_device_is_ignored() {
    let _main_session = MAIN_SESSION_TESTS.lock().await;
    let (peer, key) = new_peer().await;
    let (client, requests, server) = meteor_seeing_a_backup_of(&peer, &key).await;
    if let Err(error) = client.encryption().request_user_identity(&own_user()).await {
        panic!("querying the devices failed: {error}");
    }
    connect_peer_to_meteor(&peer, &requests, &server).await;

    server.deliver(pushed_key(&peer, &key).await);
    sync(&client).await;

    assert_eq!(
        key_backup_state(&client).await,
        KeyBackupStateData::MissingKey
    );
}
