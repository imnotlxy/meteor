//! Key backup and identity warnings of [`Security`] against the test
//! homeserver. Verification itself takes two clients and is tested with real
//! ones in `native/headless/tests/security.rs`.

use super::{
    OwnVerification,
    backup_stream::ROOM_KEYS_PER_IMPORT,
    bootstrap::{QUEUED_BEHIND_A_READ, READ_THE_OWN_DEVICE},
    driver::CryptoError,
    key_downloads::{KeyRequest, wanted_key_of},
    pause,
    room_messages::RoomEvents,
    security::{IdentitiesChanged, Security},
    security_error::SecurityError,
    sync_tests::rename_lease_table,
    test_server::{ALICE, BOB, TestDevice, TestServer},
    verification::{RoomTimeline, cancel_code_data, our_cancel_code_data},
};
use crate::{accounts::AccountTasks, rooms::new_room, send::MachineMessages};
use futures_util::FutureExt;
use matrix_sdk_crypto::{
    CollectStrategy, VerificationRequestState,
    store::types::{BackupDecryptionKey, BackupKeys},
    types::events::room::encrypted::EncryptedEvent,
};
use meteor_dto::{
    IdentityResetStep, IdentityWarningData, IdentityWarningKindData, KeyBackupStateData,
    VerificationCancelCodeData,
};
use meteor_net::testing::Route;
use meteor_store::MemberRow;
use meteor_store::RoomEncryption;
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedEventId, OwnedUserId, RoomId, device_id,
    events::{
        AnyMessageLikeEvent, AnySyncTimelineEvent,
        key::verification::cancel::CancelCode,
        room::{member::MembershipState, message::MessageType},
    },
    room_id,
    serde::Raw,
    user_id,
};
use serde_json::{Value, json};
use std::{collections::BTreeSet, pin::pin, sync::Arc};

const BACKUP_VERSION: &str = "/room_keys/version";
const SECRET_REQUEST: &str = "m.secret.request";

/// A device with its crypto set up, and what runs the security features on it.
pub(super) struct Account {
    pub(super) device: TestDevice,
    pub(super) security: Arc<Security>,
    pub(super) tasks: AccountTasks,
}

impl Account {
    pub(super) async fn new(server: &TestServer, user: &str, device: &str) -> Self {
        let device = TestDevice::new(server, user, device).await;
        let uploaded = device.driver.upload_device_keys(&device.net).await;
        assert!(uploaded.is_ok(), "{uploaded:?}");
        let bootstrapped = device
            .driver
            .bootstrap_cross_signing_if_needed(&device.net, &device.outgoing, None)
            .await;
        assert!(bootstrapped.is_ok(), "{bootstrapped:?}");
        let tasks = AccountTasks::new();
        let security = Security::new(
            device.driver.clone(),
            device.net.clone(),
            Arc::new(device.state.clone()),
            tasks.clone(),
            machine_messages_of(&device),
        );
        Self {
            device,
            security,
            tasks,
        }
    }

    pub(super) async fn is_complete(&self) -> bool {
        self.device
            .driver
            .machine()
            .cross_signing_status()
            .await
            .is_complete()
    }

    async fn backup_state(&self) -> KeyBackupStateData {
        self.security.key_backup_state().await
    }

    async fn unsent_secret_requests(&self) -> usize {
        let machine = self.device.driver.machine();
        let unsent = machine.store().get_unsent_secret_requests().await;
        unsent.map_or(0, |requests| requests.len())
    }

    /// What sync left behind about the room of the tests.
    async fn stored_room(&self, encrypted: bool) {
        let mut row = new_room(room().to_owned());
        row.encryption = if encrypted {
            RoomEncryption::Encrypted
        } else {
            RoomEncryption::NotEncrypted
        };
        let stored = self
            .device
            .state
            .write_durable(move |tx| tx.put_room(&row))
            .await;
        assert!(stored.is_ok(), "{stored:?}");
    }

    /// Takes in what the server holds for this device.
    pub(super) async fn synced(&self) {
        let mut sync = self.device.e2ee_sync().await;
        match sync.round().await {
            Ok(super::Round::Applied(changes)) => {
                self.security
                    .on_to_device_events(&changes.to_device_events)
                    .await;
            }
            other => panic!("the round was not applied: {other:?}"),
        }
    }

    pub(super) async fn queried(&self, user: &str) {
        let user: OwnedUserId = match user.try_into() {
            Ok(user) => user,
            Err(error) => panic!("{error}"),
        };
        let machine = self.device.driver.machine();
        let tracked = machine.update_tracked_users([user.as_ref()]).await;
        assert!(tracked.is_ok(), "{tracked:?}");
        let (id, request) = machine.query_keys_for_users([user.as_ref()]);
        drop(machine);
        let queried = super::outgoing::query_keys(
            &self.device.driver,
            &self.device.net,
            &id,
            request.device_keys,
            None,
        )
        .await;
        assert!(queried.is_ok(), "{queried:?}");
    }

    /// Cross-signs a device of the same user, for others to trust it.
    async fn verified_own_device(&self, device_id: &ruma::DeviceId) {
        self.queried(ALICE).await;
        let machine = self.device.driver.machine();
        let device = machine.get_device(machine.user_id(), device_id, None).await;
        let Ok(Some(device)) = device else {
            panic!("no such device: {device:?}");
        };
        let signatures = match device.verify().await {
            Ok(signatures) => signatures,
            Err(error) => panic!("{error}"),
        };
        drop(machine);
        let sent = self.device.net.send(signatures).await;
        assert!(sent.is_ok(), "{sent:?}");
        self.queried(ALICE).await;
    }

    /// What finishing a verification on this device leaves behind: it trusts
    /// the identity that signed it.
    async fn trusted_own_identity(&self) {
        let machine = self.device.driver.machine();
        let identity = machine.get_identity(machine.user_id(), None).await;
        let Ok(Some(identity)) = identity else {
            panic!("no identity: {identity:?}");
        };
        let Some(identity) = identity.own() else {
            panic!("not the own identity");
        };
        let signatures = match identity.verify().await {
            Ok(signatures) => signatures,
            Err(error) => panic!("{error}"),
        };
        drop(machine);
        let sent = self.device.net.send(signatures).await;
        assert!(sent.is_ok(), "{sent:?}");
    }

    async fn verified_contact(&self, user_id: &ruma::UserId) {
        let identity = self
            .device
            .driver
            .machine()
            .get_identity(user_id, None)
            .await;
        let Ok(Some(identity)) = identity else {
            panic!("no identity: {identity:?}");
        };
        let Some(identity) = identity.other() else {
            panic!("not someone else's identity");
        };
        let signatures = match identity.verify().await {
            Ok(signatures) => signatures,
            Err(error) => panic!("{error}"),
        };
        let sent = self.device.net.send(signatures).await;
        assert!(sent.is_ok(), "{sent:?}");
        self.queried(user_id.as_str()).await;
    }
}

pub(super) fn current_backup() -> Value {
    json!({
        "algorithm": "m.megolm_backup.v1.curve25519-aes-sha2",
        "auth_data": { "public_key": "abc" },
        "count": 0,
        "etag": "1",
        "version": "1",
    })
}

fn backup_of(key: &BackupDecryptionKey) -> Value {
    let public_key = key.megolm_v1_public_key().to_base64();
    json!({
        "algorithm": "m.megolm_backup.v1.curve25519-aes-sha2",
        "auth_data": { "public_key": public_key },
        "count": 0,
        "etag": "1",
        "version": "1",
    })
}

/// The server still tells of the old identity while a reset waits for
/// authentication, and hearing that makes the crypto store drop the new keys.
pub(super) async fn keys_of_own_user_queried(account: &Account) {
    account.queried(ALICE).await;
}

fn answer_backup_version(server: &TestServer, route: Route) {
    server.state().failures.push((BACKUP_VERSION, route));
}

fn refused() -> Route {
    Route::with_status(
        "403 Forbidden",
        json!({ "errcode": "M_FORBIDDEN", "error": "Refused" }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_backup_on_the_server_without_a_local_key_is_a_missing_key() {
    let server = TestServer::start().await;
    let account = Account::new(&server, ALICE, "ALICE").await;
    server.state().backup = Some(current_backup());

    assert_eq!(account.backup_state().await, KeyBackupStateData::MissingKey);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn no_backup_on_the_server_is_not_set_up() {
    let server = TestServer::start().await;
    let account = Account::new(&server, ALICE, "ALICE").await;

    assert_eq!(account.backup_state().await, KeyBackupStateData::NotSetUp);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_check_never_claims_there_is_no_backup() {
    let server = TestServer::start().await;
    let account = Account::new(&server, ALICE, "ALICE").await;
    answer_backup_version(&server, refused());

    assert_eq!(account.backup_state().await, KeyBackupStateData::Unknown);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_refresh_does_not_trust_the_last_answer() {
    let server = TestServer::start().await;
    let account = Account::new(&server, ALICE, "ALICE").await;
    account.security.refresh_key_backup().await;
    assert_eq!(account.backup_state().await, KeyBackupStateData::NotSetUp);

    answer_backup_version(&server, refused());
    account.security.refresh_key_backup().await;
    assert_eq!(account.backup_state().await, KeyBackupStateData::Unknown);

    server.state().backup = Some(current_backup());
    account.security.refresh_key_backup().await;
    assert_eq!(account.backup_state().await, KeyBackupStateData::MissingKey);
    assert!(!account.security.run_backup_check_if_due().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn reporting_the_state_twice_asks_the_server_once() {
    let server = TestServer::start().await;
    let account = Account::new(&server, ALICE, "ALICE").await;
    server.state().backup = Some(current_backup());

    account.backup_state().await;
    account.backup_state().await;

    assert_eq!(server.requests.count(BACKUP_VERSION), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_created_backup_carries_signatures_that_verify() {
    let server = TestServer::start().await;
    let account = Account::new(&server, ALICE, "ALICE").await;

    let created = account.security.create_backup().await;

    assert!(created.is_ok(), "{created:?}");
    let backup = server.state().backup.clone();
    let Some(backup) = backup else {
        panic!("no backup on the server");
    };
    let info = match serde_json::from_value(json!({
        "algorithm": backup["algorithm"],
        "auth_data": backup["auth_data"],
    })) {
        Ok(info) => info,
        Err(error) => panic!("{error}"),
    };
    let machine = account.device.driver.machine();
    let trust = machine.backup_machine().verify_backup(info, false).await;
    match trust {
        Ok(trust) => assert!(trust.trusted(), "{trust:?}"),
        Err(error) => panic!("{error}"),
    }
}

async fn push_key_to_first(second: &Account, key: &BackupDecryptionKey) -> Value {
    second.queried(ALICE).await;
    let sessions = second
        .device
        .outgoing
        .establish_sessions([user_id!("@alice:localhost")].into_iter())
        .await;
    assert!(sessions.is_ok(), "{sessions:?}");
    let machine = second.device.driver.machine();
    let first = machine
        .get_device(machine.user_id(), device_id!("FIRST"), None)
        .await;
    let Ok(Some(first)) = first else {
        panic!("the second device does not know the first: {first:?}");
    };
    let content = json!({ "name": "m.megolm_backup.v1", "secret": key.to_base64() });
    let sealed = first
        .encrypt_event_raw(
            "io.element.msc4385.secret.push",
            &content,
            CollectStrategy::AllDevices,
        )
        .await;
    match sealed.map(serde_json::to_value) {
        Ok(Ok(sealed)) => sealed,
        other => panic!("sealing the key failed: {other:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_pushed_by_an_unverified_device_is_ignored() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Account::new(&server, ALICE, "SECOND").await;
    let key = BackupDecryptionKey::new();
    server.state().backup = Some(backup_of(&key));
    first.queried(ALICE).await;

    let sealed = push_key_to_first(&second, &key).await;
    server
        .state()
        .deliver((ALICE, "FIRST"), ALICE, "m.room.encrypted", sealed);
    first.synced().await;

    assert_eq!(first.backup_state().await, KeyBackupStateData::MissingKey);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_pushed_by_a_verified_device_opens_the_backup() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Account::new(&server, ALICE, "SECOND").await;
    let key = BackupDecryptionKey::new();
    server.state().backup = Some(backup_of(&key));
    first.verified_own_device(device_id!("SECOND")).await;
    let chances = first.security.decryption_chances();

    let sealed = push_key_to_first(&second, &key).await;
    server
        .state()
        .deliver((ALICE, "FIRST"), ALICE, "m.room.encrypted", sealed);
    first.synced().await;

    assert_eq!(first.backup_state().await, KeyBackupStateData::Active);
    assert!(chances.has_changed().unwrap_or_default());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_pushed_key_of_another_backup_is_dropped() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Account::new(&server, ALICE, "SECOND").await;
    server.state().backup = Some(backup_of(&BackupDecryptionKey::new()));
    first.verified_own_device(device_id!("SECOND")).await;

    let sealed = push_key_to_first(&second, &BackupDecryptionKey::new()).await;
    server
        .state()
        .deliver((ALICE, "FIRST"), ALICE, "m.room.encrypted", sealed);
    first.synced().await;

    assert_eq!(first.backup_state().await, KeyBackupStateData::MissingKey);
    let inbox = first
        .device
        .driver
        .machine()
        .store()
        .get_secrets_from_inbox(&ruma::events::secret::request::SecretName::RecoveryKey)
        .await;
    assert!(inbox.is_ok_and(|secrets| secrets.is_empty()));
}

fn secret_requests(server: &TestServer) -> usize {
    server.requests.count(SECRET_REQUEST)
}

/// A second device that the first one has cross-signed, and which does not
/// know yet whether to believe that signature.
async fn signed_second_device(server: &TestServer, first: &Account) -> Account {
    let second = Account::new(server, ALICE, "SECOND").await;
    first.verified_own_device(device_id!("SECOND")).await;
    second.queried(ALICE).await;
    second
}

/// A second device that came out of a verification with the first one, and
/// which can ask for secrets because of that.
async fn verified_second_device(server: &TestServer, first: &Account) -> Account {
    let second = signed_second_device(server, first).await;
    second.trusted_own_identity().await;
    second
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_without_the_key_asks_the_other_devices_for_it() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = verified_second_device(&server, &first).await;
    server.state().backup = Some(current_backup());

    second.security.run_backup_check().await;
    let sent = second.device.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert!(secret_requests(&server) > 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_that_nobody_signed_does_not_ask() {
    let server = TestServer::start().await;
    let _first = Account::new(&server, ALICE, "FIRST").await;
    let second = Account::new(&server, ALICE, "SECOND").await;
    second.queried(ALICE).await;
    server.state().backup = Some(current_backup());

    second.security.run_backup_check().await;
    let sent = second.device.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(secret_requests(&server), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_signature_from_an_identity_not_trusted_here_does_not_count() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = signed_second_device(&server, &first).await;
    server.state().backup = Some(current_backup());

    second.security.run_backup_check().await;
    let sent = second.device.outgoing.send_pending().await;
    let status = second.security.status().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(secret_requests(&server), 0);
    assert!(status.devices.iter().all(|device| !device.is_cross_signed));
}

/// Runs `steps` next to what keeps up with this device's own verification
/// and with the identities the machine reports.
async fn following_own_verification<T>(account: &Account, steps: impl Future<Output = T>) -> T {
    let followers = async {
        tokio::join!(
            account.security.follow_own_verification(),
            account.security.follow_machine(),
        )
    };
    tokio::select! {
        _ = followers => panic!("the followers ended"),
        output = steps => output,
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_read_from_before_the_identity_was_trusted_does_not_take_the_trust_back() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = signed_second_device(&server, &first).await;
    let driver = second.device.driver.clone();
    assert_eq!(*driver.own_trust().borrow(), Some(false));
    let reading = pause::arm(READ_THE_OWN_DEVICE);
    let queued = pause::arm(QUEUED_BEHIND_A_READ);

    let mut stale = pin!(driver.update_own_verification());
    tokio::select! {
        () = &mut stale => panic!("the read went past its pause"),
        () = reading.until_arrived() => {}
    }
    second.trusted_own_identity().await;
    let mut fresh = pin!(driver.update_own_verification());
    let fresh_finished = tokio::select! {
        () = &mut fresh => true,
        () = queued.until_arrived() => false,
    };
    queued.release();
    reading.release();
    stale.await;
    if !fresh_finished {
        fresh.await;
    }

    assert_eq!(*driver.own_trust().borrow(), Some(true));
}

/// Waits until the secret request of a backup check is stored.
async fn until_a_secret_is_asked_for(account: &Account) {
    let mut changes = account.security.status_changes();
    while account.unsent_secret_requests().await == 0 {
        assert!(changes.changed().await.is_ok());
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_that_trusts_its_identity_before_it_is_signed_asks_once_it_is() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Account::new(&server, ALICE, "SECOND").await;
    second.queried(ALICE).await;
    server.state().backup = Some(current_backup());

    following_own_verification(&second, async {
        second.trusted_own_identity().await;
        assert_eq!(second.unsent_secret_requests().await, 0);
        first.verified_own_device(device_id!("SECOND")).await;
        second.queried(ALICE).await;
        until_a_secret_is_asked_for(&second).await;
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_signed_before_it_trusts_its_identity_asks_once_it_does() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = Account::new(&server, ALICE, "SECOND").await;
    second.queried(ALICE).await;
    server.state().backup = Some(current_backup());
    let mut trust = second.device.driver.own_trust();

    following_own_verification(&second, async {
        first.verified_own_device(device_id!("SECOND")).await;
        second.queried(ALICE).await;
        assert_eq!(
            *second.device.driver.own_verification().borrow(),
            OwnVerification::Verified
        );
        assert_eq!(*trust.borrow_and_update(), Some(false));
        assert_eq!(second.unsent_secret_requests().await, 0);

        let mut identities = second.security.identity_changes();
        second.security.take_identity_changes();
        second.trusted_own_identity().await;
        while !second
            .security
            .take_identity_changes()
            .is_some_and(|changes| changes.own_identity_changed)
        {
            assert!(identities.changed().await.is_ok());
        }
        assert_eq!(*trust.borrow_and_update(), Some(true));
        until_a_secret_is_asked_for(&second).await;
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_request_is_made_again_when_sync_recovers() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = verified_second_device(&server, &first).await;
    server.state().backup = Some(current_backup());
    answer_backup_version(&server, refused());

    second.security.run_backup_check().await;
    assert_eq!(secret_requests(&server), 0);

    assert!(second.security.run_backup_check_if_due().await);
    let sent = second.device.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    assert!(secret_requests(&server) > 0);
    assert!(!second.security.run_backup_check_if_due().await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_request_is_made_again_when_the_user_refreshes() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = verified_second_device(&server, &first).await;
    server.state().backup = Some(current_backup());
    answer_backup_version(&server, refused());
    second.security.run_backup_check().await;

    second.security.refresh_key_backup().await;

    let sent = second.device.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    assert!(secret_requests(&server) > 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_left_without_the_key_asks_again_when_it_restarts() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = verified_second_device(&server, &first).await;
    server.state().backup = Some(current_backup());
    second.security.run_backup_check().await;
    let sent = second.device.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let asked_before = secret_requests(&server);

    let restarted = Security::new(
        second.device.driver.clone(),
        second.device.net.clone(),
        Arc::new(second.device.state.clone()),
        AccountTasks::new(),
        machine_messages_of(&second.device),
    );
    restarted.run_backup_check().await;
    let sent = second.device.outgoing.send_pending().await;

    assert!(sent.is_ok(), "{sent:?}");
    assert!(secret_requests(&server) > asked_before);
}

pub(super) const REQUEST_ID: &str = "$request";
const GAP_START: &str = "t-gap";

pub(super) fn verification_room() -> &'static RoomId {
    room_id!("!verification:localhost")
}

pub(super) fn room_events(events: &[Value]) -> Vec<Raw<AnySyncTimelineEvent>> {
    events
        .iter()
        .map(|event| match Raw::from_json_string(event.to_string()) {
            Ok(raw) => raw,
            Err(error) => panic!("{error}"),
        })
        .collect()
}

fn request_from_alice() -> Value {
    json!({
        "type": "m.room.message",
        "sender": ALICE,
        "event_id": REQUEST_ID,
        "origin_server_ts": u64::from(MilliSecondsSinceUnixEpoch::now().get()),
        "content": {
            "msgtype": "m.key.verification.request",
            "body": "Alice wants to verify",
            "from_device": "ALICE",
            "methods": ["m.sas.v1"],
            "to": BOB,
        },
    })
}

pub(super) fn cancel_from_alice() -> Value {
    json!({
        "type": "m.key.verification.cancel",
        "sender": ALICE,
        "event_id": "$cancel",
        "origin_server_ts": u64::from(MilliSecondsSinceUnixEpoch::now().get()),
        "room_id": verification_room(),
        "content": {
            "code": "m.user",
            "reason": "Cancelled",
            "m.relates_to": { "rel_type": "m.reference", "event_id": REQUEST_ID },
        },
    })
}

/// Bob, who was asked by Alice to verify in a room.
pub(super) async fn asked_to_verify() -> (TestServer, Account) {
    let server = TestServer::start().await;
    let _alice = Account::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    bob.security
        .on_room_timeline(RoomTimeline {
            room_id: verification_room(),
            events: &room_events(&[request_from_alice()]),
            gap_before: None,
        })
        .await;
    assert_eq!(bob.security.flows().len(), 1);
    assert!(in_verification_room(&bob));
    (server, bob)
}

fn in_verification_room(account: &Account) -> bool {
    account
        .security
        .verification_rooms()
        .borrow()
        .contains(verification_room())
}

async fn gap_seen(account: &Account) {
    account
        .security
        .on_room_timeline(RoomTimeline {
            room_id: verification_room(),
            events: &[],
            gap_before: Some(GAP_START),
        })
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_finished_flow_is_gone_from_the_machine_without_waiting_for_sync() {
    let (_server, bob) = asked_to_verify().await;
    bob.security
        .on_room_timeline(RoomTimeline {
            room_id: verification_room(),
            events: &room_events(&[cancel_from_alice()]),
            gap_before: None,
        })
        .await;

    let machine = bob.device.driver.machine();
    while machine
        .get_verification_request(user_id!("@alice:localhost"), REQUEST_ID)
        .is_some()
    {
        tokio::task::yield_now().await;
    }
}

async fn until_room_released(account: &Account) {
    let mut rooms = account.security.verification_rooms();
    let released = rooms.wait_for(|rooms| rooms.is_empty()).await;
    assert!(released.is_ok());
}

pub(super) fn start_from_alice() -> AnyMessageLikeEvent {
    let event = json!({
        "type": "m.key.verification.start",
        "sender": ALICE,
        "event_id": "$start",
        "origin_server_ts": u64::from(MilliSecondsSinceUnixEpoch::now().get()),
        "room_id": verification_room(),
        "content": {
            "from_device": "ALICE",
            "method": "m.sas.v1",
            "key_agreement_protocols": ["curve25519-hkdf-sha256"],
            "hashes": ["sha256"],
            "message_authentication_codes": ["hkdf-hmac-sha256.v2"],
            "short_authentication_string": ["decimal", "emoji"],
            "m.relates_to": { "rel_type": "m.reference", "event_id": REQUEST_ID },
        },
    });
    match serde_json::from_value(event) {
        Ok(event) => event,
        Err(error) => panic!("{error}"),
    }
}

/// The start goes in while the machine is taking in events, and on this
/// thread the other task gets as far as it can before that.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_start_of_the_other_side_keeps_ours_from_going_out() {
    let (server, bob) = asked_to_verify().await;
    for step in [
        "/send/m.key.verification.ready",
        "/send/m.key.verification.accept",
    ] {
        let mut state = server.state();
        state.failures.push((ENCRYPTION_STATE, no_such_state()));
        let sent = Route::ok(json!({ "event_id": "$sent" }));
        state.failures.push((step, sent));
    }
    let accepted = bob
        .security
        .accept_verification(ALICE, REQUEST_ID, false)
        .await;
    assert!(accepted.is_ok(), "{accepted:?}");
    let driver = &bob.device.driver;
    let Ok(guard) = driver.guard().await else {
        panic!("no guard");
    };
    let flow_steps = driver.inner.flow_steps.lock().await;

    let security = bob.security.clone();
    let starting =
        tokio::spawn(async move { security.start_sas_comparison(ALICE, REQUEST_ID).await });
    tokio::task::yield_now().await;
    let taken_in = guard.receive_verification_event(&start_from_alice()).await;
    assert!(taken_in.is_ok());
    drop(flow_steps);
    drop(guard);

    assert!(matches!(starting.await, Ok(Ok(()))));
    assert_eq!(server.requests.count("m.key.verification.start"), 0);
    let request = driver
        .machine()
        .get_verification_request(user_id!("@alice:localhost"), REQUEST_ID);
    let Some(VerificationRequestState::Transitioned { verification, .. }) =
        request.map(|request| request.state())
    else {
        panic!("the start did not reach the request");
    };
    assert!(verification.sas_v1().is_some_and(|sas| !sas.we_started()));
}

/// No sync round is there to wake the sending: a quiet server answers one
/// only after its long poll.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_second_request_wakes_the_sending_of_the_cancels() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let _second = Account::new(&server, ALICE, "SECOND").await;
    let _third = Account::new(&server, ALICE, "THIRD").await;
    keys_of_own_user_queried(&first).await;
    let asked = first.security.start_sas_verification("SECOND", false).await;
    assert!(asked.is_ok(), "{asked:?}");
    let wake = &first.device.driver.inner.wake;
    let _earlier_wake = wake.notified().now_or_never();

    let asked = first.security.start_sas_verification("THIRD", false).await;

    assert!(asked.is_ok(), "{asked:?}");
    assert!(wake.notified().now_or_never().is_some());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_step_found_in_a_gap_reaches_the_flow() {
    let (server, bob) = asked_to_verify().await;
    server.state().failures.push((
        "/messages",
        Route::ok(json!({
            "start": GAP_START,
            "chunk": [cancel_from_alice(), request_from_alice()],
        })),
    ));

    gap_seen(&bob).await;

    until_room_released(&bob).await;
    assert_eq!(server.requests.count("/messages"), 1);
    assert!(server.requests.has(GAP_START));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_pages_back_to_the_start_of_the_flow() {
    let (server, bob) = asked_to_verify().await;
    server.state().failures.push((
        "/messages",
        Route::ok(json!({ "start": GAP_START, "end": "t-older", "chunk": [cancel_from_alice()] })),
    ));
    server.state().failures.push((
        "/messages",
        Route::ok(
            json!({ "start": "t-older", "end": "t-oldest", "chunk": [request_from_alice()] }),
        ),
    ));

    gap_seen(&bob).await;

    until_room_released(&bob).await;
    assert_eq!(server.requests.count("/messages"), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_that_can_not_be_read_ends_the_flow_and_releases_the_room() {
    let (server, bob) = asked_to_verify().await;
    server.state().failures.push(("/messages", refused()));

    gap_seen(&bob).await;

    until_room_released(&bob).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_after_the_flow_ended_is_left_alone() {
    let (server, bob) = asked_to_verify().await;
    bob.security
        .on_room_timeline(RoomTimeline {
            room_id: verification_room(),
            events: &room_events(&[cancel_from_alice()]),
            gap_before: None,
        })
        .await;
    until_room_released(&bob).await;

    gap_seen(&bob).await;

    assert_eq!(server.requests.count("/messages"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_request_whose_room_key_comes_later_is_opened_then() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    alice.device.send_room_key(BOB, verification_room()).await;
    let content = request_from_alice()["content"].clone();
    let encrypted = alice
        .device
        .driver
        .machine()
        .encrypt_room_event_raw(
            verification_room(),
            "m.room.message",
            &match Raw::from_json_string(content.to_string()) {
                Ok(raw) => raw,
                Err(error) => panic!("{error}"),
            },
        )
        .await;
    let encrypted = match encrypted {
        Ok(encrypted) => encrypted.content,
        Err(error) => panic!("{error}"),
    };
    let event = json!({
        "type": "m.room.encrypted",
        "sender": ALICE,
        "event_id": REQUEST_ID,
        "origin_server_ts": u64::from(MilliSecondsSinceUnixEpoch::now().get()),
        "content": encrypted,
    });
    let security = bob.security.clone();
    tokio::spawn(async move { security.keep_opening_held_events().await });
    bob.security
        .on_room_timeline(RoomTimeline {
            room_id: verification_room(),
            events: &room_events(&[event]),
            gap_before: None,
        })
        .await;
    assert!(bob.security.flows().is_empty());

    bob.synced().await;

    let mut rooms = bob.security.verification_rooms();
    let opened = rooms
        .wait_for(|rooms| rooms.contains(verification_room()))
        .await;
    assert!(opened.is_ok());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_seen_twice_is_taken_in_once() {
    let (server, bob) = asked_to_verify().await;
    let keys_queried = server.requests.count("/keys/query");

    bob.security
        .on_room_timeline(RoomTimeline {
            room_id: verification_room(),
            events: &room_events(&[request_from_alice()]),
            gap_before: None,
        })
        .await;

    assert_eq!(bob.security.flows().len(), 1);
    assert_eq!(server.requests.count("/keys/query"), keys_queried);
}

fn room() -> &'static RoomId {
    room_id!("!warnings:localhost")
}

async fn member(account: &Account, user: &str, membership: MembershipState) {
    let Ok(user_id) = OwnedUserId::try_from(user) else {
        panic!("not a user id: {user}");
    };
    let row = MemberRow {
        room_id: room().to_owned(),
        user_id,
        membership,
        display_name: Some("Bob".to_owned()),
        avatar: None,
        power: 0,
    };
    let written = account
        .device
        .state
        .write_replayable(move |tx| tx.put_member(&row))
        .await;
    assert!(written.is_ok(), "{written:?}");
}

/// Alice, who has known Bob since before he reset his identity, and whose
/// room with him is shown.
struct Contacts {
    server: TestServer,
    alice: Account,
    bob: Account,
}

impl Contacts {
    async fn new() -> Self {
        let server = TestServer::start().await;
        let alice = Account::new(&server, ALICE, "ALICE").await;
        let bob = Account::new(&server, BOB, "BOB").await;
        member(&alice, BOB, MembershipState::Join).await;
        alice.queried(BOB).await;
        let security = alice.security.clone();
        tokio::spawn(async move { security.follow_machine().await });
        Self { server, alice, bob }
    }

    async fn bob_resets(&self) {
        let reset = self.bob.security.start_identity_reset().await;
        assert!(matches!(reset, Ok(IdentityResetStep::Done)), "{reset:?}");
        self.alice.queried(BOB).await;
    }

    async fn warnings(&self) -> Vec<IdentityWarningData> {
        match self.alice.security.room_identity_warnings(room().as_str()) {
            Ok(list) => list.warnings,
            Err(error) => panic!("{error:?}"),
        }
    }

    /// Waits for a list that fits, as whoever reads the changes gets it.
    async fn until_warnings(&self, fits: impl Fn(&[IdentityWarningData]) -> bool) {
        let security = &self.alice.security;
        let mut changes = security.identity_warning_changes();
        while !security
            .take_identity_warning_changes()
            .iter()
            .any(|list| fits(&list.warnings))
        {
            assert!(changes.changed().await.is_ok());
        }
    }

    async fn shown(&self) {
        let security = &self.alice.security;
        let mut rescans = security.identity_rescans();
        let before = *rescans.borrow_and_update();
        security.follow_identities_while_shown(room(), true);
        let rescanned = rescans.wait_for(|rescans| *rescans > before).await;
        assert!(rescanned.is_ok());
    }

    async fn acknowledged(&self) {
        let acknowledged = self.alice.security.acknowledge_identity_change(BOB).await;
        assert!(acknowledged.is_ok(), "{acknowledged:?}");
    }
}

fn has(warnings: &[IdentityWarningData], kind: IdentityWarningKindData) -> bool {
    warnings.len() == 1 && warnings[0].kind == kind && warnings[0].user_id == BOB
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_opened_room_lists_a_change_that_happened_before_and_pinning_clears_it() {
    let contacts = Contacts::new().await;
    contacts.bob_resets().await;

    contacts.shown().await;
    assert!(has(
        &contacts.warnings().await,
        IdentityWarningKindData::PinViolation
    ));
    assert_eq!(contacts.warnings().await[0].display_name, "Bob");

    contacts.acknowledged().await;
    contacts.until_warnings(<[_]>::is_empty).await;
    assert!(contacts.warnings().await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_change_while_the_room_is_shown_is_published() {
    let contacts = Contacts::new().await;
    contacts.shown().await;
    assert!(contacts.warnings().await.is_empty());

    contacts.bob_resets().await;

    contacts
        .until_warnings(|warnings| has(warnings, IdentityWarningKindData::PinViolation))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_verified_contact_resetting_warns_until_the_verification_is_withdrawn() {
    let contacts = Contacts::new().await;
    contacts
        .alice
        .verified_contact(user_id!("@bob:localhost"))
        .await;
    contacts.shown().await;
    contacts.bob_resets().await;

    contacts
        .until_warnings(|warnings| has(warnings, IdentityWarningKindData::VerificationViolation))
        .await;

    contacts.acknowledged().await;
    contacts.until_warnings(<[_]>::is_empty).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn verifying_the_changed_identity_again_clears_the_warning() {
    let contacts = Contacts::new().await;
    contacts.bob_resets().await;
    contacts.shown().await;
    assert!(!contacts.warnings().await.is_empty());

    contacts
        .alice
        .verified_contact(user_id!("@bob:localhost"))
        .await;

    contacts.until_warnings(<[_]>::is_empty).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_who_left_is_not_warned_about_until_they_rejoin() {
    let contacts = Contacts::new().await;
    contacts.bob_resets().await;
    member(&contacts.alice, BOB, MembershipState::Leave).await;
    contacts.shown().await;
    assert!(contacts.warnings().await.is_empty());

    member(&contacts.alice, BOB, MembershipState::Join).await;
    contacts.alice.security.on_members_changed(room()).await;

    assert!(has(
        &contacts.warnings().await,
        IdentityWarningKindData::PinViolation
    ));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_a_shown_room_is_followed() {
    let contacts = Contacts::new().await;
    contacts.bob_resets().await;

    contacts.alice.security.on_members_changed(room()).await;
    assert!(contacts.warnings().await.is_empty());

    contacts.shown().await;
    contacts
        .alice
        .security
        .follow_identities_while_shown(room(), false);
    contacts.acknowledged().await;
    contacts.alice.security.on_members_changed(room()).await;

    assert!(!contacts.warnings().await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_second_view_of_a_shown_room_leaves_its_list_alone() {
    let contacts = Contacts::new().await;
    contacts.bob_resets().await;
    contacts.shown().await;
    assert!(!contacts.warnings().await.is_empty());

    contacts
        .alice
        .security
        .follow_identities_while_shown(room(), true);

    assert!(!contacts.warnings().await.is_empty());
    drop(contacts.server);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn showing_a_room_again_drops_the_list_of_the_last_visit() {
    let contacts = Contacts::new().await;
    contacts.bob_resets().await;
    contacts.shown().await;
    contacts
        .alice
        .security
        .follow_identities_while_shown(room(), false);
    contacts.acknowledged().await;

    contacts.shown().await;

    assert!(contacts.warnings().await.is_empty());
    drop(contacts.server);
}

fn wire_name(code: VerificationCancelCodeData) -> Option<String> {
    serde_json::to_string(&code).ok()
}

fn wire(name: &str) -> Option<String> {
    Some(format!("\"{name}\""))
}

#[test]
fn maps_sas_mismatch_and_user_cancel_codes() {
    let mapped = |code| wire_name(cancel_code_data(&code));
    assert_eq!(mapped(CancelCode::MismatchedSas), wire("mismatchedSas"));
    assert_eq!(mapped(CancelCode::User), wire("user"));
    assert_eq!(mapped(CancelCode::Timeout), wire("timeout"));
}

#[test]
fn shows_an_unreported_mismatch_we_sent_as_a_key_mismatch() {
    let mapped = |by_us, reported| {
        wire_name(our_cancel_code_data(
            &CancelCode::MismatchedSas,
            by_us,
            reported,
        ))
    };
    assert_eq!(mapped(true, false), wire("keyMismatch"));
    assert_eq!(mapped(true, true), wire("mismatchedSas"));
    assert_eq!(mapped(false, false), wire("mismatchedSas"));
}

#[test]
fn maps_unknown_cancel_codes_to_other() {
    let custom = CancelCode::from("org.example.custom");
    assert_eq!(wire_name(cancel_code_data(&custom)), wire("other"));
}

const ROOM_KEYS: &str = "/room_keys/keys";

fn answer_room_keys(server: &TestServer, route: Route) {
    server.state().failures.push((ROOM_KEYS, route));
}

/// Three messages from the first device, whose backup holds their key from
/// the start, and the second device with a copy of that key beginning at the
/// last one, which the second device can open the backup of.
struct LaterCopy {
    second: Account,
    /// The messages in order, by message index.
    messages: Vec<Raw<EncryptedEvent>>,
    session_id: String,
    backed_up: Value,
}

impl LaterCopy {
    async fn new(server: &TestServer) -> Self {
        let first = Account::new(server, ALICE, "FIRST").await;
        let created = first.security.create_backup().await;
        assert!(created.is_ok(), "{created:?}");
        first.device.send_room_key(ALICE, room()).await;
        let mut messages = Vec::new();
        for _ in 0..3 {
            messages.push(encrypted_message(&first).await);
        }
        let Some((key, _)) = wanted_key_of(room(), &messages[0]) else {
            panic!("not a megolm event");
        };
        let session_id = key.1;
        answer_room_keys(server, Route::ok(json!({ "count": 1, "etag": "1" })));
        let uploaded = first.security.upload_room_keys().await;
        assert!(uploaded.is_ok(), "{uploaded:?}");
        let backed_up = uploaded_session(server, &session_id);

        let second = Account::new(server, ALICE, "SECOND").await;
        let machine = first.device.driver.machine();
        let session = machine
            .store()
            .get_inbound_group_session(room(), &session_id)
            .await;
        let Ok(Some(session)) = session else {
            panic!("the first device lost its session: {session:?}");
        };
        let later_copy = session.export_at_index(2).await;
        let imported = second
            .device
            .driver
            .machine()
            .store()
            .import_room_keys(vec![later_copy], None, |_, _| {})
            .await;
        assert!(imported.is_ok(), "{imported:?}");
        let keys = machine.store().load_backup_keys().await;
        let Ok(BackupKeys {
            decryption_key: Some(key),
            ..
        }) = keys
        else {
            panic!("the first device has no backup key: {keys:?}");
        };
        drop(machine);
        let enabled = second
            .security
            .enable_backup_with_key(&key.to_base64())
            .await;
        assert!(matches!(enabled, Ok(true)), "{enabled:?}");
        Self {
            second,
            messages,
            session_id,
            backed_up,
        }
    }

    async fn first_known_index(&self) -> u32 {
        let session = self
            .second
            .device
            .driver
            .machine()
            .store()
            .get_inbound_group_session(room(), &self.session_id)
            .await;
        match session {
            Ok(Some(session)) => session.first_known_index(),
            other => panic!("no session: {other:?}"),
        }
    }

    async fn wanted_by(&self, message_index: usize) {
        let security = &self.second.security;
        security.request_room_keys(
            room(),
            &self.messages[message_index..=message_index],
            KeyRequest::History,
        );
        while security.download_next_room_key().await {}
    }
}

async fn encrypted_message(account: &Account) -> Raw<EncryptedEvent> {
    let machine = account.device.driver.machine();
    let content = Raw::new(&json!({ "msgtype": "m.text", "body": "secret" }));
    let Ok(content) = content else {
        panic!("{content:?}");
    };
    let encrypted = machine
        .encrypt_room_event_raw(room(), "m.room.message", &content.cast_unchecked())
        .await;
    let Ok(encrypted) = encrypted else {
        panic!("encrypting failed: {encrypted:?}");
    };
    let event = json!({
        "type": "m.room.encrypted",
        "event_id": "$encrypted",
        "sender": ALICE,
        "origin_server_ts": 1,
        "room_id": room(),
        "content": encrypted.content,
    });
    match Raw::new(&event) {
        Ok(raw) => raw.cast_unchecked(),
        Err(error) => panic!("{error}"),
    }
}

fn uploaded_session(server: &TestServer, session_id: &str) -> Value {
    let state = server.state();
    let upload = state
        .requests
        .iter()
        .find(|(line, _)| line.starts_with("PUT") && line.contains(ROOM_KEYS));
    let Some((_, body)) = upload else {
        panic!("nothing was backed up");
    };
    body["rooms"][room().as_str()]["sessions"][session_id].clone()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_from_before_the_known_part_of_a_session_gets_the_backed_up_copy() {
    let server = TestServer::start().await;
    let copy = LaterCopy::new(&server).await;
    assert_eq!(copy.first_known_index().await, 2);
    answer_room_keys(&server, Route::ok(copy.backed_up.clone()));

    copy.wanted_by(0).await;

    assert_eq!(copy.first_known_index().await, 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_earliest_message_of_a_batch_decides_about_its_key() {
    let server = TestServer::start().await;
    let copy = LaterCopy::new(&server).await;
    answer_room_keys(&server, Route::ok(copy.backed_up.clone()));
    let security = &copy.second.security;
    let mut chances = security.decryption_chances();
    security.want_room_key(room(), &copy.messages[2]);
    security.want_room_key(room(), &copy.messages[0]);
    security.want_room_key(room(), &copy.messages[1]);

    let asking = async {
        tokio::join!(
            security.keep_asking_for_new_events(),
            security.keep_downloading_room_keys()
        )
    };
    tokio::select! {
        _ = asking => panic!("the wanted keys ended"),
        changed = chances.changed() => assert!(changed.is_ok()),
    }

    assert_eq!(copy.first_known_index().await, 0);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_batch_refused_after_another_process_took_over_is_saved_without_asking_again() {
    let server = TestServer::start().await;
    let copy = LaterCopy::new(&server).await;
    let sessions = json!({ "sessions": { copy.session_id.as_str(): copy.backed_up } });
    answer_room_keys(&server, Route::ok(sessions));
    let saving = pause::arm("crypto.backup.import");
    let asked_before = server.requests.count(ROOM_KEYS);

    let (taken_in, ()) = tokio::join!(
        copy.second.security.download_room_keys(room().as_str()),
        async {
            saving.until_arrived().await;
            copy.second.device.driver.lose_turn();
            saving.release();
        }
    );

    assert!(matches!(taken_in, Ok(Some(1))), "{taken_in:?}");
    assert_eq!(server.requests.count(ROOM_KEYS) - asked_before, 1);
    assert_eq!(copy.first_known_index().await, 0);
}

impl LaterCopy {
    /// The second device moves on to the version that replaced its backup.
    async fn backup_replaced(&self, server: &TestServer) {
        let machine = self.second.device.driver.machine();
        let keys = machine.store().load_backup_keys().await;
        let Ok(BackupKeys {
            decryption_key: Some(key),
            ..
        }) = keys
        else {
            panic!("the second device has no backup key: {keys:?}");
        };
        drop(machine);
        server.state().backup = Some(second_version_of(&key));
        let enabled = self
            .second
            .security
            .enable_backup_with_key(&key.to_base64())
            .await;
        assert!(matches!(enabled, Ok(true)), "{enabled:?}");
    }
}

fn uploaded_to_version(server: &TestServer, version: &str, session_id: &str) -> bool {
    let version = format!("version={version}");
    server.state().requests.iter().any(|(line, body)| {
        line.starts_with("PUT")
            && line.contains(ROOM_KEYS)
            && line.contains(&version)
            && !body["rooms"][room().as_str()]["sessions"][session_id].is_null()
    })
}

/// The answer of the replaced backup says nothing of what the new one holds.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_key_that_arrives_from_a_backup_replaced_meanwhile_is_uploaded_to_the_new_one() {
    let server = TestServer::start().await;
    let copy = LaterCopy::new(&server).await;
    let sessions = json!({ "sessions": { copy.session_id.as_str(): copy.backed_up } });
    answer_room_keys(&server, Route::ok(sessions));
    let downloaded = pause::arm("crypto.backup.downloaded");

    let (taken_in, ()) = tokio::join!(
        copy.second.security.download_room_keys(room().as_str()),
        async {
            downloaded.until_arrived().await;
            copy.backup_replaced(&server).await;
            downloaded.release();
        }
    );

    assert!(matches!(taken_in, Ok(Some(1))), "{taken_in:?}");
    assert_eq!(copy.first_known_index().await, 0);
    answer_room_keys(&server, Route::ok(json!({ "count": 1, "etag": "2" })));
    let uploaded = copy.second.security.upload_room_keys().await;
    assert!(uploaded.is_ok(), "{uploaded:?}");
    assert!(uploaded_to_version(&server, "2", &copy.session_id));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_keys_of_a_big_room_are_told_of_batch_by_batch() {
    let server = TestServer::start().await;
    let copy = LaterCopy::new(&server).await;
    let mut sessions: serde_json::Map<String, Value> = (0..ROOM_KEYS_PER_IMPORT)
        .map(|session| (format!("unusable{session}"), json!({ "session_data": {} })))
        .collect();
    sessions.insert(copy.session_id.clone(), copy.backed_up.clone());
    answer_room_keys(&server, Route::ok(json!({ "sessions": sessions })));
    let mut batches = Vec::new();

    let taken_in = copy
        .second
        .security
        .stream_room_keys(room(), |imported| batches.push(imported.usable))
        .await;

    assert!(matches!(taken_in, Ok(true)), "{taken_in:?}");
    assert_eq!(batches.len(), 2);
    assert_eq!(
        batches.into_iter().flatten().collect::<BTreeSet<_>>(),
        BTreeSet::from([copy.session_id.clone()])
    );
}

/// The answer is far more than what waits between reading, parsing and
/// importing, so the reading would stop for good if nothing let go of the
/// batches once the import gives up.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_store_error_partway_through_a_big_room_keeps_the_batches_before_it() {
    let server = TestServer::start().await;
    let copy = LaterCopy::new(&server).await;
    let mut sessions = serde_json::Map::new();
    sessions.insert(copy.session_id.clone(), copy.backed_up.clone());
    let padding = "x".repeat(500);
    for filler in 0..ROOM_KEYS_PER_IMPORT * 20 {
        let unusable = json!({ "session_data": {}, "padding": padding });
        sessions.insert(format!("~{filler:05}"), unusable);
    }
    answer_room_keys(&server, Route::ok(json!({ "sessions": sessions })));
    let dir = copy.second.device.dir.clone();
    let mut batches = 0;

    let interrupted = copy
        .second
        .security
        .stream_room_keys(room(), |_| {
            batches += 1;
            if batches == 1 {
                rename_lease_table(&dir, "lease_locks", "lease_locks_away");
            }
        })
        .await;

    assert!(
        matches!(
            interrupted,
            Err(SecurityError::Crypto(CryptoError::Store(_)))
        ),
        "{interrupted:?}"
    );
    assert_eq!(batches, 1);
    assert!(!copy.second.device.driver.lost_turn());
    rename_lease_table(&dir, "lease_locks_away", "lease_locks");
    assert_eq!(copy.first_known_index().await, 0);
    let asked_before = server.requests.count(ROOM_KEYS);
    let usable = json!({ "sessions": { copy.session_id.as_str(): copy.backed_up } });
    answer_room_keys(&server, Route::ok(usable));

    let next = copy
        .second
        .security
        .download_room_keys(room().as_str())
        .await;

    assert!(matches!(next, Ok(Some(0))), "{next:?}");
    assert_eq!(server.requests.count(ROOM_KEYS) - asked_before, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_that_failed_to_download_is_asked_for_when_the_connection_is_back() {
    let server = TestServer::start().await;
    let copy = LaterCopy::new(&server).await;
    answer_room_keys(&server, refused());
    copy.wanted_by(0).await;
    assert_eq!(copy.first_known_index().await, 2);
    answer_room_keys(&server, Route::ok(copy.backed_up.clone()));
    let security = &copy.second.security;
    let mut chances = security.decryption_chances();
    let (recovered, recoveries) = tokio::sync::watch::channel(0);

    recovered.send_replace(1);

    let following = async {
        tokio::join!(
            security.follow_recovery_state(recoveries),
            security.keep_downloading_room_keys()
        )
    };
    tokio::select! {
        _ = following => panic!("the following ended"),
        changed = chances.changed() => assert!(changed.is_ok()),
    }
    assert_eq!(copy.first_known_index().await, 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_within_the_known_part_of_a_session_costs_no_request() {
    let server = TestServer::start().await;
    let copy = LaterCopy::new(&server).await;
    let asked_before = server.requests.count(ROOM_KEYS);

    copy.wanted_by(2).await;

    assert_eq!(server.requests.count(ROOM_KEYS), asked_before);
}

fn second_version_of(key: &BackupDecryptionKey) -> Value {
    let mut backup = backup_of(key);
    backup["version"] = json!("2");
    backup
}

fn wrong_version() -> Route {
    Route::with_status(
        "403 Forbidden",
        json!({
            "errcode": "M_WRONG_ROOM_KEYS_VERSION",
            "error": "Wrong backup version.",
            "current_version": "2",
        }),
    )
}

/// The second device is using a backup when an upload tells it that `next`
/// replaced that one, which nobody pushes to it.
async fn finding_the_backup_replaced(
    server: &TestServer,
    second: &Account,
    used: &BackupDecryptionKey,
    next: Value,
) {
    server.state().backup = Some(backup_of(used));
    let enabled = second
        .security
        .enable_backup_with_key(&used.to_base64())
        .await;
    assert!(matches!(enabled, Ok(true)), "{enabled:?}");
    second.device.send_room_key(ALICE, room()).await;
    server.state().backup = Some(next);
    answer_room_keys(server, wrong_version());

    let uploaded = second.security.upload_room_keys().await;

    assert!(uploaded.is_err(), "{uploaded:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_key_of_a_replaced_backup_does_not_stop_the_device_from_asking() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = verified_second_device(&server, &first).await;
    let (old, new) = (BackupDecryptionKey::new(), BackupDecryptionKey::new());
    let saved = first
        .device
        .driver
        .machine()
        .backup_machine()
        .save_decryption_key(Some(new.clone()), Some("2".to_owned()))
        .await;
    assert!(saved.is_ok(), "{saved:?}");

    finding_the_backup_replaced(&server, &second, &old, second_version_of(&new)).await;
    assert_eq!(second.backup_state().await, KeyBackupStateData::MissingKey);
    let sent = second.device.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    assert!(secret_requests(&server) > 0);

    first.synced().await;
    let established = first
        .device
        .outgoing
        .establish_sessions([user_id!("@alice:localhost")].into_iter())
        .await;
    assert!(established.is_ok(), "{established:?}");
    first.synced().await;
    let sent = first.device.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    second.synced().await;

    assert_eq!(second.backup_state().await, KeyBackupStateData::Active);
    let keys = second
        .device
        .driver
        .machine()
        .store()
        .load_backup_keys()
        .await;
    assert!(keys.is_ok_and(|keys| keys.backup_version.as_deref() == Some("2")));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_stored_key_that_opens_the_new_version_needs_nobody_to_answer() {
    let server = TestServer::start().await;
    let first = Account::new(&server, ALICE, "FIRST").await;
    let second = verified_second_device(&server, &first).await;
    let key = BackupDecryptionKey::new();

    finding_the_backup_replaced(&server, &second, &key, second_version_of(&key)).await;

    assert_eq!(second.backup_state().await, KeyBackupStateData::Active);
    let sent = second.device.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(secret_requests(&server), 0);
}

/// The queue asks through the same requests, so that this goes for its
/// queries as well.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_query_of_own_keys_gets_the_status_looked_at() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "FIRST").await;
    let own_user = alice.device.driver.machine().user_id().to_owned();

    let queried = alice
        .security
        .outgoing()
        .query_users(std::iter::once(&*own_user))
        .await;

    assert!(queried.is_ok(), "{queried:?}");
    alice.security.until_own_keys_queried().await;
}

const ENCRYPTION_STATE: &str = "/state/m.room.encryption";
const SENT_MESSAGE: &str = "/send/m.room.message";

pub(super) fn machine_messages_of(device: &TestDevice) -> Arc<dyn RoomEvents> {
    Arc::new(MachineMessages::new(
        device.net.clone(),
        Arc::new(device.state.clone()),
        Arc::default(),
    ))
}

async fn sent_verification_request(account: &Account) -> Result<OwnedEventId, CryptoError> {
    machine_messages_of(&account.device)
        .send_verification_request(
            &account.device.outgoing,
            room(),
            MessageType::text_plain("verification"),
        )
        .await
}

fn no_such_state() -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_NOT_FOUND", "error": "Event not found." }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn unreadable_encryption_state_sends_nothing() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "FIRST").await;
    server.state().failures.push((
        ENCRYPTION_STATE,
        Route::ok(json!({ "rotation_period_ms": 1 })),
    ));

    let sent = sent_verification_request(&alice).await;

    assert!(matches!(sent, Err(CryptoError::Json(_))), "{sent:?}");
    assert_eq!(server.requests.count(SENT_MESSAGE), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_known_encrypted_room_stays_encrypted_when_the_server_forgets() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "FIRST").await;
    alice.stored_room(true).await;
    server
        .state()
        .failures
        .push((ENCRYPTION_STATE, no_such_state()));

    let sent = sent_verification_request(&alice).await;

    assert!(
        matches!(sent, Err(CryptoError::RoomEncryptionLost(_))),
        "{sent:?}"
    );
    assert_eq!(server.requests.count(SENT_MESSAGE), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_without_encryption_gets_its_message_as_it_is() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "FIRST").await;
    alice.stored_room(false).await;
    server
        .state()
        .failures
        .push((ENCRYPTION_STATE, no_such_state()));
    server
        .state()
        .failures
        .push((SENT_MESSAGE, Route::ok(json!({ "event_id": "$sent" }))));

    let sent = sent_verification_request(&alice).await;

    assert!(sent.is_ok(), "{sent:?}");
    assert_eq!(server.requests.count(SENT_MESSAGE), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn every_room_and_user_changed_before_the_reader_comes_by_reaches_it() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "FIRST").await;
    let security = &alice.security;
    let mut warnings = security.identity_warning_changes();
    let mut identities = security.identity_changes();
    let (first_room, second_room) = (room_id!("!a:localhost"), room_id!("!b:localhost"));
    let warning = |user: &str| IdentityWarningData {
        user_id: user.to_owned(),
        display_name: user.to_owned(),
        kind: IdentityWarningKindData::PinViolation,
    };
    let (bob, carol, alice_id) = (
        user_id!("@bob:localhost"),
        user_id!("@carol:localhost"),
        user_id!("@alice:localhost"),
    );

    security.warnings.publish(first_room, vec![warning(BOB)]);
    security
        .warnings
        .publish(second_room, vec![warning("@carol:localhost")]);
    security.note_identity_changes(vec![bob.to_owned()], alice_id);
    security.note_identity_changes(vec![carol.to_owned(), alice_id.to_owned()], alice_id);
    security.note_identity_changes(vec![bob.to_owned()], alice_id);

    assert!(warnings.changed().await.is_ok());
    let rooms: Vec<_> = security
        .take_identity_warning_changes()
        .into_iter()
        .map(|list| (list.room_id, list.warnings.len()))
        .collect();
    assert_eq!(
        rooms,
        [(first_room.to_string(), 1), (second_room.to_string(), 1),]
    );
    assert!(identities.changed().await.is_ok());
    assert_eq!(
        security.take_identity_changes(),
        Some(IdentitiesChanged {
            user_ids: vec![bob.to_owned(), carol.to_owned(), alice_id.to_owned()],
            own_identity_changed: true,
        })
    );
    assert!(security.take_identity_warning_changes().is_empty());
    assert_eq!(security.take_identity_changes(), None);
}

fn room_keys_to_back_up_are_indexed(account: &Account) -> bool {
    let database = account.device.dir.join(meteor_crypto_store::DATABASE_NAME);
    let indexed = rusqlite::Connection::open(database).and_then(|connection| {
        connection.query_row(
            "SELECT EXISTS (
                 SELECT 1 FROM sqlite_master
                 WHERE type = 'index' AND name = 'inbound_group_session_not_backed_up_idx'
             )",
            (),
            |row| row.get(0),
        )
    });
    match indexed {
        Ok(indexed) => indexed,
        Err(error) => panic!("{error}"),
    }
}

/// The index is made by the one that looks for room keys to back up, which
/// without a backup nobody does.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_room_keys_to_back_up_get_their_index_with_the_first_look_for_them() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "FIRST").await;
    let uploaded = alice.security.upload_room_keys().await;
    assert!(uploaded.is_ok(), "{uploaded:?}");
    assert!(!room_keys_to_back_up_are_indexed(&alice));

    let created = alice.security.create_backup().await;
    assert!(created.is_ok(), "{created:?}");
    alice.device.send_room_key(ALICE, room()).await;
    answer_room_keys(&server, Route::ok(json!({ "count": 1, "etag": "1" })));
    let uploaded = alice.security.upload_room_keys().await;
    assert!(uploaded.is_ok(), "{uploaded:?}");

    assert!(room_keys_to_back_up_are_indexed(&alice));
    let machine = alice.device.driver.machine();
    let counts = machine.store().inbound_group_session_counts(None).await;
    assert!(
        matches!(&counts, Ok(counts) if counts.total > 0 && counts.backed_up == counts.total),
        "{counts:?}"
    );
}

/// Nothing that parses the event takes one naming two types, so it is not
/// acted on as the second.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_to_device_event_under_a_repeated_type_asks_for_nothing() {
    let server = TestServer::start().await;
    let account = Account::new(&server, ALICE, "ALICE").await;
    let wire = |event: &str| match serde_json::value::RawValue::from_string(event.to_owned()) {
        Ok(json) => matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent::PlainText(
            Raw::from_json(json),
        ),
        Err(error) => panic!("{error}"),
    };
    let content = r#""content":{"action":"request","name":"m.megolm_backup.v1"}"#;

    let repeated = format!(r#"{{"type":"com.example.other","type":"m.secret.request",{content}}}"#);
    account
        .security
        .on_to_device_events(&[wire(&repeated)])
        .await;
    let asked = account.security.backup_key_requested().now_or_never();
    assert!(asked.is_none());

    let once = format!(r#"{{"type":"m.secret.request",{content}}}"#);
    account.security.on_to_device_events(&[wire(&once)]).await;
    let asked = account.security.backup_key_requested().now_or_never();
    assert!(asked.is_some());
}
