//! The steps of a verification next to the queue, in a room that has one key
//! for both of them.

use super::{
    SendOutcome,
    limits::LimitScope,
    recovery_tests::{limited_for, unavailable, until},
    send_tests::{Chat, ROOM, decrypts, read_as, room, target, text},
};
use crate::{
    crypto::{
        CryptoError, pause,
        test_server::{ALICE, BOB, TestDevice},
    },
    runtime::{Session, reload_members, testing::member},
};
use meteor_net::SendOptions;
use ruma::{OwnedEventId, events::room::message::MessageType};
use serde_json::json;
use tokio::task::JoinHandle;

const KEY_DELIVERY: &str = "/sendToDevice/";
const ENCRYPTED_EVENT: &str = "/send/m.room.encrypted";
const CAROL: &str = "@carol:localhost";

#[derive(Clone, Copy)]
enum Sender {
    Queue,
    Machine,
}

impl Sender {
    fn starts_in(self, chat: &Chat) -> JoinHandle<OwnedEventId> {
        let messages = chat.messages.clone();
        let session = chat.session.clone();
        tokio::spawn(async move {
            match self {
                Self::Queue => {
                    let sent = messages
                        .send_text_and_wait(&target(), text("message"), None)
                        .await;
                    match sent {
                        Ok(SendOutcome::Sent(event_id)) => event_id,
                        other => panic!("{other:?}"),
                    }
                }
                Self::Machine => match verification_step(&session, "step").await {
                    Ok(event_id) => event_id,
                    Err(error) => panic!("{error:?}"),
                },
            }
        })
    }
}

async fn verification_step(session: &Session, body: &str) -> Result<OwnedEventId, CryptoError> {
    let security = &session.security;
    security
        .room_events
        .send_verification_request(security.outgoing(), room(), MessageType::text_plain(body))
        .await
}

async fn finished(sending: JoinHandle<OwnedEventId>) -> OwnedEventId {
    match sending.await {
        Ok(event_id) => event_id,
        Err(error) => panic!("{error}"),
    }
}

/// The second comes along while the key of the first is on its way, which is
/// when it would find the key unshared and share another.
async fn second_finds_the_key_of_the_first(name: &str, first: Sender, second: Sender) {
    let chat = Chat::in_room(name, true).await;
    let bob = chat.bob().await;
    chat.encrypted_on_the_server();
    // Finding members unseen so far ends any key, which isn't what this is about.
    let loaded = reload_members(&chat.session, room(), SendOptions::default()).await;
    assert!(loaded.is_ok(), "{loaded:?}");
    let requests = &chat.app.server.requests;
    let delivered_before = requests.count(KEY_DELIVERY);
    let key_delivery = requests.hold(KEY_DELIVERY);

    let first = first.starts_in(&chat);
    key_delivery.until_arrived().await;
    let at_the_key = pause::arm("send.key_turn");
    let second = second.starts_in(&chat);
    at_the_key.until_arrived().await;
    assert!(chat.session.send.gates().is_key_taken(room()));
    at_the_key.release();
    key_delivery.release();
    let first = finished(first).await;
    let second = finished(second).await;

    assert_eq!(chat.session_of(&first), chat.session_of(&second));
    assert_eq!(requests.count(KEY_DELIVERY), delivered_before + 1);
    assert!(decrypts(&bob, &chat.event(&first)).await);
    assert!(decrypts(&bob, &chat.event(&second)).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_verification_during_the_key_of_a_message_shares_it() {
    second_finds_the_key_of_the_first("send-key-queue", Sender::Queue, Sender::Machine).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_during_the_key_of_a_verification_shares_it() {
    second_finds_the_key_of_the_first("send-key-machine", Sender::Machine, Sender::Queue).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_steps_of_a_verification_arrive_in_order() {
    let chat = Chat::in_room("send-machine-order", true).await;
    let bob = chat.bob().await;
    chat.encrypted_on_the_server();
    let at_the_key = pause::arm("send.key_turn");

    let first = Sender::Machine.starts_in(&chat);
    at_the_key.until_arrived().await;
    let second = Sender::Machine.starts_in(&chat);
    tokio::task::yield_now().await;
    at_the_key.release();
    let first = finished(first).await;
    let second = finished(second).await;

    let events = chat.events();
    let order: Vec<_> = events.iter().map(|event| event.event_id.as_str()).collect();
    assert_eq!(order, [first.as_str(), second.as_str()]);
    assert!(decrypts(&bob, &chat.event(&first)).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_verification_in_a_new_direct_room_reaches_the_invited() {
    let chat = Chat::in_room("send-machine-invited", true).await;
    let bob = chat.bob().await;
    chat.encrypted_on_the_server();
    chat.server_members(vec![
        member(ALICE, "join", None),
        member(BOB, "invite", None),
    ]);

    let step = finished(Sender::Machine.starts_in(&chat)).await;

    assert!(decrypts(&bob, &chat.event(&step)).await);
}

/// Bob with what `start_user_verification` looks for, in a room Alice is in.
async fn verifiable_bob(chat: &Chat) -> TestDevice {
    let bob = chat.bob().await;
    let set_up = bob
        .driver
        .bootstrap_cross_signing_if_needed(&bob.net, &bob.outgoing, None)
        .await;
    assert!(set_up.is_ok(), "{set_up:?}");
    let sent = bob.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    chat.encrypted_on_the_server();
    bob
}

async fn verification_started(chat: &Chat) {
    let started = chat
        .session
        .security
        .start_user_verification(BOB, false, async { Ok(ROOM.to_owned()) })
        .await;
    assert!(started.is_ok(), "{started:?}");
}

async fn bob_got_the_request(chat: &Chat, bob: &TestDevice) {
    let events = chat.events();
    assert_eq!(events.len(), 1);
    let request = read_as(bob, &events[0]).await;
    assert_eq!(request["content"]["msgtype"], "m.key.verification.request");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_verification_gets_past_a_server_error_on_its_request() {
    let chat = Chat::in_room("send-machine-5xx", true).await;
    let bob = verifiable_bob(&chat).await;
    chat.fail_next(ENCRYPTED_EVENT, unavailable());

    verification_started(&chat).await;

    bob_got_the_request(&chat, &bob).await;
    let lines = chat.app.server.requests.lines();
    let tries: Vec<_> = lines
        .iter()
        .filter(|line| line.contains(ENCRYPTED_EVENT))
        .collect();
    assert_eq!(tries.len(), 2);
    assert_eq!(tries[0], tries[1], "the transaction has to stay the same");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_verification_gets_past_a_server_error_on_its_key() {
    let chat = Chat::in_room("send-machine-key-5xx", true).await;
    let bob = verifiable_bob(&chat).await;
    let delivered_before = chat.app.server.requests.count(KEY_DELIVERY);
    chat.fail_next(KEY_DELIVERY, unavailable());

    verification_started(&chat).await;

    bob_got_the_request(&chat, &bob).await;
    let tries = chat.app.server.requests.count(KEY_DELIVERY) - delivered_before;
    assert_eq!(tries, 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_on_the_key_of_a_verification_is_waited_out() {
    let chat = Chat::in_room("send-machine-key-429", true).await;
    let bob = chat.bob().await;
    chat.encrypted_on_the_server();
    chat.fail_next(KEY_DELIVERY, limited_for(1));

    let step = finished(Sender::Machine.starts_in(&chat)).await;

    assert!(decrypts(&bob, &chat.event(&step)).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_on_a_verification_holds_back_the_queue_too() {
    let chat = Chat::in_room("send-machine-429", false).await;
    chat.app
        .server
        .state()
        .failures
        .push(("/send/m.room.message", limited_for(1000)));
    let limits = chat.session.send.gates();

    let step = Sender::Machine.starts_in(&chat);
    until(|| {
        let limits = limits.limits();
        limits.last_closed_until(LimitScope::Events).is_some()
    })
    .await;
    let step = finished(step).await;

    assert_eq!(chat.events().len(), 1);
    assert_eq!(chat.event(&step).content["body"], "step");
}

/// Chat with Bob and Carol, the room's members loaded, with the key of a
/// message on its way when `changed` comes along for the verification.
struct KeyInTheAir {
    chat: Chat,
    bob: TestDevice,
    carol: TestDevice,
    message: OwnedEventId,
    step: OwnedEventId,
}

impl KeyInTheAir {
    async fn with_the_server_changed_to(name: &str, changed: impl FnOnce(&Chat)) -> Self {
        let chat = Chat::in_room(name, true).await;
        let bob = chat.bob().await;
        let carol = TestDevice::new(&chat.app.server, CAROL, "CAROL").await;
        let sent = carol.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
        chat.encrypted_on_the_server();
        chat.server_members(vec![
            member(ALICE, "join", None),
            member(BOB, "join", None),
            member(CAROL, "join", None),
        ]);
        let loaded = reload_members(&chat.session, room(), SendOptions::default()).await;
        assert!(loaded.is_ok(), "{loaded:?}");
        let key_delivery = chat.app.server.requests.hold(KEY_DELIVERY);

        let message = Sender::Queue.starts_in(&chat);
        key_delivery.until_arrived().await;
        changed(&chat);
        let at_the_key = pause::arm("send.key_turn");
        let step = Sender::Machine.starts_in(&chat);
        at_the_key.until_arrived().await;
        at_the_key.release();
        key_delivery.release();
        let message = finished(message).await;
        let step = finished(step).await;
        Self {
            chat,
            bob,
            carol,
            message,
            step,
        }
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn someone_gone_on_the_server_gets_no_key_from_then_on() {
    let room = KeyInTheAir::with_the_server_changed_to("send-view-members", |chat| {
        chat.server_members(vec![member(ALICE, "join", None), member(BOB, "join", None)]);
    })
    .await;
    let chat = &room.chat;

    assert_ne!(chat.session_of(&room.message), chat.session_of(&room.step));
    assert!(decrypts(&room.bob, &chat.event(&room.message)).await);
    assert!(decrypts(&room.carol, &chat.event(&room.message)).await);
    assert!(decrypts(&room.bob, &chat.event(&room.step)).await);
    assert!(!decrypts(&room.carol, &chat.event(&room.step)).await);

    chat.sync_state(vec![member(CAROL, "leave", None)]).await;
    let after = chat.sent("after").await;

    assert!(decrypts(&room.bob, &chat.event(&after)).await);
    assert!(!decrypts(&room.carol, &chat.event(&after)).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_visibility_the_store_has_not_heard_of_leaves_every_event_readable() {
    let room = KeyInTheAir::with_the_server_changed_to("send-view-visibility", |chat| {
        let key = (
            ROOM.to_owned(),
            "m.room.history_visibility".to_owned(),
            String::new(),
        );
        let content = json!({ "history_visibility": "joined" });
        chat.app.server.state().room_state.insert(key, content);
    })
    .await;
    let chat = &room.chat;
    let after = chat.sent("after").await;

    assert_ne!(chat.session_of(&room.message), chat.session_of(&room.step));
    assert_ne!(chat.session_of(&room.step), chat.session_of(&after));
    for event in [&room.message, &room.step, &after] {
        assert!(decrypts(&room.bob, &chat.event(event)).await);
        assert!(decrypts(&room.carol, &chat.event(event)).await);
    }
}
