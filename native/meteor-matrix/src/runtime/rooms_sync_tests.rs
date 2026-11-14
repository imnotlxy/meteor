use super::{RoomSubscriptions, SubscriptionRequest};
use crate::runtime::testing::{App, member, new_room};
use meteor_sync::{Connection, Generation, MAX_OPENED_ROOMS, RequestInput};
use ruma::{OwnedRoomId, RoomId, owned_room_id, owned_user_id};
use serde_json::json;
use std::{collections::BTreeSet, time::Duration};
use tokio::sync::mpsc;

fn connection() -> Connection {
    Connection::rooms(&owned_user_id!("@me:localhost"), None, Generation(1))
}

fn subscriptions() -> RoomSubscriptions {
    RoomSubscriptions::new(mpsc::unbounded_channel().1)
}

fn opened_room(number: usize) -> OwnedRoomId {
    match RoomId::parse(format!("!room{number}:localhost")) {
        Ok(room) => room,
        Err(error) => panic!("{error}"),
    }
}

/// What the next request subscribes to.
fn subscribed_by(connection: &mut Connection) -> BTreeSet<OwnedRoomId> {
    let input = RequestInput {
        to_device_since: None,
        quiet_for: Duration::ZERO,
    };
    match connection.next_request(input) {
        Ok(outgoing) => outgoing.request.room_subscriptions.into_keys().collect(),
        Err(busy) => panic!("{busy:?}"),
    }
}

#[test]
fn a_new_connection_gets_what_the_last_one_had() {
    let mut wanted = subscriptions();
    let mut first = connection();
    let pinned = owned_room_id!("!pinned:localhost");
    let pin = SubscriptionRequest::Pin(BTreeSet::from([pinned.clone()]));
    wanted.take_in(pin, &mut first);
    wanted.take_in(SubscriptionRequest::Open(opened_room(1)), &mut first);

    let mut second = connection();
    wanted.hand_to(&mut second);
    assert_eq!(
        subscribed_by(&mut second),
        BTreeSet::from([pinned, opened_room(1)])
    );
}

#[test]
fn opening_rooms_never_pushes_out_a_pinned_one() {
    let mut wanted = subscriptions();
    let mut first = connection();
    let pinned = owned_room_id!("!pinned:localhost");
    let pin = SubscriptionRequest::Pin(BTreeSet::from([pinned.clone()]));
    wanted.take_in(pin, &mut first);
    for number in 0..=MAX_OPENED_ROOMS {
        wanted.take_in(SubscriptionRequest::Open(opened_room(number)), &mut first);
    }

    let mut second = connection();
    wanted.hand_to(&mut second);
    let subscribed = subscribed_by(&mut second);
    assert!(subscribed.contains(&pinned));
    assert!(!subscribed.contains(&opened_room(0)), "opened longest ago");
    assert!(subscribed.contains(&opened_room(MAX_OPENED_ROOMS)));
}

#[test]
fn opening_a_room_again_makes_it_the_latest() {
    let mut wanted = subscriptions();
    let mut first = connection();
    for number in 0..MAX_OPENED_ROOMS {
        wanted.take_in(SubscriptionRequest::Open(opened_room(number)), &mut first);
    }
    wanted.take_in(SubscriptionRequest::Open(opened_room(0)), &mut first);
    wanted.take_in(SubscriptionRequest::Open(opened_room(99)), &mut first);

    let mut second = connection();
    wanted.hand_to(&mut second);
    let subscribed = subscribed_by(&mut second);
    assert!(subscribed.contains(&opened_room(0)));
    assert!(!subscribed.contains(&opened_room(1)));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn opening_a_room_reaches_the_server_and_fetches_its_members() {
    let app = App::start("opening-a-room").await;
    let account = app.login("alice").await;
    app.heard.until_idle().await;
    let room = "!opened:localhost";
    let entry = new_room(vec![member("@alice:localhost", "join", None)], false);
    app.sync_rooms(json!({ room: entry })).await;

    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let members = app.server.requests.hold("/members");
    session.sync.open_room(&owned_room_id!("!opened:localhost"));
    members.until_arrived().await;
    members.release();

    app.sync_rooms(json!({})).await;
    app.sync_rooms(json!({})).await;
    let bodies = app.server.requests.json_bodies("/sync");
    assert!(
        bodies
            .iter()
            .any(|body| body["room_subscriptions"][room].is_object()),
        "no request subscribed to the room"
    );
}
