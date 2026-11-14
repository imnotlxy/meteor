//! Olm to-device messages of the account's own making between real devices
//! on the test homeserver: they go to, and count from, devices their owner
//! cross-signed, and those of users without cross-signing as unverified, but
//! no device its owner could have cross-signed and didn't.

use super::{
    KeyTrust, Round, key_trust,
    security::Security,
    security_tests::{Account, machine_messages_of},
    test_server::{ALICE, BOB, TestDevice, TestServer, owned_device, owned_user},
};
use crate::accounts::AccountTasks;
use crate::ops::calls_media::vouched_key;
use crate::rtc::{KeyMessage, KeySender, MediaKey, RTC_ENCRYPTION_KEY, ReceivedKey, key_content};
use matrix_sdk_common::deserialized_responses::{
    AlgorithmInfo, DeviceLinkProblem, EncryptionInfo, ProcessedToDeviceEvent, VerificationLevel,
    VerificationState,
};
use matrix_sdk_crypto::CollectStrategy;
use ruma::{
    OwnedDeviceId, TransactionId, api::client::to_device::send_event_to_device,
    events::AnyToDeviceEventContent, room_id, serde::Raw, to_device::DeviceIdOrAllDevices,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};

const CAROL: &str = "@carol:localhost";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

/// A device without cross-signing of its own: one of a user who never set it
/// up, or one its owner never signed.
async fn unsigned(server: &TestServer, user: &str, device: &str) -> (TestDevice, Arc<Security>) {
    let device = TestDevice::new(server, user, device).await;
    must(device.driver.upload_device_keys(&device.net).await);
    let security = Security::new(
        device.driver.clone(),
        device.net.clone(),
        Arc::new(device.state.clone()),
        AccountTasks::new(),
        machine_messages_of(&device),
    );
    (device, security)
}

fn media_key(index: u8) -> MediaKey {
    must(MediaKey::generate(index))
}

fn key_message(device: &str) -> Value {
    key_content(room_id!("!call:localhost"), "member", device, &media_key(3))
}

async fn send(
    security: &Security,
    to: &[(&str, &str)],
    content: &Value,
) -> BTreeSet<(String, String)> {
    let devices = to
        .iter()
        .map(|(user, device)| (owned_user(user), owned_device(device)))
        .collect();
    let reached = must(
        security
            .send_encrypted_to_devices(RTC_ENCRYPTION_KEY, content, &devices)
            .await,
    );
    reached
        .into_iter()
        .map(|(user, device)| (user.to_string(), device.to_string()))
        .collect()
}

/// What one round of the e2ee connection brings `device`.
async fn received(device: &TestDevice) -> Vec<ProcessedToDeviceEvent> {
    let mut sync = device.e2ee_sync().await;
    match must(sync.round().await) {
        Round::Applied(changes) => changes.to_device_events,
        other => panic!("the round was not applied: {other:?}"),
    }
}

#[derive(Deserialize)]
struct Event {
    #[serde(rename = "type")]
    event_type: String,
    content: Value,
}

/// The one decrypted media key message among `events`.
fn decrypted_key(events: &[ProcessedToDeviceEvent]) -> (EncryptionInfo, KeyMessage) {
    let mut keys = events.iter().filter_map(|event| match event {
        ProcessedToDeviceEvent::Decrypted {
            raw,
            encryption_info,
        } => {
            let event: Event = raw.deserialize_as_unchecked().ok()?;
            let message = KeyMessage::parse(&event.event_type, &event.content)?;
            Some((encryption_info.clone(), message))
        }
        _ => None,
    });
    match (keys.next(), keys.next()) {
        (Some(key), None) => key,
        other => panic!("not one key message: {other:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_from_a_cross_signed_device_counts_as_from_that_device() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;

    let reached = send(&alice.security, &[(BOB, "BOB")], &key_message("ALICE")).await;
    assert_eq!(
        reached,
        BTreeSet::from([(BOB.to_owned(), "BOB".to_owned())])
    );

    let (info, message) = decrypted_key(&received(&bob.device).await);
    let sender = must(vouched_key(&bob.security, &info, message.clone()).await);
    assert_eq!(
        sender,
        Some(ReceivedKey {
            sender: KeySender {
                user_id: owned_user(ALICE),
                device_id: "ALICE".to_owned(),
            },
            member_id: message.member_id,
            key: message.key,
            unverified: false,
        })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_that_claims_another_is_told_from_the_one_olm_vouches_for() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;

    send(&alice.security, &[(BOB, "BOB")], &key_message("PHONE")).await;

    let (info, message) = decrypted_key(&received(&bob.device).await);
    let device = must(
        bob.security
            .trusted_sender(&info, message.claimed_device_id.as_deref().map(Into::into))
            .await,
    );
    assert_eq!(
        device,
        Some((OwnedDeviceId::from("ALICE"), KeyTrust::CrossSigned))
    );
    let sender = must(vouched_key(&bob.security, &info, message.clone()).await);
    assert_eq!(sender, None);
}

/// Sends `content` from `from` to Bob's device as a client would that sends
/// to any device, as Element's do.
async fn send_to_bob_from(from: &TestDevice, content: &Value) {
    must(
        from.outgoing
            .query_users([owned_user(BOB).as_ref()].into_iter())
            .await,
    );
    must(
        from.outgoing
            .establish_sessions([owned_user(BOB).as_ref()].into_iter())
            .await,
    );
    let guard = must(from.driver.guard().await);
    let Some(device) = must(
        guard
            .get_device(&owned_user(BOB), &owned_device("BOB"), None)
            .await,
    ) else {
        panic!("Bob's device is unknown");
    };
    let encrypted = must(
        device
            .encrypt_event_raw(RTC_ENCRYPTION_KEY, content, CollectStrategy::AllDevices)
            .await,
    );
    drop(guard);
    let messages = BTreeMap::from([(
        owned_user(BOB),
        BTreeMap::from([(
            DeviceIdOrAllDevices::DeviceId(owned_device("BOB")),
            encrypted.cast_unchecked::<AnyToDeviceEventContent>(),
        )]),
    )]);
    must(
        from.net
            .send(send_event_to_device::v3::Request::new_raw(
                "m.room.encrypted".into(),
                TransactionId::new(),
                messages,
            ))
            .await,
    );
}

#[test]
fn only_a_device_its_owner_could_have_signed_and_did_not_is_untrusted() {
    assert_eq!(key_trust(true, true), Some(KeyTrust::CrossSigned));
    assert_eq!(key_trust(false, false), Some(KeyTrust::Unverified));
    assert_eq!(key_trust(false, true), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_from_a_user_without_cross_signing_counts_as_unverified() {
    let server = TestServer::start().await;
    let (carol, _) = unsigned(&server, CAROL, "CAROL").await;
    let bob = Account::new(&server, BOB, "BOB").await;

    send_to_bob_from(&carol, &key_message("CAROL")).await;

    let (info, message) = decrypted_key(&received(&bob.device).await);
    assert_eq!(info.sender, owned_user(CAROL));
    let sender = must(vouched_key(&bob.security, &info, message.clone()).await);
    assert_eq!(
        sender,
        Some(ReceivedKey {
            sender: KeySender {
                user_id: owned_user(CAROL),
                device_id: "CAROL".to_owned(),
            },
            member_id: message.member_id,
            key: message.key,
            unverified: true,
        })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_from_a_device_its_owner_did_not_cross_sign_counts_for_nothing() {
    let server = TestServer::start().await;
    let _alice = Account::new(&server, ALICE, "ALICE").await;
    let (phone, _) = unsigned(&server, ALICE, "PHONE").await;
    let bob = Account::new(&server, BOB, "BOB").await;

    send_to_bob_from(&phone, &key_message("PHONE")).await;

    let (info, message) = decrypted_key(&received(&bob.device).await);
    assert_eq!(info.sender, owned_user(ALICE));
    let sender = must(vouched_key(&bob.security, &info, message.clone()).await);
    assert_eq!(sender, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_go_to_no_device_its_owner_could_have_cross_signed_and_did_not() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let (carol, _) = unsigned(&server, CAROL, "CAROL").await;
    let _phone = unsigned(&server, BOB, "PHONE").await;
    let bob = Account::new(&server, BOB, "BOB").await;

    let reached = send(
        &alice.security,
        &[(BOB, "BOB"), (BOB, "PHONE"), (CAROL, "CAROL")],
        &key_message("ALICE"),
    )
    .await;

    assert_eq!(
        reached,
        BTreeSet::from([
            (BOB.to_owned(), "BOB".to_owned()),
            (CAROL.to_owned(), "CAROL".to_owned()),
        ])
    );
    decrypted_key(&received(&bob.device).await);
    decrypted_key(&received(&carol).await);
    assert!(server.state().inbox(BOB, "PHONE").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_device_unknown_when_decrypting_counts_once_its_keys_show_it_cross_signed() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    send(&alice.security, &[(BOB, "BOB")], &key_message("ALICE")).await;
    let (mut info, message) = decrypted_key(&received(&bob.device).await);

    // As Olm tells of a sender whose keys the machine didn't have yet.
    info.sender_device = None;
    info.verification_state =
        VerificationState::Unverified(VerificationLevel::None(DeviceLinkProblem::MissingDevice));

    let claimed = message.claimed_device_id.as_deref().map(Into::into);
    let sender = must(bob.security.trusted_sender(&info, claimed).await);
    assert_eq!(
        sender,
        Some((OwnedDeviceId::from("ALICE"), KeyTrust::CrossSigned))
    );

    // Not when the cross-signed device it names has another key than the
    // message came under.
    let mut forged = info.clone();
    forged.algorithm_info = AlgorithmInfo::OlmV1Curve25519AesSha2 {
        curve25519_public_key_base64: bob
            .device
            .driver
            .machine()
            .identity_keys()
            .curve25519
            .to_base64(),
    };
    let sender = must(bob.security.trusted_sender(&forged, claimed).await);
    assert_eq!(sender, None);

    // Nor when the device it names is not cross-signed.
    let _phone = unsigned(&server, ALICE, "PHONE").await;
    let sender = must(
        bob.security
            .trusted_sender(&info, Some("PHONE".into()))
            .await,
    );
    assert_eq!(sender, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_go_to_no_device_a_membership_names_that_is_not_its_users_own() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let _bob = Account::new(&server, BOB, "BOB").await;
    let _phone = Account::new(&server, CAROL, "PHONE").await;

    // As a membership of Bob's in the clear that names Carol's device.
    let reached = send(&alice.security, &[(BOB, "PHONE")], &key_message("ALICE")).await;

    assert!(reached.is_empty());
    assert!(server.state().inbox(CAROL, "PHONE").is_empty());
    assert!(server.state().inbox(BOB, "BOB").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_membership_is_held_to_the_device_whose_session_it_is_under() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    let room = room_id!("!call:localhost");
    alice.device.send_room_key(BOB, room).await;
    received(&bob.device).await;
    let content = must(Raw::new(&json!({ "member": { "id": "member" } })));
    let encrypted = must(
        alice
            .device
            .driver
            .machine()
            .encrypt_room_event_raw(
                room,
                "org.matrix.msc4143.rtc.member",
                &content.cast_unchecked(),
            )
            .await,
    );
    let event = must(Raw::new(&json!({
        "type": "m.room.encrypted",
        "event_id": "$member",
        "sender": ALICE,
        "origin_server_ts": 1,
        "room_id": room,
        "content": encrypted.content,
    })));

    let sender = must(
        bob.security
            .megolm_sender(room, &event.cast_unchecked())
            .await,
    );

    assert_eq!(sender, (owned_user(ALICE), Some(owned_device("ALICE"))));
}
