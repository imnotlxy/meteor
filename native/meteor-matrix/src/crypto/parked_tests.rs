//! Call media keys the notification process took in reach the app's next
//! round, once.

use super::super::{
    Round,
    security_tests::Account,
    take_in_waiting_keys,
    test_server::{ALICE, BOB, TestDevice, TestServer, owned_device, owned_user},
};
use crate::rtc::{KeyMessage, MediaKey, RTC_ENCRYPTION_KEY, key_content};
use matrix_sdk_common::deserialized_responses::ProcessedToDeviceEvent;
use ruma::room_id;
use serde::Deserialize;
use serde_json::Value;
use std::collections::BTreeSet;

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

#[derive(Deserialize)]
struct Event {
    #[serde(rename = "type")]
    event_type: String,
    content: Value,
}

/// The indices of the decrypted media keys among `events`.
fn key_indices(events: &[ProcessedToDeviceEvent]) -> Vec<u8> {
    events
        .iter()
        .filter_map(|event| match event {
            ProcessedToDeviceEvent::Decrypted { raw, .. } => {
                let event: Event = raw.deserialize_as_unchecked().ok()?;
                Some(
                    KeyMessage::parse(&event.event_type, &event.content)?
                        .key
                        .index,
                )
            }
            _ => None,
        })
        .collect()
}

async fn send_key(from: &Account, index: u8) {
    let content = key_content(
        room_id!("!call:localhost"),
        "member",
        "ALICE",
        &must(MediaKey::generate(index)),
    );
    let to = BTreeSet::from([(owned_user(BOB), owned_device("BOB"))]);
    let reached = must(
        from.security
            .send_encrypted_to_devices(RTC_ENCRYPTION_KEY, &content, &to)
            .await,
    );
    assert_eq!(reached, to);
}

async fn round(device: &TestDevice) -> Vec<ProcessedToDeviceEvent> {
    let mut sync = device.e2ee_sync().await;
    match must(sync.round().await) {
        Round::Applied(changes) => changes.to_device_events,
        other => panic!("the round was not applied: {other:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_the_notification_process_took_in_come_with_the_apps_next_round_once() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    send_key(&alice, 4).await;
    send_key(&alice, 5).await;

    must(take_in_waiting_keys(&bob.device.driver, &bob.device.net).await);
    assert_eq!(server.state().unacknowledged(BOB, "BOB"), 0);

    assert_eq!(key_indices(&round(&bob.device).await), [4, 5]);
    assert_eq!(key_indices(&round(&bob.device).await), Vec::<u8>::new());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn kept_keys_come_before_those_of_the_round_that_takes_them() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    send_key(&alice, 1).await;
    must(take_in_waiting_keys(&bob.device.driver, &bob.device.net).await);
    send_key(&alice, 2).await;

    assert_eq!(key_indices(&round(&bob.device).await), [1, 2]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn of_keys_under_the_same_index_only_the_latest_is_kept() {
    let server = TestServer::start().await;
    let alice = Account::new(&server, ALICE, "ALICE").await;
    let bob = Account::new(&server, BOB, "BOB").await;
    send_key(&alice, 3).await;
    send_key(&alice, 3).await;
    send_key(&alice, 7).await;

    must(take_in_waiting_keys(&bob.device.driver, &bob.device.net).await);

    assert_eq!(key_indices(&round(&bob.device).await), [3, 7]);
}
