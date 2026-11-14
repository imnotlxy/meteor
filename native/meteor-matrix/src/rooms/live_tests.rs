//! What a real homeserver answers the rooms connection, judged by the batches
//! the connection makes of it:
//!
//! ```text
//! METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT \
//!     cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/rooms::live_/)'
//! ```
//!
//! The homeserver needs the account `tpl1` with the password `tpl1-pass`, as
//! `mt-hs` has. The two servers answer differently, and each is held to what
//! it does: the connection reads a room whole only when the server says
//! `initial`.

use crate::{crypto::test_server::restored_net, testing::scratch_dir};
use meteor_net::{AuthFlow, Net, SessionStore};
use meteor_sync::{Connection, Generation, RequestInput, StateScope, SyncBatch};
use ruma::{
    OwnedRoomId, OwnedUserId, RoomId,
    api::client::{room::create_room, sync::sync_events::v5},
    events::StateEventType,
    serde::Raw,
};
use serde_json::{Value, json};
use std::env;

const HOMESERVER: &str = "METEOR_TEST_HOMESERVER";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn homeserver() -> String {
    match env::var(HOMESERVER) {
        Ok(url) => url,
        Err(_) => panic!("set {HOMESERVER} to a private homeserver"),
    }
}

async fn signed_in(name: &str) -> (Net, OwnedUserId) {
    let dir = scratch_dir(name);
    let flow = must(AuthFlow::discover(&homeserver()).await);
    let Ok(login) = flow.password_login("tpl1", "tpl1-pass", None).await else {
        panic!("logging in failed");
    };
    let store = SessionStore::at(dir.to_path_buf());
    must(store.save(&format!("{}/", homeserver()), login.session.clone()));
    let user_id = login.session.meta().user_id.clone();
    (restored_net(&dir), user_id)
}

/// A room with pins, which only a subscription asks for.
async fn room_with_pins(net: &Net) -> OwnedRoomId {
    let mut request = create_room::v3::Request::new();
    request.name = Some("Selector growth".to_owned());
    let pins =
        json!({ "type": "m.room.pinned_events", "state_key": "", "content": { "pinned": [] } });
    request.initial_state = vec![must(Raw::new(&pins)).cast_unchecked()];
    must(net.send(request).await).room_id
}

/// One exchange, committed, with what the server said of `room_id`.
async fn exchange(
    net: &Net,
    connection: &mut Connection,
    room_id: &RoomId,
) -> (Option<v5::response::Room>, SyncBatch) {
    let outgoing = must(connection.next_request(RequestInput::default()));
    let response = must(net.send(outgoing.request).await);
    let room = response.rooms.get(room_id).cloned();
    let batch = must(connection.on_response(outgoing.token, response));
    must(connection.commit(batch.id()));
    (room, batch)
}

fn state_types(room: &v5::response::Room) -> Vec<(String, String)> {
    let events = room.required_state.iter();
    let events = events.map(|event| must(event.deserialize_as_unchecked::<Value>()));
    events
        .map(|event| {
            let kind = event["type"].as_str().unwrap_or_default().to_owned();
            let key = event["state_key"].as_str().unwrap_or_default().to_owned();
            (kind, key)
        })
        .collect()
}

fn scope_of(batch: &SyncBatch, room_id: &RoomId) -> Option<StateScope> {
    let room = batch.rooms.get(room_id)?;
    room.state.as_ref().map(|coverage| coverage.scope)
}

/// Opening a room grows its selectors by the pins. Synapse says nothing of
/// `initial` then and sends only what the grown selectors add, so the room
/// is read as changes and nothing stored goes for having been left out.
/// Continuwuity sends the room whole again, and says so.
#[tokio::test(crate = "crate::testing::scoped")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn live_a_room_opened_after_the_list_brought_it_gets_what_its_selectors_add() {
    let (net, user_id) = signed_in("rooms-live-selector-growth").await;
    let room_id = room_with_pins(&net).await;
    let mut connection = Connection::rooms(&user_id, None, Generation::default());
    let (listed, listed_batch) = loop {
        if let (Some(room), batch) = exchange(&net, &mut connection, &room_id).await {
            break (room, batch);
        }
    };
    let pins = (StateEventType::RoomPinnedEvents.to_string(), String::new());
    let own_member = ("m.room.member".to_owned(), user_id.to_string());
    assert_eq!(listed.initial, Some(true));
    assert_eq!(scope_of(&listed_batch, &room_id), Some(StateScope::Whole));
    assert!(state_types(&listed).contains(&own_member), "{listed:?}");
    assert!(!state_types(&listed).contains(&pins), "{listed:?}");

    connection.open_room(&room_id);
    let (opened, opened_batch) = exchange(&net, &mut connection, &room_id).await;

    let Some(opened) = opened else {
        panic!("the server said nothing of the room it was asked more of");
    };
    assert!(state_types(&opened).contains(&pins), "{opened:?}");
    let expected = match opened.initial {
        Some(true) => StateScope::Whole,
        _ => StateScope::Changes,
    };
    assert_eq!(scope_of(&opened_batch, &room_id), Some(expected));
    if server_is_synapse(&net).await {
        assert_eq!(opened.initial, None, "{opened:?}");
        assert_eq!(state_types(&opened), [pins], "{opened:?}");
    }
}

async fn server_is_synapse(net: &Net) -> bool {
    let url = must(net.homeserver().join("_matrix/federation/v1/version"));
    let Ok(answer) = net.http().get(url).send().await else {
        return false;
    };
    let bytes = answer.bytes().await.unwrap_or_default();
    let version: Value = serde_json::from_slice(&bytes).unwrap_or_default();
    version["server"]["name"] == "Synapse"
}
