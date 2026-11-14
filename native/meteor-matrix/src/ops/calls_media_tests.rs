use super::*;
use crate::rtc::{ELEMENT_ENCRYPTION_KEYS, RTC_ENCRYPTION_KEY};
use matrix_sdk_common::deserialized_responses::{AlgorithmInfo, VerificationState};
use ruma::{owned_user_id, room_id, serde::Raw};
use serde_json::json;
use tokio::sync::oneshot;

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

fn event(event_type: &str, room_id: &str) -> Raw<ruma::events::AnyToDeviceEvent> {
    let content = json!({
        "room_id": room_id,
        "member_id": "bob",
        "media_key": { "index": 2, "key": "AAEC" },
        "member": { "claimed_device_id": "BOB", "id": "bob" },
    });
    must(Raw::new(&json!({
        "type": event_type,
        "sender": "@bob:localhost",
        "content": content,
    })))
    .cast_unchecked()
}

fn decrypted(event_type: &str, room_id: &str) -> ProcessedToDeviceEvent {
    ProcessedToDeviceEvent::Decrypted {
        raw: event(event_type, room_id),
        encryption_info: EncryptionInfo {
            sender: owned_user_id!("@bob:localhost"),
            sender_device: Some("BOB".into()),
            forwarder: None,
            algorithm_info: AlgorithmInfo::OlmV1Curve25519AesSha2 {
                curve25519_public_key_base64: "key".to_owned(),
            },
            verification_state: VerificationState::Verified,
        },
    }
}

fn in_call(calls: &Calls, room: &RoomId) -> mpsc::UnboundedReceiver<MediaInput> {
    let (media, inputs) = mpsc::unbounded_channel();
    calls.join_for_media_keys(room, media);
    inputs
}

fn keys_routed(inputs: &mut mpsc::UnboundedReceiver<MediaInput>) -> Vec<(String, u8)> {
    let mut routed = Vec::new();
    while let Ok(input) = inputs.try_recv() {
        match input {
            MediaInput::Key { info, message } => {
                routed.push((info.sender.to_string(), message.key.index));
            }
            MediaInput::Members { .. } => panic!("members were routed"),
        }
    }
    routed
}

#[test]
fn a_decrypted_key_of_either_kind_goes_to_the_call_of_its_room() {
    let calls = Calls::default();
    let room = room_id!("!call:localhost");
    let mut inputs = in_call(&calls, room);

    calls.on_to_device_events(&[
        decrypted(crate::rtc::RTC_ENCRYPTION_KEY, room.as_str()),
        decrypted(crate::rtc::ELEMENT_ENCRYPTION_KEYS, room.as_str()),
    ]);

    assert_eq!(
        keys_routed(&mut inputs),
        [
            ("@bob:localhost".to_owned(), 2),
            ("@bob:localhost".to_owned(), 2)
        ]
    );
}

#[test]
fn a_key_sent_in_the_clear_goes_nowhere() {
    let calls = Calls::default();
    let room = room_id!("!call:localhost");
    let mut inputs = in_call(&calls, room);

    calls.on_to_device_events(&[
        ProcessedToDeviceEvent::PlainText(event(crate::rtc::RTC_ENCRYPTION_KEY, room.as_str())),
        ProcessedToDeviceEvent::PlainText(event(
            crate::rtc::ELEMENT_ENCRYPTION_KEYS,
            room.as_str(),
        )),
    ]);

    assert_eq!(keys_routed(&mut inputs), []);
}

#[test]
fn a_key_for_another_room_or_of_another_kind_goes_nowhere() {
    let calls = Calls::default();
    let room = room_id!("!call:localhost");
    let mut inputs = in_call(&calls, room);

    calls.on_to_device_events(&[
        decrypted(crate::rtc::RTC_ENCRYPTION_KEY, "!other:localhost"),
        decrypted(crate::rtc::RTC_ENCRYPTION_KEY, "not a room"),
        decrypted("m.room_key", room.as_str()),
    ]);

    assert_eq!(keys_routed(&mut inputs), []);
}

fn told(index: u8, identity: Option<&str>) -> CallMediaKeyData {
    CallMediaKeyData {
        room_id: "!call:localhost".to_owned(),
        participant_identity: identity.map(str::to_owned),
        index,
        key: format!("key {index}"),
        unverified_device: false,
    }
}

#[test]
fn the_keys_of_an_earlier_call_in_the_room_neither_land_nor_wipe_the_current_ones() {
    let calls = Calls::default();
    let room = room_id!("!call:localhost");
    let (media, _inputs) = mpsc::unbounded_channel();
    let earlier = calls.join_for_media_keys(room, media.clone());
    let current = calls.join_for_media_keys(room, media);

    assert!(calls.note_media_key(room, current, told(0, None)));
    assert!(!calls.note_media_key(room, earlier, told(5, Some("bob"))));
    calls.forget_media_keys(room, earlier);

    let known = calls.media_keys().get(room).map(|(_, keys)| keys.clone());
    assert_eq!(known, Some(vec![told(0, None)]));
    calls.forget_media_keys(room, current);
    assert!(calls.media_keys().get(room).is_none());
}

#[test]
fn only_the_latest_own_key_and_the_latest_of_each_participant_and_index_are_kept() {
    let calls = Calls::default();
    let room = room_id!("!call:localhost");
    let (media, _inputs) = mpsc::unbounded_channel();
    let call = calls.join_for_media_keys(room, media);

    for key in [
        told(0, None),
        told(0, Some("bob")),
        told(1, Some("bob")),
        told(1, None),
        CallMediaKeyData {
            key: "replaced".to_owned(),
            ..told(0, Some("bob"))
        },
    ] {
        calls.note_media_key(room, call, key);
    }

    let known = calls.media_keys().get(room).map(|(_, keys)| keys.clone());
    assert_eq!(
        known,
        Some(vec![
            told(1, Some("bob")),
            told(1, None),
            CallMediaKeyData {
                key: "replaced".to_owned(),
                ..told(0, Some("bob"))
            },
        ])
    );
}

// The courier

type Attempt = (Shipment, oneshot::Sender<Result<(), CryptoError>>);

/// Says when to try again whenever the test says so.
struct Prompted(mpsc::UnboundedReceiver<()>);

impl Again for Prompted {
    fn arm(&mut self) {
        while self.0.try_recv().is_ok() {}
    }

    async fn wanted(&mut self) {
        if self.0.recv().await.is_none() {
            std::future::pending::<()>().await;
        }
    }
}

struct Courier {
    orders: mpsc::UnboundedSender<Order>,
    attempts: mpsc::UnboundedReceiver<Attempt>,
    again: mpsc::UnboundedSender<()>,
    running: tokio::task::JoinHandle<()>,
}

fn start_courier() -> Courier {
    let (orders, taken) = mpsc::unbounded_channel();
    let (attempted, attempts) = mpsc::unbounded_channel::<Attempt>();
    let (again, prompts) = mpsc::unbounded_channel();
    let send = move |shipment: Shipment| {
        let attempted = attempted.clone();
        async move {
            let (answer, answered) = oneshot::channel();
            let _ = attempted.send((shipment, answer));
            answered.await.unwrap_or(Err(CryptoError::Closed))
        }
    };
    let running = tokio::spawn(courier(taken, send, Prompted(prompts)));
    Courier {
        orders,
        attempts,
        again,
        running,
    }
}

impl Courier {
    fn order(&self, order: Order) {
        must(self.orders.send(order).map_err(|_| "the courier is gone"));
    }

    async fn attempt(&mut self) -> Attempt {
        match self.attempts.recv().await {
            Some(attempt) => attempt,
            None => panic!("the courier is gone"),
        }
    }

    async fn no_attempt(&mut self) {
        tokio::task::yield_now().await;
        for _ in 0..16 {
            tokio::task::yield_now().await;
        }
        assert!(self.attempts.try_recv().is_err(), "something was sent");
    }
}

fn bob() -> Recipient {
    Recipient {
        user_id: owned_user_id!("@bob:localhost"),
        device_id: "BOB".to_owned(),
        member_id: "bob".to_owned(),
        since: None,
    }
}

fn carol() -> Recipient {
    Recipient {
        user_id: owned_user_id!("@carol:localhost"),
        device_id: "CAROL".to_owned(),
        member_id: "carol".to_owned(),
        since: None,
    }
}

fn ship(index: u8, to: &[Recipient]) -> Order {
    Order::Ship {
        parcel: Parcel {
            member_id: "own".to_owned(),
            key: must(MediaKey::generate(index)),
        },
        to: to.iter().cloned().collect(),
    }
}

fn shipped(attempt: &Attempt) -> (u8, &'static str, Vec<String>) {
    let (shipment, _) = attempt;
    let to = shipment
        .to
        .iter()
        .map(|recipient| recipient.device_id.clone())
        .collect();
    (shipment.parcel.key.index, shipment.event_type, to)
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn orders_are_taken_while_a_message_is_under_way_and_ending_drops_it() {
    let mut courier = start_courier();
    courier.order(ship(0, &[bob(), carol()]));
    let (_, hanging) = courier.attempt().await;

    courier.order(Order::Present([bob()].into()));
    courier.order(ship(1, &[bob()]));
    must(hanging.send(Ok(())).map_err(|_| "the attempt is gone"));
    // The other kind of message of key 0 is no longer owed to Carol, who left.
    let second = courier.attempt().await;
    assert_eq!(
        shipped(&second),
        (0, ELEMENT_ENCRYPTION_KEYS, vec!["BOB".to_owned()])
    );

    let Courier {
        orders, running, ..
    } = courier;
    drop(orders);
    must(running.await);
    assert!(second.1.is_closed());
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn a_message_that_failed_for_now_goes_again_when_wanted_and_not_before() {
    let mut courier = start_courier();
    courier.order(ship(0, &[bob()]));
    let (shipment, answer) = courier.attempt().await;
    must(
        answer
            .send(Err(CryptoError::Outrun))
            .map_err(|_| "the attempt is gone"),
    );

    courier.order(Order::Present([bob()].into()));
    courier.no_attempt().await;
    must(courier.again.send(()).map_err(|_| "the courier is gone"));

    let (again, answer) = courier.attempt().await;
    assert_eq!(again, shipment);
    must(answer.send(Ok(())).map_err(|_| "the attempt is gone"));
    let (next, _) = courier.attempt().await;
    assert_eq!(next.event_type, ELEMENT_ENCRYPTION_KEYS);
}

#[tokio::test(crate = "crate::testing::scoped", start_paused = true)]
async fn a_message_that_failed_for_good_does_not_go_again() {
    let mut courier = start_courier();
    courier.order(ship(0, &[bob()]));
    let (first, answer) = courier.attempt().await;
    must(
        answer
            .send(Err(CryptoError::Closed))
            .map_err(|_| "the attempt is gone"),
    );

    let (next, _) = courier.attempt().await;

    assert_eq!(first.event_type, RTC_ENCRYPTION_KEY);
    assert_eq!(next.event_type, ELEMENT_ENCRYPTION_KEYS);
}
