//! Requests compared with what the SDK sends. `golden/sdk-0.19.1-requests.json`
//! is a capture of a real `SyncService` of matrix-sdk-ui 0.19.1 (with offline
//! mode and shared position, the way Meteor ran it) syncing with a local
//! homeserver account of 7 rooms: the first encryption request, then the room
//! list's first three, the last one after subscribing to a room.

mod common;

use common::{TestResult, answer, expand_me, rooms_connection, turn, wire};
use meteor_sync::{
    ALL_ROOMS_LIST, Connection, E2EE_CONNECTION, Generation, ROOMS_CONNECTION, RequestInput,
};
use ruma::{OwnedRoomId, RoomId, UserId};
use serde_json::{Value, json};

const GOLDEN: &str = include_str!("golden/sdk-0.19.1-requests.json");

struct Golden {
    query: String,
    body: Value,
}

fn golden() -> Result<Vec<Golden>, Box<dyn std::error::Error>> {
    let requests: Vec<Value> = serde_json::from_str(GOLDEN)?;
    Ok(requests
        .into_iter()
        .map(|request| Golden {
            query: request["query"].as_str().unwrap_or_default().to_owned(),
            body: request["body"].clone(),
        })
        .collect())
}

/// The differences meant to be there: our connection and list names, the
/// user named instead of `$ME`, and sticky events and call slots, which 0.19.1
/// never asked for.
fn with_call_slots(details: &mut Value) {
    let Some(required) = details["required_state"].as_array_mut() else {
        return;
    };
    let Some(call_member) = required
        .iter()
        .position(|entry| entry[0] == "org.matrix.msc3401.call.member")
    else {
        return;
    };
    required.splice(
        call_member + 1..call_member + 1,
        [
            json!(["org.matrix.msc4143.rtc.slot", "*"]),
            json!(["m.rtc.slot", "*"]),
        ],
    );
}

fn as_meteor_rooms_request(mut body: Value, user: &str) -> Value {
    body["conn_id"] = json!(ROOMS_CONNECTION);
    body["extensions"]["org.matrix.msc4354.sticky_events"] = json!({ "enabled": true });
    if let Some(lists) = body["lists"].as_object_mut()
        && let Some(list) = lists.remove("all_rooms")
    {
        lists.insert(ALL_ROOMS_LIST.to_owned(), list);
    }
    for list in body["lists"]
        .as_object_mut()
        .into_iter()
        .flat_map(|lists| lists.values_mut())
    {
        with_call_slots(list);
    }
    for subscription in body
        .get_mut("room_subscriptions")
        .and_then(Value::as_object_mut)
        .into_iter()
        .flat_map(|subscriptions| subscriptions.values_mut())
    {
        with_call_slots(subscription);
    }
    expand_me(&mut body, user);
    body
}

#[test]
fn the_e2ee_connection_asks_what_the_sdk_asks() -> TestResult {
    let golden = golden()?;
    let mut expected = golden[0].body.clone();
    expected["conn_id"] = json!(E2EE_CONNECTION);

    let outgoing =
        Connection::e2ee(None, Generation::default()).next_request(RequestInput::default())?;

    let sent = wire(&outgoing)?;
    assert_eq!(sent.body, expected);
    assert_eq!(sent.query, golden[0].query);
    Ok(())
}

#[test]
fn the_rooms_connection_asks_what_the_sdk_asks_at_every_step() -> TestResult {
    let golden = golden()?;
    let user = UserId::parse("@tpl1:localhost")?;
    let mut connection = Connection::rooms(&user, None, Generation::default());

    let first = connection.next_request(RequestInput::default())?;
    let sent = wire(&first)?;
    assert_eq!(
        sent.body,
        as_meteor_rooms_request(golden[1].body.clone(), user.as_str())
    );
    assert_eq!(sent.query, golden[1].query);
    let batch = connection.on_response(first.token, answer("16097", 7))?;
    connection.commit(batch.id())?;

    let second = connection.next_request(RequestInput::default())?;
    let sent = wire(&second)?;
    assert_eq!(
        sent.body,
        as_meteor_rooms_request(golden[2].body.clone(), user.as_str())
    );
    assert_eq!(sent.query, golden[2].query);
    let batch = connection.on_response(second.token, answer("16148", 7))?;
    connection.commit(batch.id())?;

    let subscribed: OwnedRoomId = golden[3].body["room_subscriptions"]
        .as_object()
        .and_then(|rooms| rooms.keys().next())
        .map(|room_id| RoomId::parse(room_id.as_str()))
        .ok_or("the capture subscribes to a room")??;
    let _ = connection.open_room(&subscribed);

    let third = connection.next_request(RequestInput::default())?;
    let sent = wire(&third)?;
    assert_eq!(
        sent.body,
        as_meteor_rooms_request(golden[3].body.clone(), user.as_str())
    );
    assert_eq!(sent.query, golden[3].query);
    Ok(())
}

#[test]
fn me_is_never_sent_as_a_placeholder() -> TestResult {
    let mut connection = rooms_connection(None);
    let _ = connection.open_room(common::some_room());
    let (outgoing, _) = turn(&mut connection, answer("1", 3))?;

    let body = wire(&outgoing)?.body.to_string();

    assert!(!body.contains("$ME"), "{body}");
    let member_keys = |required: &[(ruma::events::StateEventType, String)]| -> Vec<String> {
        required
            .iter()
            .filter(|(event_type, _)| *event_type == ruma::events::StateEventType::RoomMember)
            .map(|(_, state_key)| state_key.clone())
            .collect()
    };
    let list = &outgoing.request.lists[ALL_ROOMS_LIST];
    let subscription = &outgoing.request.room_subscriptions[common::some_room()];
    let expected = vec!["$LAZY".to_owned(), common::me().to_string()];
    assert_eq!(member_keys(&list.room_details.required_state), expected);
    assert_eq!(member_keys(&subscription.required_state), expected);
    Ok(())
}
