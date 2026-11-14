use super::{
    HoldBack, RoomMembersChange, changes_key_recipients,
    test_server::{ALICE, BOB, TestDevice, TestServer, owned_user},
};
use matrix_sdk_crypto::EncryptionSettings;
use ruma::{OwnedUserId, RoomId, room_id, serde::Raw};
use serde_json::json;
use std::collections::BTreeSet;

fn users(names: &[&str]) -> BTreeSet<OwnedUserId> {
    names.iter().map(|name| owned_user(name)).collect()
}

async fn tracked(device: &TestDevice) -> BTreeSet<OwnedUserId> {
    match device.driver.machine().tracked_users().await {
        Ok(users) => users.into_iter().collect(),
        Err(error) => panic!("{error}"),
    }
}

async fn follow(device: &TestDevice, change: RoomMembersChange<'_>) {
    let followed = device.driver.follow_room_members(change).await;
    assert!(followed.is_ok(), "{followed:?}");
}

async fn dirty(device: &TestDevice) -> BTreeSet<OwnedUserId> {
    let machine = device.driver.machine();
    match machine.store().load_tracked_users().await {
        Ok(users) => users
            .into_iter()
            .filter(|user| user.dirty)
            .map(|user| user.user_id)
            .collect(),
        Err(error) => panic!("{error}"),
    }
}

async fn refresh(device: &TestDevice, names: &[&str]) {
    let refreshed = device.driver.refresh_devices_of(&users(names)).await;
    assert!(refreshed.is_ok(), "{refreshed:?}");
}

async fn pending_sent(device: &TestDevice) {
    let sent = device.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
}

async fn device_count(device: &TestDevice, user: &str) -> usize {
    let machine = device.driver.machine();
    match machine.get_user_devices(&owned_user(user), None).await {
        Ok(devices) => devices.devices().count(),
        Err(error) => panic!("{error}"),
    }
}

fn room() -> &'static RoomId {
    room_id!("!room:localhost")
}

async fn encrypted_for(device: &TestDevice, names: &[&str]) {
    let Ok(content) = Raw::new(&json!({ "msgtype": "m.text", "body": "hi" })) else {
        panic!("the content doesn't serialize");
    };
    let encrypted = device
        .outgoing
        .encrypt_for(
            room(),
            &users(names),
            EncryptionSettings::default(),
            HoldBack::EveryChangedIdentity,
            "m.room.message",
            &content.cast_unchecked(),
        )
        .await;
    assert!(encrypted.is_ok(), "{encrypted:?}");
}

/// Alice looked Bob up while he had no device, which is all she knows.
async fn followed_before_bob_had_a_device(server: &TestServer) -> TestDevice {
    let alice = TestDevice::new(server, ALICE, "ALICE").await;
    let bob = users(&[BOB]);
    follow(
        &alice,
        RoomMembersChange {
            is_encrypted: true,
            was_encrypted: true,
            changed: &bob,
            active: &bob,
        },
    )
    .await;
    pending_sent(&alice).await;
    assert_eq!(dirty(&alice).await, users(&[]));
    alice
}

async fn bob_with_a_device(server: &TestServer) -> TestDevice {
    let bob = TestDevice::new(server, BOB, "BOB").await;
    pending_sent(&bob).await;
    bob
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn following_alone_leaves_a_followed_user_as_last_looked_up() {
    let server = TestServer::start().await;
    let alice = followed_before_bob_had_a_device(&server).await;
    let _bob = bob_with_a_device(&server).await;
    let bob = users(&[BOB]);

    follow(
        &alice,
        RoomMembersChange {
            is_encrypted: true,
            was_encrypted: true,
            changed: &bob,
            active: &bob,
        },
    )
    .await;

    assert_eq!(dirty(&alice).await, users(&[]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refresh_finds_the_devices_of_a_followed_user() {
    let server = TestServer::start().await;
    let alice = followed_before_bob_had_a_device(&server).await;
    let _bob = bob_with_a_device(&server).await;
    assert_eq!(device_count(&alice, BOB).await, 0);
    alice.driver.inner.wake.notified().await;

    refresh(&alice, &[BOB]).await;
    assert_eq!(dirty(&alice).await, users(&[BOB]));
    alice.driver.inner.wake.notified().await;
    pending_sent(&alice).await;

    assert_eq!(device_count(&alice, BOB).await, 1);
    assert_eq!(dirty(&alice).await, users(&[]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sending_after_a_refresh_looks_up_first_and_only_once() {
    let server = TestServer::start().await;
    let alice = followed_before_bob_had_a_device(&server).await;
    let _bob = bob_with_a_device(&server).await;
    refresh(&alice, &[BOB]).await;

    let queries = server.requests.count("/keys/query");
    encrypted_for(&alice, &[BOB]).await;
    assert_eq!(server.requests.count("/keys/query"), queries + 1);
    assert_eq!(device_count(&alice, BOB).await, 1);

    pending_sent(&alice).await;
    let queries = server.requests.count("/keys/query");
    encrypted_for(&alice, &[BOB]).await;
    encrypted_for(&alice, &[BOB]).await;
    assert_eq!(server.requests.count("/keys/query"), queries);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refresh_leaves_the_user_themselves_out() {
    let server = TestServer::start().await;
    let alice = followed_before_bob_had_a_device(&server).await;
    alice
        .driver
        .machine()
        .update_tracked_users([owned_user(ALICE).as_ref()])
        .await
        .unwrap_or_else(|error| panic!("{error}"));
    pending_sent(&alice).await;

    refresh(&alice, &[ALICE]).await;

    assert_eq!(dirty(&alice).await, users(&[]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refresh_is_no_sync_to_the_rest_of_the_machine() {
    let server = TestServer::start().await;
    let alice = followed_before_bob_had_a_device(&server).await;
    let mut sync = alice.e2ee_sync().await;
    let round = sync.round().await;
    assert!(round.is_ok(), "{round:?}");
    pending_sent(&alice).await;
    let machine = alice.driver.machine();
    let token = machine.store().next_batch_token().await;
    let uploaded = server.state().one_time_key_count(ALICE, "ALICE");

    refresh(&alice, &[BOB]).await;
    pending_sent(&alice).await;

    let token_after = machine.store().next_batch_token().await;
    assert_eq!(format!("{token_after:?}"), format!("{token:?}"));
    assert_eq!(server.state().one_time_key_count(ALICE, "ALICE"), uploaded);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn members_of_an_unencrypted_room_are_not_followed() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let members = users(&[BOB]);

    follow(
        &alice,
        RoomMembersChange {
            is_encrypted: false,
            was_encrypted: false,
            changed: &members,
            active: &members,
        },
    )
    .await;

    assert_eq!(tracked(&alice).await, users(&[]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn new_members_get_their_keys_fetched_right_away() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;

    follow(
        &alice,
        RoomMembersChange {
            is_encrypted: true,
            was_encrypted: true,
            changed: &users(&[BOB]),
            active: &users(&[BOB]),
        },
    )
    .await;

    alice.driver.inner.wake.notified().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_the_changed_members_of_an_encrypted_room_count() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;

    follow(
        &alice,
        RoomMembersChange {
            is_encrypted: true,
            was_encrypted: true,
            changed: &users(&[BOB]),
            active: &users(&[BOB, "@carol:localhost"]),
        },
    )
    .await;

    assert_eq!(tracked(&alice).await, users(&[BOB]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_turning_encrypted_brings_in_all_its_members() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;

    follow(
        &alice,
        RoomMembersChange {
            is_encrypted: true,
            was_encrypted: false,
            changed: &users(&["@dan:localhost"]),
            active: &users(&[BOB, "@carol:localhost"]),
        },
    )
    .await;

    assert_eq!(
        tracked(&alice).await,
        users(&[BOB, "@carol:localhost", "@dan:localhost"])
    );
}

#[test]
fn only_a_change_of_who_gets_the_key_ends_it() {
    use ruma::events::room::member::MembershipState::{Ban, Invite, Join, Knock, Leave};
    let cases = [
        (Some(Join), Leave, true),
        (Some(Join), Ban, true),
        (Some(Invite), Leave, true),
        (Some(Leave), Join, true),
        (Some(Leave), Invite, true),
        (Some(Knock), Join, true),
        (None, Join, true),
        (None, Leave, true),
        (Some(Join), Join, false),
        (Some(Invite), Join, false),
        (Some(Leave), Ban, false),
        (Some(Leave), Knock, false),
    ];
    for (before, now, needed) in cases {
        assert_eq!(
            changes_key_recipients(before.as_ref(), &now),
            needed,
            "{before:?} {now}"
        );
    }
}
