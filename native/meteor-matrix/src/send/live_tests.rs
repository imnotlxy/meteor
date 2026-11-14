//! Sending against a real homeserver, read back by another real device:
//!
//! ```text
//! METEOR_TEST_HOMESERVER=http://127.0.0.1:PORT \
//!     cargo nextest run -p meteor-matrix --run-ignored only -E 'test(/send::live_/)'
//! ```
//!
//! The homeserver needs the accounts `tpl1`, `tpl2` and `tpl3`, each with its
//! name and `-pass` as password, as those of `mt-hs` have. Keeping sync away is
//! how the messages get ahead of it, so nothing here depends on how fast a
//! server is. Servers differ in what they report of a member who joins, so
//! the test of that means something on Synapse and on Continuwuity alike.

use super::{OutgoingMentions, OutgoingText, RoomMessages, SendOutcome, SendTarget};
use crate::{
    accounts::{AccountManager, PasswordLogin, SyncPolicy},
    crypto::{
        Holder, Round, pause,
        test_server::{TestDevice, restored_net},
    },
    ops::{NewRoom, create_room},
    runtime::{
        MatrixRuntime, Session,
        testing::{Heards, SessionEnder},
    },
    testing::scratch_dir,
};
use matrix_sdk_crypto::{
    DecryptionSettings, TrustRequirement, types::events::room::encrypted::EncryptedEvent,
};
use meteor_dto::{JoinRuleData, NewRoomAccessData};
use meteor_net::{AuthFlow, SessionStore};
use meteor_store::{SendKind, SendStage};
use ruma::{
    EventId, OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, UserId,
    api::{
        Direction,
        client::{
            filter::RoomEventFilter, membership::join_room_by_id, message::get_message_events,
            room::get_room_event,
        },
    },
    events::{StateEventType, room::member::MembershipState},
    serde::Raw,
};
use serde_json::Value;
use std::{env, path::Path, sync::Arc};
use tokio::sync::broadcast::error::RecvError;

const HOMESERVER: &str = "METEOR_TEST_HOMESERVER";

pub(crate) fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

pub(crate) fn homeserver() -> String {
    match env::var(HOMESERVER) {
        Ok(url) => url,
        Err(_) => panic!("set {HOMESERVER} to a private homeserver"),
    }
}

pub(crate) fn text(body: &str) -> OutgoingText {
    OutgoingText {
        body: body.to_owned(),
        formatted_body: None,
        mentions: OutgoingMentions::default(),
        is_emote: false,
    }
}

/// A new device of `tpl2`, keys uploaded, that has yet to share a room.
async fn reader(dir: &Path) -> (TestDevice, OwnedUserId) {
    reader_named("tpl2", dir).await
}

async fn reader_named(name: &str, dir: &Path) -> (TestDevice, OwnedUserId) {
    let flow = must(AuthFlow::discover(&homeserver()).await);
    let password = format!("{name}-pass");
    let Ok(login) = flow.password_login(name, &password, None).await else {
        panic!("logging in failed");
    };
    let store = SessionStore::at(dir.to_path_buf());
    must(store.save(&format!("{}/", homeserver()), login.session.clone()));
    let meta = login.session.meta();
    let device = TestDevice::with_net(
        dir,
        restored_net(dir),
        meta.user_id.as_str(),
        meta.device_id.as_str(),
        Holder::MainApp,
    )
    .await;
    must(device.outgoing.send_pending().await);
    (device, meta.user_id.clone())
}

/// `tpl1` as the app runs it, not syncing until told.
async fn sender(dir: &Path) -> (Arc<AccountManager>, Arc<Session>) {
    let ender = SessionEnder::default();
    let runtime = MatrixRuntime::new(ender.callback()).with_sync_on_request();
    let manager = AccountManager::new(
        Arc::new(Heards::default()),
        Arc::new(runtime),
        SyncPolicy::ForegroundOnly,
    );
    manager.configure(dir.to_path_buf()).await;
    let login = PasswordLogin {
        homeserver_url: homeserver(),
        username: "tpl1".to_owned(),
        password: "tpl1-pass".to_owned(),
        device_id: None,
        expected_user_id: None,
    };
    must(manager.password_login(&manager.issue(None), login).await);
    let session = manager.foreground().and_then(|account| account.session());
    let Some(session) = session else {
        panic!("no account is running");
    };
    session.sync.encryption_set_up_tried().await;
    (manager, session)
}

pub(crate) async fn created_room(manager: &AccountManager, invited: OwnedUserId) -> OwnedRoomId {
    let Some(account) = manager.foreground() else {
        panic!("no account is running");
    };
    let new = NewRoom {
        name: "Sent ahead of sync".to_owned(),
        topic: None,
        alias: None,
        invitees: vec![invited.to_string()],
        access: NewRoomAccessData {
            join_rule: JoinRuleData::Invite,
            publish_in_directory: false,
        },
        is_encrypted: true,
        parent_space: None,
    };
    let created = must(create_room(&account, new).await);
    must(RoomId::parse(created.room_id))
}

pub(crate) async fn sent(messages: &RoomMessages, target: &SendTarget, body: &str) -> OwnedEventId {
    let outcome = messages.send_text_and_wait(target, text(body), None).await;
    match must(outcome) {
        SendOutcome::Sent(event_id) => event_id,
        other => panic!("{body}: {other:?}"),
    }
}

async fn as_read_by(reader: &TestDevice, room_id: &RoomId, event: &Value) -> Value {
    let raw = must(Raw::new(event)).cast_unchecked::<EncryptedEvent>();
    let settings = DecryptionSettings {
        sender_device_trust_requirement: TrustRequirement::Untrusted,
    };
    let machine = reader.driver.machine();
    let decrypted = machine.decrypt_room_event(&raw, room_id, &settings).await;
    must(must(decrypted).event.deserialize_as_unchecked())
}

async fn on_server(device: &TestDevice, room_id: &RoomId, event_id: &EventId) -> Value {
    let request = get_room_event::v3::Request::new(room_id.to_owned(), event_id.to_owned());
    let response = must(device.net.send(request).await);
    must(response.event.deserialize_as_unchecked())
}

async fn takes_in_keys(device: &TestDevice, wanted: usize) {
    let mut sync = device.e2ee_sync().await;
    while device.room_key_count().await < wanted {
        let Round::Applied(_) = must(sync.round().await) else {
            panic!("the round failed");
        };
        must(device.outgoing.send_pending().await);
    }
}

/// Returns once sync brought the room's state over.
pub(crate) async fn synced(session: &Session, room_id: &RoomId) {
    let mut changes = session.rooms.subscribe();
    session.sync.start_syncing();
    loop {
        let read_room = room_id.to_owned();
        let state = session
            .store
            .read(move |tx| tx.state_event(&read_room, &StateEventType::RoomEncryption, ""))
            .await;
        if must(state).is_some() {
            return;
        }
        match changes.recv().await {
            Ok(_) | Err(RecvError::Lagged(_)) => {}
            Err(RecvError::Closed) => panic!("the rooms went away"),
        }
    }
}

/// Returns once sync brought `user_id` joining the room.
pub(crate) async fn saw_join(session: &Session, room_id: &RoomId, user_id: &UserId) {
    let mut changes = session.rooms.subscribe();
    loop {
        let (room, user) = (room_id.to_owned(), user_id.to_owned());
        let member = session.store.read(move |tx| tx.member(&room, &user)).await;
        if must(member).is_some_and(|member| member.membership == MembershipState::Join) {
            return;
        }
        match changes.recv().await {
            Ok(_) | Err(RecvError::Lagged(_)) => {}
            Err(RecvError::Closed) => panic!("the rooms went away"),
        }
    }
}

pub(crate) async fn drained(session: &Session) {
    let mut updates = session.send.subscribe();
    loop {
        let rows = must(session.store.read(|tx| tx.all_sends()).await);
        assert!(
            !rows.iter().any(|row| row.stage == SendStage::Failed),
            "{rows:?}"
        );
        if rows.iter().all(|row| row.stage == SendStage::Sent) {
            return;
        }
        match updates.recv().await {
            Ok(_) | Err(RecvError::Lagged(_)) => {}
            Err(RecvError::Closed) => panic!("the queue went away"),
        }
    }
}

async fn timeline(device: &TestDevice, room_id: &RoomId) -> Vec<Value> {
    let mut request = get_message_events::v3::Request::new(room_id.to_owned(), Direction::Backward);
    request.filter = RoomEventFilter::default();
    let response = must(device.net.send(request).await);
    let events = response.chunk.iter();
    events
        .map(|event| must(event.deserialize_as_unchecked()))
        .collect()
}

/// The reader's device doesn't exist yet when the sender first looks the
/// reader up, so joining is the one thing left to tell of it.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn live_a_member_who_logs_in_after_the_invite_reads_what_is_sent_once_joined() {
    let sender_dir = scratch_dir("send-live-late-sender");
    let reader_dir = scratch_dir("send-live-late-reader");
    let (manager, session) = sender(&sender_dir).await;
    let server = session.crypto.machine().user_id().server_name().to_owned();
    let invited = must(UserId::parse(format!("@tpl3:{server}")));
    let room_id = created_room(&manager, invited.clone()).await;
    let messages = RoomMessages::new(session.clone());
    let target = SendTarget::room(room_id.clone());
    synced(&session, &room_id).await;
    sent(&messages, &target, "before the login").await;

    let (reader, _) = reader_named("tpl3", &reader_dir).await;
    let join = join_room_by_id::v3::Request::new(room_id.clone());
    must(reader.net.send(join).await);
    saw_join(&session, &room_id, &invited).await;
    let event_id = sent(&messages, &target, "after the join").await;

    let machine = session.crypto.machine();
    let devices = must(machine.get_user_devices(&invited, None).await);
    assert!(
        devices.get(reader.driver.machine().device_id()).is_some(),
        "the sender never looked the new device up"
    );
    takes_in_keys(&reader, 1).await;
    let event = on_server(&reader, &room_id, &event_id).await;
    let read = as_read_by(&reader, &room_id, &event).await;
    assert_eq!(read["content"]["body"], "after the join");
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn live_a_room_gets_what_is_sent_before_and_after_its_first_sync() {
    let reader_dir = scratch_dir("send-live-reader");
    let sender_dir = scratch_dir("send-live-sender");
    let (bob, bob_id) = reader(&reader_dir).await;
    let (manager, session) = sender(&sender_dir).await;
    let messages = RoomMessages::new(session.clone());
    let room_id = created_room(&manager, bob_id).await;
    let target = SendTarget::room(room_id.clone());

    let early = sent(&messages, &target, "before any sync").await;

    must(
        bob.net
            .send(join_room_by_id::v3::Request::new(room_id.clone()))
            .await,
    );
    let event = on_server(&bob, &room_id, &early).await;
    assert_eq!(event["type"], "m.room.encrypted");
    assert!(!event.to_string().contains("before any sync"));
    takes_in_keys(&bob, 1).await;
    let read = as_read_by(&bob, &room_id, &event).await;
    assert_eq!(read["content"]["body"], "before any sync");

    synced(&session, &room_id).await;
    let later = sent(&messages, &target, "after the sync").await;
    let later_event = on_server(&bob, &room_id, &later).await;
    assert_eq!(
        event["content"]["session_id"],
        later_event["content"]["session_id"]
    );
    let read = as_read_by(&bob, &room_id, &later_event).await;
    assert_eq!(read["content"]["body"], "after the sync");

    must(messages.edit_message(&target, &later, text("edited")).await);
    let reacted = messages.toggle_reaction(&target, &later, "👍", None).await;
    assert!(must(reacted));
    drained(&session).await;
    must(messages.delete_message(&target, &early).await);
    drained(&session).await;

    let mut edits = Vec::new();
    let mut reactions = Vec::new();
    let mut redactions = Vec::new();
    for event in timeline(&bob, &room_id).await {
        match event["type"].as_str() {
            Some("m.room.encrypted") if event["content"].get("ciphertext").is_some() => {
                let read = as_read_by(&bob, &room_id, &event).await;
                if read["content"]["m.relates_to"]["rel_type"] == "m.replace" {
                    edits.push(read);
                }
            }
            Some("m.reaction") => reactions.push(event),
            Some("m.room.redaction") => redactions.push(event),
            _ => {}
        }
    }
    assert_eq!(edits.len(), 1, "{edits:?}");
    assert_eq!(edits[0]["content"]["m.new_content"]["body"], "edited");
    assert_eq!(
        edits[0]["content"]["m.relates_to"]["event_id"],
        later.as_str()
    );
    assert_eq!(reactions.len(), 1, "{reactions:?}");
    assert_eq!(reactions[0]["content"]["m.relates_to"]["key"], "👍");
    assert_eq!(redactions.len(), 1, "{redactions:?}");
    let redacted = on_server(&bob, &room_id, &early).await;
    assert!(
        redacted["content"].get("ciphertext").is_none(),
        "{redacted}"
    );
    manager.shutdown().await;
}

/// Servers keep one reaction per key and refuse a second one, which is what a
/// reaction put back has to stay clear of.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn live_a_reaction_toggled_quickly_ends_up_as_wanted() {
    let reader_dir = scratch_dir("send-live-toggle-reader");
    let sender_dir = scratch_dir("send-live-toggle-sender");
    let (bob, bob_id) = reader(&reader_dir).await;
    let (manager, session) = sender(&sender_dir).await;
    let messages = RoomMessages::new(session.clone());
    let room_id = created_room(&manager, bob_id).await;
    let target = SendTarget::room(room_id.clone());
    let message = sent(&messages, &target, "toggle me").await;
    must(
        bob.net
            .send(join_room_by_id::v3::Request::new(room_id.clone()))
            .await,
    );

    must(
        messages
            .toggle_reaction(&target, &message, "👍", None)
            .await,
    );
    drained(&session).await;
    for _ in 0..5 {
        must(
            messages
                .toggle_reaction(&target, &message, "👍", None)
                .await,
        );
        must(
            messages
                .toggle_reaction(&target, &message, "👍", None)
                .await,
        );
        drained(&session).await;
    }

    let events = timeline(&bob, &room_id).await;
    let reactions = events.iter().filter(|event| {
        event["type"] == "m.reaction" && event["content"]["m.relates_to"]["key"] == "👍"
    });
    assert_eq!(reactions.count(), 1, "{events:?}");

    let mut updates = session.send.subscribe();
    let taken_back = messages.send_text(&target, text("taken back"), None).await;
    let taken_back = must(taken_back);
    let outcome = must(session.send.outcome(&mut updates, &taken_back).await);
    let SendOutcome::Sent(event_id) = outcome else {
        panic!("{outcome:?}");
    };
    must(messages.discard(&taken_back).await);
    drained(&session).await;
    let redacted = on_server(&bob, &room_id, &event_id).await;
    assert!(
        redacted["content"].get("ciphertext").is_none(),
        "{redacted}"
    );
    manager.shutdown().await;
}

/// Returns once the queue has a reaction through to the server.
async fn a_reaction_sent(session: &Session) {
    let mut updates = session.send.subscribe();
    loop {
        let rows = must(session.store.read(|tx| tx.all_sends()).await);
        let reaction_sent = rows
            .iter()
            .any(|row| row.kind == SendKind::Reaction && row.stage == SendStage::Sent);
        if reaction_sent {
            return;
        }
        match updates.recv().await {
            Ok(_) | Err(RecvError::Lagged(_)) => {}
            Err(RecvError::Closed) => panic!("the queue went away"),
        }
    }
}

/// Reactions to messages of one room go out together rather than one after
/// another: with the first of them held before it goes out, another one gets
/// through. On a server that limits how fast an account may send, most of
/// them are turned away at first. Each has to arrive once all the same.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
#[ignore = "needs METEOR_TEST_HOMESERVER"]
async fn live_a_backlog_of_reactions_in_one_room_arrives_once_each() {
    const KEYS: [&str; 12] = [
        "👍", "❤️", "😂", "🎉", "😮", "😢", "🔥", "👀", "✅", "🙏", "💯", "🚀",
    ];
    let reader_dir = scratch_dir("send-live-backlog-reader");
    let sender_dir = scratch_dir("send-live-backlog-sender");
    let (bob, bob_id) = reader(&reader_dir).await;
    let (manager, session) = sender(&sender_dir).await;
    let messages = RoomMessages::new(session.clone());
    let room_id = created_room(&manager, bob_id).await;
    let target = SendTarget::room(room_id.clone());
    let reacted_to = [
        sent(&messages, &target, "react to me").await,
        sent(&messages, &target, "and to me").await,
    ];
    must(
        bob.net
            .send(join_room_by_id::v3::Request::new(room_id.clone()))
            .await,
    );

    let first_held = pause::arm("send.put");

    for message in &reacted_to {
        for key in KEYS {
            must(messages.toggle_reaction(&target, message, key, None).await);
        }
    }
    first_held.until_arrived().await;
    a_reaction_sent(&session).await;
    first_held.release();
    drained(&session).await;

    let mut request = get_message_events::v3::Request::new(room_id.clone(), Direction::Backward);
    request.limit = 100u32.into();
    let events = must(bob.net.send(request).await).chunk;
    let mut arrived = Vec::new();
    for event in &events {
        let event: Value = must(event.deserialize_as_unchecked());
        if event["type"] == "m.reaction" {
            let relation = &event["content"]["m.relates_to"];
            arrived.push((
                relation["event_id"].to_string(),
                relation["key"].to_string(),
            ));
        }
    }
    arrived.sort();
    let mut wanted: Vec<_> = reacted_to
        .iter()
        .flat_map(|message| KEYS.map(|key| (format!("\"{message}\""), format!("\"{key}\""))))
        .collect();
    wanted.sort();
    assert_eq!(arrived, wanted);
    manager.shutdown().await;
}
