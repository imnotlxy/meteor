use super::{
    RoomMembersChange, changes_key_recipients,
    test_server::{ALICE, BOB, TestDevice, TestServer, owned_user},
};
use ruma::OwnedUserId;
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
