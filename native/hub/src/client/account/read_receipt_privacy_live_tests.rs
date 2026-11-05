//! Private read receipts against a real homeserver: another member never
//! learns what was read while "Send read receipts" is off, yet the user's own
//! read state still advances. Ignored by default, like the SAS live tests:
//!
//! ```text
//! mt-hs up receipts       # prints HS=http://localhost:PORT
//! METEOR_TEST_HOMESERVER=http://localhost:PORT \
//!     cargo nextest run -p hub --run-ignored only -E 'test(/read_receipt_privacy::live_tests/)'
//! mt-hs down receipts
//! ```

use super::set_send_read_receipts;
use crate::client::{
    accept_room_invite,
    encryption::verification::live_tests::{
        PASSWORD, homeserver, login_meteor, meteor_client, nonce, register, within,
    },
    mark_room_as_read,
};
use matrix_sdk::{
    Client, Room,
    config::SyncSettings,
    ruma::{
        OwnedEventId, OwnedUserId, RoomId, UserId,
        api::client::room::create_room::v3::Request as CreateRoomRequest,
        events::{
            receipt::{ReceiptThread, ReceiptType, SyncReceiptEvent},
            room::message::RoomMessageEventContent,
        },
    },
};
use std::{sync::Arc, time::Duration};
use tokio::sync::watch;

/// Every receipt of `reader` that reached the peer, as (type, event).
type SeenReceipts = Arc<watch::Sender<Vec<(ReceiptType, OwnedEventId)>>>;

async fn peer(homeserver: &str, user_id: &UserId, reader: OwnedUserId) -> (Client, SeenReceipts) {
    let client = match Client::builder().homeserver_url(homeserver).build().await {
        Ok(client) => client,
        Err(error) => panic!("building the peer failed: {error:?}"),
    };
    if let Err(error) = client
        .matrix_auth()
        .login_username(user_id, PASSWORD)
        .send()
        .await
    {
        panic!("peer login failed: {error:?}");
    }
    let seen: SeenReceipts = Arc::new(watch::Sender::new(Vec::new()));
    let handler_seen = seen.clone();
    client.add_event_handler(move |event: SyncReceiptEvent| {
        let seen = handler_seen.clone();
        let reader = reader.clone();
        async move {
            for (event_id, receipts) in event.content.0 {
                for (receipt_type, users) in receipts {
                    if users.contains_key(&reader) {
                        seen.send_modify(|seen| {
                            seen.push((receipt_type.clone(), event_id.clone()))
                        });
                    }
                }
            }
        }
    });
    let sync_client = client.clone();
    tokio::spawn(async move {
        let settings = SyncSettings::default().timeout(Duration::from_secs(5));
        let _ = sync_client.sync(settings).await;
    });
    (client, seen)
}

async fn send_text(room: &Room, text: &str) -> OwnedEventId {
    match room.send(RoomMessageEventContent::text_plain(text)).await {
        Ok(response) => response.response.event_id,
        Err(error) => panic!("sending {text:?} failed: {error:?}"),
    }
}

async fn wait_for_unread(room: &Room, count: u64) {
    within(&format!("{count} unread messages on Meteor"), async {
        let mut updates = room.subscribe_info();
        while room.num_unread_messages() != count {
            let _ = updates.next().await;
        }
    })
    .await;
}

/// The own read receipt Meteor's sync echoed back, in any thread.
async fn own_receipt(room: &Room, receipt_type: ReceiptType) -> Option<OwnedEventId> {
    for thread in [ReceiptThread::Unthreaded, ReceiptThread::Main] {
        if let Ok(Some((event_id, _))) = room
            .load_user_receipt(receipt_type.clone(), thread, room.own_user_id())
            .await
        {
            return Some(event_id);
        }
    }
    None
}

async fn mark_read(room_id: &RoomId) {
    if let Err(error) = mark_room_as_read(room_id.as_str()).await {
        panic!("marking the room read failed: {}", error.message);
    }
}

#[tokio::test]
#[ignore = "needs a homeserver, see the module docs"]
async fn a_private_receipt_reaches_only_own_devices() {
    let homeserver = homeserver();
    let run = nonce();
    let reader = register(&homeserver, &format!("reader-{run}")).await;
    let writer = register(&homeserver, &format!("writer-{run}")).await;
    let (peer, seen) = peer(&homeserver, &writer, reader.clone()).await;
    let _app = login_meteor(&homeserver, &reader, "RECEIPTS").await;
    let meteor = meteor_client().await;

    let mut request = CreateRoomRequest::new();
    request.invite = vec![reader.clone()];
    let shared = match peer.create_room(request).await {
        Ok(room) => room,
        Err(error) => panic!("creating the room failed: {error:?}"),
    };
    let room_id = shared.room_id().to_owned();
    within("the invite on Meteor", async {
        while meteor.get_room(&room_id).is_none() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    if let Err(error) = accept_room_invite(room_id.as_str()).await {
        panic!("joining failed: {}", error.message);
    }
    let Some(room) = meteor.get_room(&room_id) else {
        panic!("the room left Meteor's client");
    };

    let first = send_text(&shared, "read privately").await;
    wait_for_unread(&room, 1).await;
    set_send_read_receipts(false);
    mark_read(&room_id).await;
    within("the private receipt echoed to Meteor", async {
        while own_receipt(&room, ReceiptType::ReadPrivate).await.as_ref() != Some(&first) {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    wait_for_unread(&room, 0).await;

    let second = send_text(&shared, "read publicly").await;
    wait_for_unread(&room, 1).await;
    set_send_read_receipts(true);
    mark_read(&room_id).await;
    let mut seen_by_peer = seen.subscribe();
    let receipts = within("the public receipt at the peer", async {
        loop {
            let receipts = seen_by_peer.borrow_and_update().clone();
            if receipts.contains(&(ReceiptType::Read, second.clone())) {
                return receipts;
            }
            let _ = seen_by_peer.changed().await;
        }
    })
    .await;
    // Receipts arrive in order, so one for the first message would have come
    // before the public one.
    assert!(
        receipts.iter().all(|(_, event_id)| *event_id != first),
        "the peer saw {receipts:?}"
    );
}
