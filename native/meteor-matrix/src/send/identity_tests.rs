//! Messages held back from members whose verified identity was replaced, as
//! told by what reaches the server.

use super::{
    SendFailure, SendOutcome, SendTarget, SendUpdate,
    request::ChangedIdentity,
    send_tests::{Chat, ROOM, decrypts, read_as, text},
};
use crate::error::OpError;
use crate::{
    crypto::{
        pause,
        test_server::{ALICE, BOB, TestDevice, owned_user},
    },
    runtime::testing::{member, new_room},
};
use matrix_sdk_crypto::UserIdentity;
use meteor_dto::{ChatSendFailureData, UserVerificationStatusData};
use meteor_net::SendOptions;
use meteor_store::SendKind;
use meteor_timeline::item::LocalSendState;
use ruma::{OwnedTransactionId, RoomId, room_id};
use serde_json::json;

const KEY_DELIVERY: &str = "/sendToDevice/";
const CAROL: &str = "@carol:localhost";
const ENCRYPTED_EVENT: &str = "/send/m.room.encrypted";

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

async fn bootstrapped(device: &TestDevice) {
    must(
        device
            .driver
            .bootstrap_cross_signing_if_needed(&device.net, &device.outgoing, None)
            .await,
    );
}

/// Has Alice fetch Bob's keys, and returns once she took them in.
async fn learn_bobs_keys(chat: &Chat) {
    let bob = owned_user(BOB);
    let guard = must(chat.session.crypto.guard().await);
    must(guard.update_tracked_users([&*bob]).await);
    drop(guard);
    let outgoing = chat.session.security.outgoing();
    must(outgoing.query_users([&*bob].into_iter()).await);
}

async fn bobs_identity(chat: &Chat) -> UserIdentity {
    let machine = chat.session.crypto.machine();
    let identity = must(machine.get_identity(&owned_user(BOB), None).await);
    identity.unwrap_or_else(|| panic!("Alice knows no identity of Bob"))
}

/// Bob in the room with an identity, and Alice who knows it.
async fn bob_with_identity(chat: &Chat) -> TestDevice {
    let bob = chat.bob().await;
    bootstrapped(&bob).await;
    learn_bobs_keys(chat).await;
    bob
}

async fn verified_bob(chat: &Chat) {
    let UserIdentity::Other(identity) = bobs_identity(chat).await else {
        panic!("Bob is Alice");
    };
    let signature = must(identity.verify().await);
    must(
        chat.session
            .net
            .send_with(signature, SendOptions::until_cancelled())
            .await,
    );
    learn_bobs_keys(chat).await;
    assert!(bobs_identity(chat).await.is_verified());
}

/// Bob starts over on a new device with a new identity, which Alice learns of.
async fn bob_resets(chat: &Chat) -> TestDevice {
    chat.app.server.state().forget_signing_keys(BOB);
    let phone = TestDevice::new(&chat.app.server, BOB, "BOBPHONE").await;
    must(phone.outgoing.send_pending().await);
    bootstrapped(&phone).await;
    learn_bobs_keys(chat).await;
    phone
}

fn chat_room() -> &'static RoomId {
    super::send_tests::room()
}

fn bob_changed() -> SendFailure {
    SendFailure::VerifiedIdentityChanged(vec![ChangedIdentity {
        user_id: owned_user(BOB),
        display_name: "Bob".to_owned(),
    }])
}

async fn queued(chat: &Chat, room_id: &RoomId, body: &str) -> OwnedTransactionId {
    let target = super::SendTarget::room(room_id.to_owned());
    must(chat.messages.send_text(&target, text(body), None).await)
}

/// Alice, who verified Bob, after he reset his identity.
async fn verified_bob_reset(name: &str) -> (Chat, TestDevice) {
    let chat = Chat::in_room(name, true).await;
    bob_with_identity(&chat).await;
    verified_bob(&chat).await;
    let phone = bob_resets(&chat).await;
    (chat, phone)
}

fn bodies_reaching(chat: &Chat, room_id: &RoomId) -> usize {
    let events = chat.events();
    events
        .iter()
        .filter(|e| e.room_id == room_id.as_str())
        .count()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_is_held_back_from_a_verified_member_with_a_new_identity() {
    let (chat, _phone) = verified_bob_reset("send-identity-held").await;
    let deliveries = chat.app.server.requests.count(KEY_DELIVERY);

    let outcome = chat.send("secret").await;

    assert_eq!(outcome, SendOutcome::Failed(bob_changed()));
    assert_eq!(chat.app.server.requests.count(KEY_DELIVERY), deliveries);
    assert_eq!(chat.app.server.requests.count(ENCRYPTED_EVENT), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_timeline_says_whose_identity_held_the_message_back() {
    let (chat, _phone) = verified_bob_reset("send-identity-echo").await;
    let mut updates = chat.session.send.subscribe();
    let txn_id = queued(&chat, chat_room(), "secret").await;

    let failure = loop {
        match must(updates.recv().await) {
            super::SendUpdate::Echo(echo) if echo.transaction_id == txn_id => {
                if let LocalSendState::Failed(failure) = echo.state {
                    break failure;
                }
            }
            super::SendUpdate::Sent { transaction_id, .. } if transaction_id == txn_id => {
                panic!("the message was sent");
            }
            _ => {}
        }
    };

    let Some(ChatSendFailureData::VerifiedIdentityChanged { users }) = failure else {
        panic!("{failure:?}");
    };
    assert_eq!(users.len(), 1);
    assert_eq!(users[0].user_id, BOB);
    assert_eq!(users[0].display_name, "Bob");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn withdrawing_the_verification_lets_the_held_back_messages_go_in_order() {
    let (chat, phone) = verified_bob_reset("send-identity-withdrawn").await;
    let mut updates = chat.session.send.subscribe();
    let first = queued(&chat, chat_room(), "first").await;
    let outcome = must(chat.session.send.outcome(&mut updates, &first).await);
    assert_eq!(outcome, SendOutcome::Failed(bob_changed()));
    let second = queued(&chat, chat_room(), "second").await;
    let blocked = chat.session.security.user_verification_status(BOB).await;
    assert_eq!(
        blocked.status,
        UserVerificationStatusData::VerificationViolation
    );
    assert_eq!(bodies_reaching(&chat, chat_room()), 0);

    must(chat.session.security.acknowledge_identity_change(BOB).await);
    must(chat.messages.retry(&first).await);
    let outcome = must(chat.session.send.outcome(&mut updates, &second).await);

    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");
    let events = chat.events();
    assert_eq!(events.len(), 2);
    for event in &events {
        assert!(decrypts(&phone, event).await);
    }
    let bodies: Vec<_> = events.iter().map(|event| event.txn_id.as_str()).collect();
    assert_eq!(bodies, [first.as_str(), second.as_str()]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn verifying_the_new_identity_lets_the_held_back_message_go_on_retry() {
    let (chat, phone) = verified_bob_reset("send-identity-reverified").await;
    let mut updates = chat.session.send.subscribe();
    let first = queued(&chat, chat_room(), "first").await;
    let outcome = must(chat.session.send.outcome(&mut updates, &first).await);
    assert_eq!(outcome, SendOutcome::Failed(bob_changed()));

    verified_bob(&chat).await;
    must(chat.messages.retry(&first).await);
    let outcome = must(chat.session.send.outcome(&mut updates, &first).await);

    let SendOutcome::Sent(event_id) = outcome else {
        panic!("{outcome:?}");
    };
    assert!(decrypts(&phone, &chat.event(&event_id)).await);
}

/// An edit has no bubble of its own: the timeline shows its failure on the
/// message it edits, which is where it is retried.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_held_back_edit_goes_out_on_retry_once_the_verification_is_withdrawn() {
    let chat = Chat::in_room("send-identity-edit", true).await;
    bob_with_identity(&chat).await;
    verified_bob(&chat).await;
    let event_id = chat.sent("before").await;
    let mut updates = chat.session.send.subscribe();
    let echo = chat.event(&event_id).as_synced();
    let update = json!({ "required_state": [], "timeline": [echo] });
    chat.app.sync_rooms(json!({ ROOM: update })).await;
    while !matches!(must(updates.recv().await), SendUpdate::Gone { .. }) {}
    let phone = bob_resets(&chat).await;

    let target = SendTarget::room(chat_room().to_owned());
    must(
        chat.messages
            .edit_message(&target, &event_id, text("after"))
            .await,
    );
    let edit = loop {
        if let SendUpdate::Echo(echo) = must(updates.recv().await)
            && echo.kind == SendKind::Edit
        {
            break echo.transaction_id;
        }
    };
    let outcome = must(chat.session.send.outcome(&mut updates, &edit).await);
    assert_eq!(outcome, SendOutcome::Failed(bob_changed()));
    assert_eq!(bodies_reaching(&chat, chat_room()), 1);

    must(chat.session.security.acknowledge_identity_change(BOB).await);
    must(chat.messages.retry(&edit).await);
    let outcome = must(chat.session.send.outcome(&mut updates, &edit).await);

    let SendOutcome::Sent(edit_id) = outcome else {
        panic!("{outcome:?}");
    };
    let read = read_as(&phone, &chat.event(&edit_id)).await;
    assert_eq!(read["content"]["m.new_content"]["body"], "after");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_held_back_message_can_be_discarded() {
    let (chat, _phone) = verified_bob_reset("send-identity-discarded").await;
    let mut updates = chat.session.send.subscribe();
    let first = queued(&chat, chat_room(), "first").await;
    let outcome = must(chat.session.send.outcome(&mut updates, &first).await);
    assert_eq!(outcome, SendOutcome::Failed(bob_changed()));

    must(chat.messages.discard(&first).await);

    assert!(!must(chat.messages.is_queued(&first).await));
    assert_eq!(bodies_reaching(&chat, chat_room()), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_identity_of_someone_never_verified_holds_nothing_back() {
    let chat = Chat::in_room("send-identity-unverified", true).await;
    bob_with_identity(&chat).await;
    let phone = bob_resets(&chat).await;
    assert!(!bobs_identity(&chat).await.was_previously_verified());

    let event_id = chat.sent("hello").await;

    assert!(decrypts(&phone, &chat.event(&event_id)).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_without_the_changed_member_goes_on_sending() {
    let (chat, _phone) = verified_bob_reset("send-identity-other-room").await;
    let other = room_id!("!other:localhost");
    chat.app
        .server
        .state()
        .members
        .insert(other.to_string(), vec![member(ALICE, "join", None)]);
    let synced = vec![member(ALICE, "join", None)];
    chat.app
        .sync_rooms(json!({ other.as_str(): new_room(synced, true) }))
        .await;
    let mut updates = chat.session.send.subscribe();
    let held = queued(&chat, chat_room(), "held").await;
    let outcome = must(chat.session.send.outcome(&mut updates, &held).await);
    assert_eq!(outcome, SendOutcome::Failed(bob_changed()));

    let elsewhere = queued(&chat, other, "elsewhere").await;
    let outcome = must(chat.session.send.outcome(&mut updates, &elsewhere).await);

    assert!(matches!(outcome, SendOutcome::Sent(_)), "{outcome:?}");
    assert_eq!(bodies_reaching(&chat, other), 1);
    assert_eq!(bodies_reaching(&chat, chat_room()), 0);
}

/// Bob's new identity arriving through another task's key query while Alice
/// picks who gets the room key, and a session with his new device set up
/// right after, as another room's message does. The query has to wait for
/// the key to be shared, or the key would reach the new device unchecked.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_identity_arriving_while_the_key_is_shared_waits_for_it() {
    let chat = Chat::in_room("send-identity-race", true).await;
    bob_with_identity(&chat).await;
    verified_bob(&chat).await;
    let checked = pause::arm("crypto.key_share.recipients_checked");

    let send = chat.send("secret");
    tokio::pin!(send);
    tokio::select! {
        outcome = &mut send => panic!("{outcome:?} before the recipients were checked"),
        () = checked.until_arrived() => {}
    }
    chat.app.server.state().forget_signing_keys(BOB);
    let phone = TestDevice::new(&chat.app.server, BOB, "BOBPHONE").await;
    must(phone.outgoing.send_pending().await);
    bootstrapped(&phone).await;
    let query_waits = pause::arm("crypto.identities.update_waits");
    let learning = learn_bobs_keys(&chat);
    tokio::pin!(learning);
    let learnt = tokio::select! {
        () = &mut learning => true,
        () = query_waits.until_arrived() => false,
    };
    let outgoing = chat.session.security.outgoing();
    must(
        outgoing
            .establish_sessions([&*owned_user(BOB)].into_iter())
            .await,
    );
    query_waits.release();
    checked.release();
    let outcome = match learnt {
        true => send.await,
        false => tokio::join!(send, learning).0,
    };

    let SendOutcome::Sent(event_id) = outcome else {
        panic!("{outcome:?}");
    };
    assert!(!decrypts(&phone, &chat.event(&event_id)).await);
    assert!(bobs_identity(&chat).await.has_verification_violation());
    let next = chat.send("after").await;
    assert_eq!(next, SendOutcome::Failed(bob_changed()));
}

async fn verification_with(chat: &Chat, user: &str) -> Result<String, OpError> {
    let security = &chat.session.security;
    security
        .start_user_verification(user, false, async { Ok(ROOM.to_owned()) })
        .await
}

/// Verifying Bob again is the other way out of what holds messages back, so
/// its steps have to reach his new identity, and only they.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_new_identity_can_be_verified_while_messages_to_it_are_held_back() {
    let (chat, phone) = verified_bob_reset("send-identity-verify-steps").await;
    chat.encrypted_on_the_server();

    let flow_id = must(verification_with(&chat, BOB).await);
    must(
        chat.session
            .security
            .cancel_verification(BOB, &flow_id)
            .await,
    );
    must(chat.session.security.outgoing().send_pending().await);

    let events = chat.events();
    let request = read_as(&phone, &events[0]).await;
    assert_eq!(request["content"]["msgtype"], "m.key.verification.request");
    let cancel = read_as(&phone, &events[1]).await;
    assert_eq!(cancel["type"], "m.key.verification.cancel");
    assert_eq!(
        chat.send("message").await,
        SendOutcome::Failed(bob_changed())
    );
}

/// Verifying someone else in the room is no way past Bob's new identity.
#[tokio::test(crate = "crate::testing::scoped")]
async fn verifying_another_member_holds_back_from_a_new_identity_all_the_same() {
    let (chat, phone) = verified_bob_reset("send-identity-verify-other").await;
    let carol = TestDevice::new(&chat.app.server, CAROL, "CAROL").await;
    must(carol.outgoing.send_pending().await);
    bootstrapped(&carol).await;
    chat.encrypted_on_the_server();
    chat.server_members(vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
        member(CAROL, "join", None),
    ]);

    let started = verification_with(&chat, CAROL).await;

    assert!(started.is_err(), "{started:?}");
    assert!(chat.events().is_empty());
    assert_eq!(chat.app.server.requests.count(ENCRYPTED_EVENT), 0);
    drop(phone);
}
