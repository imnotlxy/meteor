//! What moves Olm sessions on or lets keys out of the machine while a sync is
//! being taken in, and that sync's save fails or never happens: nothing of it
//! may leave before the sync is saved, see
//! [`CryptoDriver::guard_between_syncs`](super::CryptoDriver::guard_between_syncs).

use super::{
    CryptoError, E2eeSync, HoldBack, OutgoingRequests, Round,
    pause::{self, Pause},
    test_server::{ALICE, BOB, TestDevice, TestServer, owned_user},
};
use crate::testing::scratch_dir;
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use matrix_sdk_crypto::{
    EncryptionSettings,
    vodozemac::{
        Curve25519PublicKey,
        olm::{Account, OlmMessage, SessionConfig},
    },
};
use ruma::{OwnedRoomId, RoomId, serde::Raw};
use serde_json::{Value, json};
use std::{
    collections::{BTreeSet, HashSet},
    fmt::Debug,
    path::Path,
};
use tokio::task::JoinHandle;

fn must<T, E: Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn room(name: &str) -> OwnedRoomId {
    must(RoomId::parse(format!("!{name}:localhost")))
}

/// Has every write of the to-device token to the crypto store in `dir` fail,
/// and with it the save of the sync it belongs to, or no longer.
fn token_writes(dir: &Path, failing: bool) {
    let sql = match failing {
        true => {
            "CREATE TRIGGER failing_token_insert BEFORE INSERT ON kv
                 WHEN NEW.key = 'next_batch_token'
                 BEGIN SELECT RAISE(ABORT, 'the disk is full'); END;
                 CREATE TRIGGER failing_token_update BEFORE UPDATE ON kv
                 WHEN NEW.key = 'next_batch_token'
                 BEGIN SELECT RAISE(ABORT, 'the disk is full'); END;"
        }
        false => "DROP TRIGGER failing_token_insert; DROP TRIGGER failing_token_update;",
    };
    let connection = rusqlite::Connection::open(dir.join(meteor_crypto_store::DATABASE_NAME));
    must(connection.and_then(|connection| connection.execute_batch(sql)));
}

async fn ready(server: &TestServer, dir: &Path) -> (TestDevice, TestDevice) {
    let alice = TestDevice::at(dir, &server.url, ALICE, "ALICE", super::Holder::MainApp).await;
    let bob = TestDevice::new(server, BOB, "BOB").await;
    for device in [&alice, &bob] {
        must(device.outgoing.send_pending().await);
    }
    (alice, bob)
}

/// Alice sends Bob a message in `room`, which shares its room key with him
/// first.
async fn message_to_bob(outgoing: OutgoingRequests, room: OwnedRoomId) -> Result<(), CryptoError> {
    let content = must(Raw::new(&json!({ "msgtype": "m.text", "body": "hi" })));
    let users = BTreeSet::from([owned_user(BOB)]);
    outgoing
        .encrypt_for(
            &room,
            &users,
            EncryptionSettings::default(),
            HoldBack::EveryChangedIdentity,
            "m.room.message",
            &content.cast_unchecked(),
        )
        .await
        .map(|_| ())
}

fn spawned_round(mut sync: E2eeSync) -> JoinHandle<(E2eeSync, Result<Round, CryptoError>)> {
    tokio::spawn(async move {
        let round = sync.round().await;
        (sync, round)
    })
}

/// Starts `task` and returns once it waits for the sync being taken in, or
/// once it is over if it does not wait. Whether it waited comes along.
async fn started<T: Send + 'static>(
    task: impl Future<Output = T> + Send + 'static,
) -> (JoinHandle<T>, bool) {
    let waits: std::sync::Arc<Pause> = pause::arm("crypto.between_syncs.waits");
    let mut task = tokio::spawn(task);
    tokio::select! {
        () = waits.until_arrived() => {
            waits.release();
            (task, true)
        }
        over = &mut task => {
            let over = must(over);
            (tokio::spawn(async move { over }), false)
        }
    }
}

/// Each Olm message of `sender` in `inbox`, by the ratchet key and the index
/// in its chain that encrypted it.
fn olm_message_keys(inbox: &[Value], sender: &str) -> Vec<(String, u64)> {
    inbox
        .iter()
        .filter(|event| event["type"] == "m.room.encrypted" && event["sender"] == sender)
        .flat_map(|event| {
            let ciphertexts = event["content"]["ciphertext"].as_object().cloned();
            ciphertexts.into_iter().flatten().map(|(_, ciphertext)| {
                let Some(kind) = ciphertext["type"].as_u64() else {
                    panic!("an Olm message without a type: {ciphertext}");
                };
                let Some(body) = ciphertext["body"].as_str() else {
                    panic!("an Olm message without a body: {ciphertext}");
                };
                let bytes = must(matrix_sdk_crypto::vodozemac::base64_decode(body));
                let message = match must(OlmMessage::from_parts(kind as usize, &bytes)) {
                    OlmMessage::Normal(message) => message,
                    OlmMessage::PreKey(pre_key) => pre_key.message().clone(),
                };
                (message.ratchet_key().to_base64(), message.chain_index())
            })
        })
        .collect()
}

/// Alice's Olm session with Bob has a sending chain on disk, and the sync
/// being taken in brings a message of Bob's from before he got anything on
/// it, which only moves its receiving chain on. Whatever Alice encrypts for
/// Bob meanwhile waits for that sync to be saved, which fails: done with the
/// machine of that sync, it would be encrypted again with the same message
/// keys once the session is loaded anew, and Bob could only read the first.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn nothing_is_encrypted_with_a_session_a_sync_moves_on_until_it_is_saved() {
    let server = TestServer::start().await;
    let dir = scratch_dir("between-syncs-olm");
    let (alice, bob) = ready(&server, &dir).await;
    must(
        alice
            .driver
            .machine()
            .update_tracked_users([owned_user(BOB).as_ref()])
            .await,
    );
    must(alice.outgoing.send_pending().await);
    let mut sync = alice.e2ee_sync().await;
    bob.send_room_key(ALICE, &room("first")).await;
    assert!(matches!(must(sync.round().await), Round::Applied(_)));
    must(message_to_bob(alice.outgoing.clone(), room("before")).await);
    bob.send_room_key(ALICE, &room("second")).await;

    // Of the turn of the sync, so that what waited for it finds that turn
    // lost however soon the sync ends.
    let turn = must(alice.driver.guard().await);
    token_writes(&dir, true);
    let committing = pause::arm("crypto.sync.committing");
    let round = spawned_round(sync);
    committing.until_arrived().await;
    let sent_before = server.requests.count("/sendToDevice");
    let mut waited = Vec::new();
    let mut messages = Vec::new();
    for name in ["during-a", "during-b"] {
        let (task, waits) = started(message_to_bob(alice.outgoing.clone(), room(name))).await;
        waited.push(waits);
        messages.push((name, task));
    }
    let sent_while_taking_in = server.requests.count("/sendToDevice") - sent_before;
    committing.release();
    let (mut sync, failed) = must(round.await);
    assert!(matches!(failed, Err(CryptoError::Unsaved(_))), "{failed:?}");

    let mut again = Vec::new();
    for (name, task) in messages {
        match must(task.await) {
            Ok(()) => {}
            Err(CryptoError::Outrun) => again.push(name),
            Err(error) => panic!("{name}: {error}"),
        }
    }
    drop(turn);
    alice.driver.outrun_settled().await;
    token_writes(&dir, false);
    assert!(matches!(must(sync.round().await), Round::Applied(_)));
    for name in again.into_iter().chain(["after"]) {
        must(message_to_bob(alice.outgoing.clone(), room(name)).await);
    }

    let keys = olm_message_keys(&server.state().inbox(BOB, "BOB"), ALICE);
    let distinct: HashSet<&(String, u64)> = keys.iter().collect();
    assert_eq!(
        distinct.len(),
        keys.len(),
        "message keys used twice: {keys:?}"
    );
    let mut bob_sync = bob.e2ee_sync().await;
    let Round::Applied(changes) = must(bob_sync.round().await) else {
        panic!("Bob's round was not applied");
    };
    let undecryptable = changes
        .to_device_events
        .iter()
        .filter(|event| matches!(event, ProcessedToDeviceEvent::UnableToDecrypt { .. }))
        .count();
    assert_eq!(undecryptable, 0, "{:?}", changes.to_device_events);
    let rooms: BTreeSet<String> = changes
        .room_keys
        .iter()
        .map(|key| key.room_id.to_string())
        .collect();
    let expected: BTreeSet<String> = ["before", "during-a", "during-b", "after"]
        .into_iter()
        .map(|name| room(name).to_string())
        .collect();
    assert_eq!(rooms, expected);
    assert_eq!(sent_while_taking_in, 0);
    assert_eq!(waited, [true, true]);
}

/// Whether the account Alice has on disk could start an Olm session from a
/// message to each key the server has of hers.
async fn stored_account_has_every_key_on_the_server(alice: &TestDevice, server: &TestServer) {
    let stored = must(alice.driver.inner.store.load_account().await);
    let Some(stored) = stored else {
        panic!("no account on disk");
    };
    let identity_key = stored.identity_keys().curve25519;
    let keys = server.state().session_keys(ALICE, "ALICE");
    for key in keys {
        let mut account = Account::from_pickle(stored.pickle().pickle);
        let bob = Account::new();
        let one_time_key = must(Curve25519PublicKey::from_base64(&key));
        let mut session = must(bob.create_outbound_session(
            SessionConfig::version_1(),
            identity_key,
            one_time_key,
        ));
        let Ok(OlmMessage::PreKey(message)) = session.encrypt("hi") else {
            panic!("the first message of a session is a pre-key message");
        };
        let started = account.create_inbound_session(
            SessionConfig::version_1(),
            bob.curve25519_key(),
            &message,
        );
        assert!(started.is_ok(), "{key}: {:?}", started.err());
    }
}

/// How a sync that made new keys does not get saved.
#[derive(Clone, Copy, Debug)]
enum Unsaved {
    WriteFails,
    /// Gone before its save, as when the process dies: the store knows
    /// nothing of the sync, but here the process goes on with what waited
    /// for it.
    Dropped,
}

/// A sync that tells of the one-time keys and the fallback key running out
/// has the machine make new ones, whose public halves wait to be uploaded.
/// That upload waits for the sync to be saved, which the private halves are
/// in, and the sync is not saved.
async fn new_keys_reach_the_server_only_once_saved(unsaved: Unsaved) {
    let server = TestServer::start().await;
    let dir = scratch_dir("between-syncs-keys");
    let (alice, _bob) = ready(&server, &dir).await;
    let mut sync = alice.e2ee_sync().await;
    assert!(matches!(must(sync.round().await), Round::Applied(_)));
    {
        let mut state = server.state();
        state.take_one_time_keys(ALICE, "ALICE", 0);
        state.hand_out_fallback_key(ALICE, "ALICE");
    }
    let uploads_before = server.requests.count("/keys/upload");

    let turn = must(alice.driver.guard().await);
    if let Unsaved::WriteFails = unsaved {
        token_writes(&dir, true);
    }
    let committing = pause::arm("crypto.sync.committing");
    let round = spawned_round(sync);
    committing.until_arrived().await;
    let outgoing = alice.outgoing.clone();
    let (uploading, waited) = started(async move { outgoing.send_pending().await }).await;
    let uploads_while_taking_in = server.requests.count("/keys/upload") - uploads_before;
    let sync = match unsaved {
        Unsaved::WriteFails => {
            committing.release();
            let (sync, failed) = must(round.await);
            assert!(matches!(failed, Err(CryptoError::Unsaved(_))), "{failed:?}");
            Some(sync)
        }
        Unsaved::Dropped => {
            round.abort();
            let Err(gone) = round.await else {
                panic!("the round went on");
            };
            assert!(gone.is_cancelled(), "{gone}");
            None
        }
    };
    let uploaded = must(uploading.await);
    assert!(
        matches!(uploaded, Ok(()) | Err(CryptoError::Outrun)),
        "{uploaded:?}"
    );
    drop(turn);
    alice.driver.outrun_settled().await;
    stored_account_has_every_key_on_the_server(&alice, &server).await;

    if let Unsaved::WriteFails = unsaved {
        token_writes(&dir, false);
    }
    let mut sync = match sync {
        Some(sync) => sync,
        None => alice.e2ee_sync().await,
    };
    assert!(matches!(must(sync.round().await), Round::Applied(_)));
    must(alice.outgoing.send_pending().await);
    stored_account_has_every_key_on_the_server(&alice, &server).await;
    {
        let state = server.state();
        assert!(state.one_time_key_count(ALICE, "ALICE") > 0);
        assert!(state.has_unused_fallback_key(ALICE, "ALICE"));
        assert_eq!(state.key_conflicts, Vec::<String>::new());
    }
    assert_eq!(uploads_while_taking_in, 0, "{unsaved:?}");
    assert!(waited, "{unsaved:?}");
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn new_keys_of_a_sync_whose_save_fails_never_reach_the_server() {
    new_keys_reach_the_server_only_once_saved(Unsaved::WriteFails).await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn new_keys_of_a_sync_gone_before_its_save_never_reach_the_server() {
    new_keys_reach_the_server_only_once_saved(Unsaved::Dropped).await;
}

/// The calls of the machine that move Olm sessions on, or make requests with
/// keys for the server in them.
const BETWEEN_SYNCS_ONLY: &[&str] = &[
    ".outgoing_requests()",
    ".share_room_key(",
    ".encrypt_event_raw(",
    ".push_secret_to_verified_devices(",
    ".upload_device_keys()",
    ".bootstrap_cross_signing(",
];

fn sources(dir: &Path, found: &mut Vec<(String, String)>) {
    for entry in must(std::fs::read_dir(dir)) {
        let path = must(entry).path();
        let name = path
            .file_name()
            .map(|name| name.to_string_lossy().into_owned());
        let name = name.unwrap_or_default();
        if path.is_dir() {
            if name != "tests" {
                sources(&path, found);
            }
        } else if name.ends_with(".rs") && !name.ends_with("tests.rs") && name != "test_server.rs" {
            found.push((
                path.display().to_string(),
                must(std::fs::read_to_string(&path)),
            ));
        }
    }
}

fn starts_a_function(line: &str) -> bool {
    let mut line = line.trim_start();
    for prefix in ["pub(crate) ", "pub(super) ", "pub ", "async "] {
        line = line.strip_prefix(prefix).unwrap_or(line);
    }
    line.starts_with("fn ")
}

/// Each of [`BETWEEN_SYNCS_ONLY`] is made on a guard of
/// `guard_between_syncs`, taken further up in the same function.
#[test]
fn what_moves_olm_sessions_on_waits_for_the_sync_being_taken_in() {
    let mut files = Vec::new();
    sources(
        &Path::new(env!("CARGO_MANIFEST_DIR")).join("src"),
        &mut files,
    );
    let mut calls = BTreeSet::new();
    let mut outside = Vec::new();
    for (path, source) in &files {
        let lines: Vec<&str> = source.lines().collect();
        for (number, line) in lines.iter().enumerate() {
            let Some(call) = BETWEEN_SYNCS_ONLY.iter().find(|call| line.contains(**call)) else {
                continue;
            };
            calls.insert(*call);
            let start = (0..=number).rev().find(|at| starts_a_function(lines[*at]));
            let waits = start.is_some_and(|start| {
                lines[start..=number]
                    .iter()
                    .any(|line| line.contains("guard_between_syncs()"))
            });
            if !waits {
                outside.push(format!("{path}:{}", number + 1));
            }
        }
    }
    assert_eq!(
        calls.len(),
        BETWEEN_SYNCS_ONLY.len(),
        "found only {calls:?}"
    );
    assert_eq!(outside, Vec::<String>::new());
}
