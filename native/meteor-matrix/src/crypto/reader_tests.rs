//! A notification process decrypting with its reader while the app holds the
//! lease and writes: two stores on one file, as the two processes have.

use super::{CryptoDriver, CryptoStoreAccess, Holder, Reader, Unsaved, pause};
use crate::rooms::event_log::stored_event;
use crate::testing::scratch_dir;
use crate::timelines::decrypt_event;
use matrix_sdk_crypto::{
    EncryptionSettings, LocalTrust, OlmMachine,
    olm::SenderData,
    store::types::{Changes, DeviceChanges},
};
use meteor_store::StoredEvent;
use ruma::{
    OwnedRoomId, events::room::message::RoomMessageEventContent, owned_device_id, owned_room_id,
    owned_user_id, serde::Raw,
};
use serde_json::{Value, json};
use std::path::Path;
use tokio::task::JoinHandle;

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn room() -> OwnedRoomId {
    owned_room_id!("!room:localhost")
}

async fn app_at(dir: &Path) -> CryptoDriver {
    let opened = CryptoDriver::open(
        dir,
        owned_user_id!("@alice:localhost"),
        owned_device_id!("ALICE"),
        Holder::MainApp,
    )
    .await;
    must(opened)
}

async fn reader_at(dir: &Path) -> Reader {
    let access = CryptoStoreAccess::open(
        dir,
        owned_user_id!("@alice:localhost"),
        owned_device_id!("ALICE"),
        Holder::Push,
    )
    .await;
    match must(must(access).reader().await) {
        Some(reader) => reader,
        None => panic!("the store has no account"),
    }
}

/// Bob, with a room key for the room, and a message of his encrypted with it.
async fn bob_says(body: &str) -> (OlmMachine, StoredEvent) {
    let bob = OlmMachine::new(&owned_user_id!("@bob:localhost"), &owned_device_id!("BOB")).await;
    let room = room();
    must(
        bob.share_room_key(&room, std::iter::empty(), EncryptionSettings::default())
            .await,
    );
    let encrypted = must(
        bob.encrypt_room_event(&room, RoomMessageEventContent::text_plain(body))
            .await,
    );
    let raw: Raw<_> = must(Raw::new(&json!({
        "type": "m.room.encrypted",
        "event_id": "$secret",
        "sender": "@bob:localhost",
        "origin_server_ts": 1,
        "content": encrypted.content,
    })))
    .cast_unchecked();
    let Some(event) = stored_event(&room, &raw) else {
        panic!("the event was not stored");
    };
    (bob, event)
}

fn session_of(event: &StoredEvent) -> String {
    match &event.utd_session_id {
        Some(session_id) => session_id.clone(),
        None => panic!("the event names no session"),
    }
}

/// The app has the room key from before it knew Bob's device, and only then
/// learnt of the device: a machine that decrypts with the key finds out more
/// of who sent it, and saves the key once more.
async fn key_with_sender_to_find(app: &CryptoDriver, bob: &OlmMachine, session_id: &str) {
    let key = must(
        bob.store()
            .get_inbound_group_session(&room(), session_id)
            .await,
    );
    let Some(mut key) = key else {
        panic!("Bob has no room key");
    };
    key.sender_data = SenderData::unknown();
    let lease = must(app.guard().await);
    must(
        app.inner
            .store
            .save_inbound_group_sessions(vec![key], None)
            .await,
    );
    let device = must(bob.get_device(bob.user_id(), bob.device_id(), None).await);
    let Some(device) = device else {
        panic!("Bob has no device");
    };
    let changes = Changes {
        devices: DeviceChanges {
            new: vec![(*device).clone()],
            ..DeviceChanges::default()
        },
        ..Changes::default()
    };
    must(app.inner.store.save_changes(changes).await);
    drop(lease);
}

/// Another device of the app's user, which the app verified: only then does a
/// machine lacking a room key ask its own devices for it.
async fn verified_second_device(app: &CryptoDriver) {
    let second = OlmMachine::new(
        &owned_user_id!("@alice:localhost"),
        &owned_device_id!("ALICE2"),
    )
    .await;
    let device = must(
        second
            .get_device(second.user_id(), second.device_id(), None)
            .await,
    );
    let Some(device) = device else {
        panic!("the second device has no device");
    };
    let lease = must(app.guard().await);
    let changes = Changes {
        devices: DeviceChanges {
            new: vec![(*device).clone()],
            ..DeviceChanges::default()
        },
        ..Changes::default()
    };
    must(app.inner.store.save_changes(changes).await);
    let known = must(
        lease
            .get_device(second.user_id(), second.device_id(), None)
            .await,
    );
    let Some(known) = known else {
        panic!("the app does not know the second device");
    };
    must(known.set_local_trust(LocalTrust::Verified).await);
    drop(lease);
}

fn body_of(event: &StoredEvent) -> Value {
    let Some(clear) = &event.decrypted else {
        panic!("nothing was decrypted");
    };
    must(clear.deserialize_as_unchecked::<Value>())["content"]["body"].clone()
}

fn decrypting(
    reader: Reader,
    room: OwnedRoomId,
    event: StoredEvent,
) -> JoinHandle<(Reader, Option<StoredEvent>)> {
    tokio::spawn(async move {
        let clear = decrypt_event(&reader, &room, &event).await;
        (reader, clear)
    })
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_reader_decrypting_while_the_app_writes_takes_nothing_of_it_back() {
    let dir = scratch_dir("reader-under-lease");
    let app = app_at(&dir).await;
    let (bob, event) = bob_says("secret").await;
    let session_id = session_of(&event);
    key_with_sender_to_find(&app, &bob, &session_id).await;
    let reader = reader_at(&dir).await;
    let lease = must(app.guard().await);
    let saving = pause::arm("crypto.reader.save");

    let room = room();
    let decrypting = decrypting(reader, room.clone(), event);
    saving.until_arrived().await;
    let backed_up = app
        .inner
        .store
        .mark_inbound_group_sessions_as_backed_up("1", &[(&room, &session_id)])
        .await;
    must(backed_up);
    saving.release();
    let (reader, clear) = must(decrypting.await);
    drop(lease);

    let Some(clear) = clear else {
        panic!("the reader did not decrypt");
    };
    assert_eq!(body_of(&clear), "secret");
    let stored = must(
        app.inner
            .store
            .get_inbound_group_session(&room, &session_id)
            .await,
    );
    let Some(stored) = stored else {
        panic!("the room key is gone");
    };
    assert!(stored.backed_up());
    assert!(reader.unsaved().contains(&Unsaved::RoomKey));
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_reader_lacking_a_key_leaves_asking_for_it_to_the_app() {
    let dir = scratch_dir("reader-lacks-key");
    let app = app_at(&dir).await;
    let (_bob, event) = bob_says("secret").await;
    verified_second_device(&app).await;
    let reader = reader_at(&dir).await;
    let lease = must(app.guard().await);

    let (reader, clear) = must(decrypting(reader, room(), event).await);
    drop(lease);

    assert!(clear.is_none());
    assert!(reader.unsaved().contains(&Unsaved::RoomKeyRequest));
    let requests = must(app.inner.store.get_unsent_secret_requests().await);
    assert!(requests.is_empty(), "{requests:?}");
}
