use super::{
    RoomMembersChange, leaving_needs_a_new_room_key,
    test_server::{ALICE, BOB, TestDevice, TestServer, owned_user},
};
use matrix_sdk_crypto::EncryptionSettings;
use ruma::{
    OwnedUserId, events::room::member::OriginalSyncRoomMemberEvent, room_id, serde::Raw, user_id,
};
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

#[tokio::test]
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

fn member_event(
    sender: &str,
    target: &str,
    before: Option<&str>,
    now: &str,
) -> OriginalSyncRoomMemberEvent {
    let mut event = json!({
        "type": "m.room.member",
        "event_id": "$event",
        "origin_server_ts": 1,
        "sender": sender,
        "state_key": target,
        "content": { "membership": now },
    });
    if let Some(before) = before {
        event["unsigned"] = json!({ "prev_content": { "membership": before } });
    }
    let raw = Raw::<OriginalSyncRoomMemberEvent>::from_json_string(event.to_string());
    match raw.and_then(|raw| raw.deserialize()) {
        Ok(event) => event,
        Err(error) => panic!("{error}"),
    }
}

#[test]
fn only_someone_else_losing_access_takes_a_new_key() {
    let me = user_id!("@alice:localhost");
    let cases = [
        (BOB, BOB, Some("join"), "leave", true),
        (BOB, "@carol:localhost", Some("join"), "ban", true),
        (BOB, "@carol:localhost", Some("invite"), "leave", true),
        (BOB, BOB, None, "join", false),
        (BOB, BOB, Some("invite"), "join", false),
        (BOB, "@carol:localhost", None, "invite", false),
        (ALICE, BOB, Some("join"), "leave", false),
    ];
    for (sender, target, before, now, needed) in cases {
        let event = member_event(sender, target, before, now);
        assert_eq!(
            leaving_needs_a_new_room_key(&event, me),
            needed,
            "{sender} {target} {before:?} {now}"
        );
    }
}

#[tokio::test]
async fn a_member_leaving_retires_the_room_key() {
    let server = TestServer::start().await;
    let alice = TestDevice::new(&server, ALICE, "ALICE").await;
    let room = room_id!("!room:localhost");
    let machine = alice.driver.machine();
    let shared = machine
        .share_room_key(room, std::iter::empty(), EncryptionSettings::default())
        .await;
    assert!(shared.is_ok(), "{shared:?}");
    let before = machine.store().get_outbound_group_session(room).await;
    assert!(matches!(&before, Ok(Some(_))), "{before:?}");

    let stayed = member_event(BOB, BOB, Some("invite"), "join");
    let handled = alice.driver.on_member_event(room, &stayed).await;
    assert!(handled.is_ok(), "{handled:?}");
    let session = |outbound: Option<matrix_sdk_crypto::olm::OutboundGroupSession>| {
        outbound.is_some_and(|session| session.invalidated())
    };
    let still = machine.store().get_outbound_group_session(room).await;
    assert!(!still.is_ok_and(session));

    let left = member_event(BOB, BOB, Some("join"), "leave");
    let handled = alice.driver.on_member_event(room, &left).await;
    assert!(handled.is_ok(), "{handled:?}");
    let after = machine.store().get_outbound_group_session(room).await;
    assert!(after.is_ok_and(session));
}
