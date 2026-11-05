//! Room image packs against a real homeserver: a pack another member puts in
//! the room's state is offered by the hub, and so is every later edit, as
//! sync tells Dart about it. Ignored by default, like the SAS live tests:
//!
//! ```text
//! mt-hs up packs          # prints HS=http://localhost:PORT
//! METEOR_TEST_HOMESERVER=http://localhost:PORT \
//!     cargo nextest run -p hub --run-ignored only -E 'test(/image_packs::live_tests/)'
//! mt-hs down packs
//! ```

use super::{collect_image_packs, image_packs_of};
use crate::client::{
    accept_room_invite,
    encryption::verification::live_tests::{
        PASSWORD, homeserver, login_meteor, meteor_client, nonce, register, within,
    },
};
use crate::dto::{ImagePackData, ImagePackSource};
use crate::ffi::events::posted_events_for_tests;
use matrix_sdk::{
    Client, Room,
    ruma::{
        OwnedEventId, OwnedUserId, RoomId, UserId,
        api::client::room::create_room::v3::Request as CreateRoomRequest,
    },
};
use serde_json::{Value, json};
use std::time::Duration;

async fn member(homeserver: &str, user_id: &UserId) -> Client {
    let client = match Client::builder().homeserver_url(homeserver).build().await {
        Ok(client) => client,
        Err(error) => panic!("building the member failed: {error:?}"),
    };
    if let Err(error) = client
        .matrix_auth()
        .login_username(user_id, PASSWORD)
        .send()
        .await
    {
        panic!("member login failed: {error:?}");
    }
    client
}

async fn shared_room(owner: &Client, meteor_user: &OwnedUserId) -> Room {
    let mut request = CreateRoomRequest::new();
    request.invite = vec![meteor_user.clone()];
    let room = match owner.create_room(request).await {
        Ok(room) => room,
        Err(error) => panic!("creating the room failed: {error:?}"),
    };
    let meteor = meteor_client().await;
    let room_id = room.room_id().to_owned();
    within("the invite on Meteor", async {
        while meteor.get_room(&room_id).is_none() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    if let Err(error) = accept_room_invite(room_id.as_str()).await {
        panic!("joining failed: {}", error.message);
    }
    room
}

async fn put_pack(room: &Room, state_key: &str, content: Value) -> OwnedEventId {
    match room
        .send_state_event_raw("im.ponies.room_emotes", state_key, content)
        .await
    {
        Ok(response) => response.event_id,
        Err(error) => panic!("sending the pack failed: {error:?}"),
    }
}

fn pack(display_name: &str, shortcodes: &[&str]) -> Value {
    let images: serde_json::Map<String, Value> = shortcodes
        .iter()
        .map(|shortcode| {
            (
                (*shortcode).to_owned(),
                json!({ "url": format!("mxc://localhost/{shortcode}") }),
            )
        })
        .collect();
    json!({ "pack": { "display_name": display_name }, "images": images })
}

async fn room_packs(room_id: &RoomId) -> Vec<ImagePackData> {
    match image_packs_of(&*meteor_client().await, Some(room_id.as_str())).await {
        Ok(packs) => packs
            .into_iter()
            .filter(|pack| pack.source != ImagePackSource::User)
            .collect(),
        Err(error) => panic!("listing the packs failed: {}", error.message),
    }
}

fn announced(room_id: &RoomId) -> usize {
    posted_events_for_tests("image_packs_changed")
        .iter()
        .filter(|room| room.as_str() == Some(room_id.as_str()))
        .count()
}

async fn until_announced(room_id: &RoomId, before: usize, what: &str) {
    within(what, async {
        while announced(room_id) == before {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
}

fn shortcodes(pack: &ImagePackData) -> Vec<&str> {
    let mut shortcodes: Vec<&str> = pack
        .images
        .iter()
        .map(|image| image.shortcode.as_str())
        .collect();
    shortcodes.sort_unstable();
    shortcodes
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn a_room_pack_and_its_edits_reach_the_picker() {
    let homeserver = homeserver();
    let run = nonce();
    let meteor_user = register(&homeserver, &format!("packs-meteor-{run}")).await;
    let owner_user = register(&homeserver, &format!("packs-owner-{run}")).await;
    let owner = member(&homeserver, &owner_user).await;
    let _app = login_meteor(&homeserver, &meteor_user, "PACKS").await;

    let room = shared_room(&owner, &meteor_user).await;
    let room_id = room.room_id().to_owned();
    put_pack(&room, "cats", pack("Cats", &["cat"])).await;

    let packs = room_packs(&room_id).await;
    assert_eq!(packs.len(), 1, "{packs:?}");
    assert_eq!(packs[0].display_name, "Cats");
    assert_eq!(packs[0].source, ImagePackSource::Room);
    assert_eq!(packs[0].state_key.as_deref(), Some("cats"));
    assert_eq!(shortcodes(&packs[0]), ["cat"]);

    let before = announced(&room_id);
    put_pack(&room, "cats", pack("Cats", &["cat", "kitten"])).await;
    until_announced(&room_id, before, "the edit announced by sync").await;

    let packs = room_packs(&room_id).await;
    assert_eq!(packs.len(), 1, "{packs:?}");
    assert_eq!(shortcodes(&packs[0]), ["cat", "kitten"]);

    // Element removes a pack by emptying its state.
    put_pack(&room, "cats", json!({})).await;
    assert!(room_packs(&room_id).await.is_empty());
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn a_pack_enabled_everywhere_is_offered_in_other_rooms() {
    let homeserver = homeserver();
    let run = nonce();
    let meteor_user = register(&homeserver, &format!("global-meteor-{run}")).await;
    let owner_user = register(&homeserver, &format!("global-owner-{run}")).await;
    let owner = member(&homeserver, &owner_user).await;
    let _app = login_meteor(&homeserver, &meteor_user, "GLOBAL").await;

    let pack_room = shared_room(&owner, &meteor_user).await;
    let other_room = shared_room(&owner, &meteor_user).await;
    put_pack(&pack_room, "", pack("Dogs", &["dog"])).await;
    put_pack(&pack_room, "unused", pack("Unused", &["mouse"])).await;
    let emote_rooms = json!({ "rooms": { pack_room.room_id().as_str(): { "": {} } } });

    let packs = match collect_image_packs(
        &*meteor_client().await,
        Some(other_room.room_id().as_str()),
        &Value::Null,
        &emote_rooms,
    )
    .await
    {
        Ok(packs) => packs,
        Err(error) => panic!("listing the packs failed: {}", error.message),
    };
    let global: Vec<&ImagePackData> = packs
        .iter()
        .filter(|pack| pack.source == ImagePackSource::Global)
        .collect();
    assert_eq!(global.len(), 1, "{packs:?}");
    assert_eq!(global[0].display_name, "Dogs");
    assert_eq!(shortcodes(global[0]), ["dog"]);
}

/// A redaction names only the event it removes, so the hub tells it is a
/// pack's from the pack events it fetched.
#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn a_redacted_pack_leaves_the_picker() {
    let homeserver = homeserver();
    let run = nonce();
    let meteor_user = register(&homeserver, &format!("redact-meteor-{run}")).await;
    let owner_user = register(&homeserver, &format!("redact-owner-{run}")).await;
    let owner = member(&homeserver, &owner_user).await;
    let _app = login_meteor(&homeserver, &meteor_user, "REDACT").await;

    let room = shared_room(&owner, &meteor_user).await;
    let room_id = room.room_id().to_owned();
    // Each pack announced on its own, so that no late announcement of one
    // stands in for the redaction's.
    let before = announced(&room_id);
    put_pack(&room, "dogs", pack("Dogs", &["dog"])).await;
    until_announced(&room_id, before, "the first pack announced by sync").await;
    let before = announced(&room_id);
    let pack_event = put_pack(&room, "cats", pack("Cats", &["cat"])).await;
    until_announced(&room_id, before, "the second pack announced by sync").await;
    let listed = |packs: Vec<ImagePackData>| {
        let mut names: Vec<String> = packs.into_iter().map(|pack| pack.display_name).collect();
        names.sort_unstable();
        names
    };
    assert_eq!(listed(room_packs(&room_id).await), ["Cats", "Dogs"]);

    let before = announced(&room_id);
    if let Err(error) = room.redact(&pack_event, None, None).await {
        panic!("redacting the pack failed: {error:?}");
    }
    until_announced(&room_id, before, "the redaction announced by sync").await;

    assert_eq!(listed(room_packs(&room_id).await), ["Dogs"]);
}
