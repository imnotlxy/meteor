//! Decrypting as events and keys arrive, in either order, and from whichever
//! process took the key in.

use super::super::room::INITIAL_EVENTS;
use super::settling_previews::{edit_of, rows_of, shows_edit_of_original, until_row};
use super::{Chat, ROOM, Writer, focused_on, must, room, text, thread_of};
use crate::crypto::{
    BackupPhase, CryptoDriver, Holder, KeyRequest, OutgoingRequests, UNDECRYPTABLE_GRACE, pause,
    test_server::{ALICE, BOB, NoRooms, TestDevice, TestServer, owned_device, owned_user},
};
use crate::runtime::testing::Heard;
use crate::runtime::{
    MatrixRuntime,
    testing::{App, SessionEnder},
};
use futures_util::{StreamExt, poll};
use matrix_sdk_crypto::{
    DecryptionSettings, EncryptionSettings, EncryptionSyncChanges, RoomEventDecryptionResult,
    TrustRequirement, UserIdentity,
    store::types::BackupDecryptionKey,
    vodozemac::{Curve25519PublicKey, pk_encryption::PkEncryption},
};
use meteor_net::{
    SendOptions,
    testing::{HeldAnswers, Route},
};
use meteor_store::MetaKey;
use meteor_sync::ROOMS_CONNECTION;
use ruma::{
    api::client::{sync::sync_events::DeviceLists, to_device::send_event_to_device},
    event_id,
    events::{AnyToDeviceEvent, room::message::RoomMessageEventContent},
    serde::{Base64, Raw, base64::Standard},
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};

fn plain(body: &str) -> Value {
    json!({ "msgtype": "m.text", "body": body })
}

fn utd(message: &Value) -> bool {
    message["content"]["kind"] == "unableToDecrypt"
}

/// Holds back to-device events, as if the key had yet to arrive.
fn hold_keys(chat: &Chat) {
    chat.app.server.state().to_device_limit = Some(0);
}

fn release_keys(chat: &Chat) {
    chat.app.server.state().to_device_limit = None;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_reads_as_soon_as_its_key_arrives() {
    let chat = Chat::start("late-key", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 1 && utd(&shown[0]))
        .await;

    release_keys(&chat);

    chat.until_bodies(&target, &["secret"]).await;
    assert!(!utd(&chat.shown(&target)[0]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_retries_only_the_events_of_its_session() {
    let chat = Chat::start("exact-key", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (first, first_session) = bob.encrypted("$first", plain("first"), 1).await;
    release_keys(&chat);
    let target = chat.open().await;
    chat.say(vec![first]).await;
    chat.until_bodies(&target, &["first"]).await;

    bob.new_session().await;
    let (second, second_session) = bob.encrypted("$second", plain("second"), 2).await;
    assert_ne!(first_session, second_session);
    chat.say(vec![second]).await;
    chat.until_shown(&target, |shown| shown.len() == 2).await;

    let waiting = must(
        chat.session
            .store
            .read(|tx| tx.undecrypted_sessions())
            .await,
    );
    assert_eq!(waiting, [(room().to_owned(), second_session)]);
    assert!(utd(&chat.shown(&target)[1]));
}

/// Takes in what the server keeps for the device, as a push process would.
async fn take_in_elsewhere(chat: &Chat, device: &str) {
    take_in_at(&chat.app.server, &chat.account.dir().store(), device).await;
}

async fn take_in_at(server: &TestServer, store: &Path, device: &str) {
    let events = server.state().inbox(ALICE, device);
    let events: Vec<Raw<AnyToDeviceEvent>> = must(serde_json::from_value(json!(events)));
    assert!(!events.is_empty());
    let elsewhere = must(
        CryptoDriver::open(store, owned_user(ALICE), owned_device(device), Holder::Push).await,
    );
    let guard = must(elsewhere.guard().await);
    let (_, keys) = must(
        guard
            .receive_sync_changes_msc4186(
                EncryptionSyncChanges {
                    to_device_events: events,
                    changed_devices: &DeviceLists::new(),
                    one_time_keys_counts: &BTreeMap::new(),
                    unused_fallback_keys: None,
                    next_batch_token: None,
                },
                &DecryptionSettings {
                    sender_device_trust_requirement: TrustRequirement::Untrusted,
                },
            )
            .await,
    );
    assert_eq!(keys.len(), 1);
    drop(guard);
    elsewhere.close().await;
}

fn own_device(chat: &Chat) -> String {
    chat.session.crypto.machine().device_id().to_string()
}

/// Keeps the e2ee connection away from the server, and so from the lease, the
/// way a suspended app is while its push process runs.
fn suspend_e2ee_sync(chat: &Chat) -> Arc<AtomicBool> {
    let suspended = Arc::new(AtomicBool::new(true));
    let still_suspended = suspended.clone();
    chat.answer(move |line, body| {
        (line.contains("/sync")
            && body["conn_id"] != ROOMS_CONNECTION
            && still_suspended.load(Ordering::SeqCst))
        .then(|| {
            Route::with_status(
                "429 Too Many Requests",
                json!({ "errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": 10 }),
            )
        })
    });
    suspended
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_tries_no_event_of_another_session() {
    let chat = Chat::start("exact-attempts", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (first, _) = bob.encrypted("$first", plain("first"), 1).await;
    bob.new_session().await;
    let (second, _) = bob.encrypted("$second", plain("second"), 2).await;
    chat.say(vec![first, second]).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 2 && shown.iter().all(utd))
        .await;
    chat.app
        .heard
        .until(|_| row_tells_undecryptable(&chat))
        .await;
    until_key_download(&chat, "backupUnavailable").await;
    let attempts = chat.session.timelines.decrypt_attempts();

    release_keys(&chat);
    chat.until_shown(&target, |shown| shown[0]["body"] == "first")
        .await;

    assert_eq!(chat.session.timelines.decrypt_attempts(), attempts + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_another_process_stored_decrypts_what_waits_for_it() {
    let chat = Chat::start("key-elsewhere", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 1 && utd(&shown[0]))
        .await;

    let suspended = suspend_e2ee_sync(&chat);
    take_in_elsewhere(&chat, &own_device(&chat)).await;
    suspended.store(false, Ordering::SeqCst);

    chat.until_bodies(&target, &["secret"]).await;
}

/// The key of a thread reply says it is one only once it is read: the wire
/// event can keep its relation inside the ciphertext.
fn hide_relation(event: &mut Value) {
    if let Some(content) = event["content"].as_object_mut() {
        content.remove("m.relates_to");
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_that_reads_as_one_only_decrypted_moves_into_its_thread() {
    let chat = Chat::start("late-thread", true).await;
    let bob = Writer::new(&chat).await;
    chat.say(vec![text("$root", "root", 1)]).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let content = json!({
        "msgtype": "m.text",
        "body": "in the thread",
        "m.relates_to": { "rel_type": "m.thread", "event_id": "$root" },
    });
    let (mut reply, _) = bob.encrypted("$reply", content, 2).await;
    hide_relation(&mut reply);
    chat.say(vec![reply]).await;
    let main = chat.open().await;
    let thread = thread_of("$root");
    chat.open_target(&thread).await;
    chat.until_shown(&main, |shown| shown.len() == 2).await;

    release_keys(&chat);

    chat.until_bodies(&main, &["root"]).await;
    chat.until_bodies(&thread, &["root", "in the thread"]).await;
    let row = must(
        chat.session
            .store
            .read(|tx| tx.event(room(), event_id!("$reply")))
            .await,
    );
    let Some(row) = row else {
        panic!("the reply is gone");
    };
    assert_eq!(row.thread_root.as_deref(), Some(event_id!("$root")));
    assert_eq!(row.relates_to.as_deref(), Some(event_id!("$root")));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_counted_reply_that_reads_as_one_only_decrypted_does_not_count_twice() {
    let chat = Chat::start("late-counted", true).await;
    let bob = Writer::new(&chat).await;
    let mut root = text("$root", "root", 1);
    root["unsigned"] = json!({
        "m.relations": {
            "m.thread": {
                "latest_event": text("$newest", "newest", 5),
                "count": 3,
            },
        },
    });
    chat.say(vec![root]).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let in_thread = |body: &str| {
        json!({
            "msgtype": "m.text",
            "body": body,
            "m.relates_to": { "rel_type": "m.thread", "event_id": "$root" },
        })
    };
    let (mut counted, _) = bob.encrypted("$counted", in_thread("counted"), 3).await;
    hide_relation(&mut counted);
    let (mut newer, _) = bob.encrypted("$newer", in_thread("newer"), 9).await;
    hide_relation(&mut newer);
    chat.say(vec![counted, newer]).await;
    let main = chat.open().await;
    let replies = |shown: &[Value], count: u32| {
        shown
            .first()
            .is_some_and(|root| root["threadSummary"]["numReplies"] == count)
    };
    chat.until_shown(&main, |shown| replies(shown, 3)).await;

    release_keys(&chat);

    chat.until_bodies(&main, &["root"]).await;
    chat.until_shown(&main, |shown| replies(shown, 4)).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_that_reads_as_one_only_decrypted_counts_in_the_thread_list() {
    let chat = Chat::start("late-thread-list", true).await;
    let bob = Writer::new(&chat).await;
    let mut root = text("$root", "root", 1);
    root["unsigned"] = json!({
        "m.relations": {
            "m.thread": {
                "latest_event": text("$first", "first", 2),
                "count": 1,
                "current_user_participated": false,
            },
        },
    });
    chat.answer(move |line, _| {
        line.contains("/threads").then(|| {
            Route::ok(if line.contains("from=") {
                json!({ "chunk": [] })
            } else {
                json!({ "chunk": [root.clone()], "next_batch": "more" })
            })
        })
    });
    must(chat.session.timelines.room_threads(room(), false).await);
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let content = json!({
        "msgtype": "m.text",
        "body": "late",
        "m.relates_to": { "rel_type": "m.thread", "event_id": "$root" },
    });
    let (mut reply, _) = bob.encrypted("$late", content, 3).await;
    hide_relation(&mut reply);
    chat.say(vec![reply]).await;
    chat.all_taken().await;
    let page = must(chat.session.timelines.room_threads(room(), true).await);
    assert_eq!(page.threads[0].num_replies, 1);

    let thread = thread_of("$root");
    chat.open_target(&thread).await;
    release_keys(&chat);
    chat.until_shown(&thread, |shown| {
        shown.iter().any(|message| message["body"] == "late")
    })
    .await;

    let page = must(chat.session.timelines.room_threads(room(), true).await);
    let listed = must(serde_json::to_value(&page.threads[0]));
    assert_eq!(listed["numReplies"], 2, "{listed}");
    assert_eq!(listed["latestReply"]["eventId"], "$late", "{listed}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_that_reads_as_one_only_decrypted_changes_its_message() {
    let chat = Chat::start("late-edit", true).await;
    let bob = Writer::new(&chat).await;
    chat.say(vec![text("$a", "before", 1)]).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let content = json!({
        "msgtype": "m.text",
        "body": "* after",
        "m.new_content": { "msgtype": "m.text", "body": "after" },
        "m.relates_to": { "rel_type": "m.replace", "event_id": "$a" },
    });
    let (mut edit, _) = bob.encrypted("$edit", content, 2).await;
    hide_relation(&mut edit);
    chat.say(vec![edit]).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 2).await;

    release_keys(&chat);

    chat.until_bodies(&target, &["after"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_room_list_reads_what_a_late_key_opened() {
    let chat = Chat::start("late-preview", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;

    release_keys(&chat);

    chat.app
        .heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "room_summary"
                    && heard.data["id"] == ROOM
                    && heard.data.to_string().contains("secret")
            })
        })
        .await;
}

/// What the room list says of a call rests on the call it tells of, which
/// only its key shows.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_room_list_tells_of_a_ring_a_late_key_opened() {
    let chat = Chat::start("late-ring", true).await;
    let bob = Writer::new(&chat).await;
    let now = u64::from(ruma::MilliSecondsSinceUnixEpoch::now().get());
    let membership = json!({
        "type": "org.matrix.msc3401.call.member",
        "state_key": format!("_{BOB}_BOBDEV_m.call"),
        "event_id": "$bobs-membership",
        "sender": BOB,
        "origin_server_ts": now,
        "content": {
            "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "BOBDEV",
            "membershipID": format!("{BOB}:BOBDEV"), "expires": 14_400_000, "created_ts": now,
            "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
            "foci_preferred": [{ "type": "livekit", "livekit_service_url": "http://sfu.localhost" }],
        },
    });
    chat.deliver(json!({ "required_state": [membership], "timeline": [] }))
        .await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let ring = json!({
        "slot_id": "m.call#ROOM",
        "m.mentions": { "user_ids": [ALICE], "room": true },
        "notification_type": "ring",
        "m.relates_to": { "rel_type": "m.reference", "event_id": "$bobs-membership" },
        "sender_ts": now,
        "lifetime": 90_000,
        "m.call.intent": "audio",
    });
    let (event, _) = bob
        .encrypted_as("$ring", "org.matrix.msc4075.rtc.notification", ring, now)
        .await;
    chat.say(vec![event]).await;
    let summary_of_ring = |heard: &[Heard]| {
        heard.iter().rev().find_map(|heard| {
            let message = &heard.data["lastMessage"];
            (heard.name == "room_summary"
                && heard.data["id"] == ROOM
                && message["eventId"] == "$ring")
                .then(|| message.clone())
        })
    };
    chat.app
        .heard
        .until(|heard| summary_of_ring(heard).is_some())
        .await;
    let unreadable = summary_of_ring(&chat.app.heard.all()).unwrap_or_default();
    assert_eq!(
        unreadable["preview"]["type"], "unableToDecrypt",
        "{unreadable}"
    );
    assert!(unreadable.get("ringing").is_none(), "{unreadable}");

    release_keys(&chat);

    chat.app
        .heard
        .until(|heard| summary_of_ring(heard).is_some_and(|message| message["ringing"] == "ring"))
        .await;
}

/// What notifications rely on to have an unreadable message read well: the
/// same event comes again, with nothing added to the counts.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_first_message_ahead_of_its_key_is_told_again_as_the_same_event() {
    let chat = Chat::start("first-message", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    chat.app
        .heard
        .until(|_| row_tells_undecryptable(&chat))
        .await;
    let told = |text: &str| {
        let heard = chat.app.heard.all();
        heard.into_iter().rev().find(|heard| {
            heard.name == "room_summary"
                && heard.data["id"] == ROOM
                && heard.data.to_string().contains(text)
        })
    };
    let unreadable = told("unableToDecrypt");

    release_keys(&chat);

    chat.app.heard.until(|_| row_reads(&chat, "secret")).await;
    let readable = told("secret");
    let told_of = |heard: &Option<Heard>, field: fn(&serde_json::Value) -> &serde_json::Value| {
        heard.as_ref().map(|heard| field(&heard.data).clone())
    };
    let event_id: fn(&serde_json::Value) -> &serde_json::Value =
        |data| &data["lastMessage"]["eventId"];
    let unread: fn(&serde_json::Value) -> &serde_json::Value = |data| &data["unreadCount"];
    assert!(told_of(&unreadable, event_id).is_some());
    assert_eq!(told_of(&unreadable, event_id), told_of(&readable, event_id));
    assert_eq!(told_of(&unreadable, unread), told_of(&readable, unread));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_room_list_never_tells_of_a_readable_message_as_undecryptable() {
    let chat = Chat::start("readable-preview", true).await;
    let bob = Writer::new(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let (first, _) = bob.encrypted("$a", plain("first"), 1).await;
    chat.say(vec![first]).await;
    chat.app.heard.until(|_| row_reads(&chat, "first")).await;

    let taking = pause::arm("timelines.commit.taking");
    let (second, _) = bob.encrypted("$b", plain("second"), 2).await;
    chat.say(vec![second]).await;
    taking.until_arrived().await;
    assert!(row_reads(&chat, "first"));

    taking.release();
    chat.app.heard.until(|_| row_reads(&chat, "second")).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_room_list_tells_of_a_message_no_key_opens() {
    let chat = Chat::start("unreadable-preview", true).await;
    let bob = Writer::new(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let (first, _) = bob.encrypted("$a", plain("first"), 1).await;
    chat.say(vec![first]).await;
    chat.all_taken().await;

    bob.new_session().await;
    let (second, _) = bob.encrypted("$b", plain("second"), 2).await;
    chat.say(vec![second]).await;

    chat.app
        .heard
        .until(|_| row_tells_undecryptable(&chat))
        .await;
}

/// Holds back the e2ee connection's long polls from here on, and returns once
/// one is under way that won't bring what comes after this.
async fn long_poll_under_way(chat: &Chat) -> HeldAnswers {
    let long_polls = HeldAnswers::default();
    chat.app.server.state().e2ee_long_polls = Some(long_polls.clone());
    long_polls.until_arrived().await;
    long_polls
}

fn requests_at_once(chat: &Chat) -> usize {
    let bodies = chat.app.server.requests.json_bodies("timeout=0");
    let e2ee = bodies.iter();
    e2ee.filter(|body| body["conn_id"] == meteor_sync::E2EE_CONNECTION)
        .count()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_the_server_sits_on_comes_before_the_room_list_tells_of_its_message() {
    let chat = Chat::start("queued-key", true).await;
    let bob = Writer::new(&chat).await;
    let long_polls = long_poll_under_way(&chat).await;
    let at_once = chat.app.server.requests.hold("timeout=0");
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;

    chat.say(vec![event]).await;

    long_polls.until_hung_up().await;
    at_once.until_arrived().await;
    assert!(row_awaits_key(&chat));
    at_once.release();
    chat.app.heard.until(|_| row_reads(&chat, "secret")).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn other_news_of_a_room_does_not_tell_of_a_message_waiting_for_its_key() {
    let chat = Chat::start("held-row", true).await;
    let bob = Writer::new(&chat).await;
    let _long_polls = long_poll_under_way(&chat).await;
    let at_once = chat.app.server.requests.hold("timeout=0");
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    at_once.until_arrived().await;

    let read = json!({ "$a": { "m.read": { BOB: { "ts": 2 } } } });
    chat.say_with(Vec::new(), read, Vec::new()).await;
    chat.all_taken().await;

    assert!(row_awaits_key(&chat));
    at_once.release();
    chat.app.heard.until(|_| row_reads(&chat, "secret")).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn settling_waits_for_the_answer_a_message_without_its_key_waits_for() {
    let chat = Chat::start("settled-held-key", true).await;
    let bob = Writer::new(&chat).await;
    let _long_polls = long_poll_under_way(&chat).await;
    let at_once = chat.app.server.requests.hold("timeout=0");
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    at_once.until_arrived().await;

    let mut settled = std::pin::pin!(chat.session.timelines.settled());
    assert!(poll!(&mut settled).is_pending());
    chat.all_taken().await;
    assert!(poll!(&mut settled).is_pending(), "the key is yet to come");
    at_once.release();
    settled.await;

    assert!(row_reads(&chat, "secret"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn settling_reads_what_a_key_opens_that_came_in_after_its_message_was_given_up() {
    let chat = Chat::start("settled-late-key", true).await;
    let bob = Writer::new(&chat).await;
    chat.app.server.state().to_device_limit = Some(0);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    chat.app
        .heard
        .until(|_| row_tells_undecryptable(&chat))
        .await;
    // Nothing but the question below is on its way to the timelines.
    let rooms = HeldAnswers::default();
    let kept_back = Route::with_status("502 Bad Gateway", json!({})).held_by(&rooms);
    let connection = ROOMS_CONNECTION.to_owned();
    chat.app
        .server
        .state()
        .outages
        .push((connection, kept_back));
    rooms.until_arrived().await;
    chat.all_taken().await;
    let taking = pause::arm("timelines.commit.taking");
    let mut settled = std::pin::pin!(chat.session.timelines.settled());
    assert!(poll!(&mut settled).is_pending());
    taking.until_arrived().await;

    chat.app.server.state().to_device_limit = None;
    chat.session.crypto.catch_up().drained().await;
    chat.session.crypto.catch_up().drained().await;
    taking.release();
    settled.await;

    assert!(row_reads(&chat, "secret"));
}

/// A server that keeps the connection and never answers fails only after
/// the network timeout, which the list can't wait for.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_silent_server_holds_up_only_what_a_row_reads() {
    let chat = Chat::start("silent-server", true).await;
    let bob = Writer::new(&chat).await;
    let long_polls = long_poll_under_way(&chat).await;
    let silence = HeldAnswers::default();
    let mut gone = Route::ok(json!({}));
    gone.hangs_up = true;
    let e2ee = meteor_sync::E2EE_CONNECTION.to_owned();
    let failing_late = (e2ee, gone.held_by(&silence));
    chat.app.server.state().outages.push(failing_late);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;

    chat.say(vec![event]).await;

    silence.until_arrived().await;
    chat.app.heard.until(|_| row_awaits_key(&chat)).await;
    assert_eq!(row(&chat)["lastMessage"]["eventId"], "$a");
    assert_eq!(row(&chat)["unreadCount"], 1);

    silence.release();
    chat.app
        .heard
        .until(|_| row_tells_undecryptable(&chat))
        .await;
    long_polls.until_hung_up().await;

    chat.app.server.state().outages.clear();
    chat.app.server.state().e2ee_long_polls = None;
    chat.app.heard.until(|_| row_reads(&chat, "secret")).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_taken_in_ends_the_wait_with_the_answer_still_out() {
    let chat = Chat::start("key-first", true).await;
    let bob = Writer::new(&chat).await;
    let _long_polls = long_poll_under_way(&chat).await;
    let at_once = chat.app.server.requests.hold("timeout=0");
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    at_once.until_arrived().await;
    chat.app.heard.until(|_| row_awaits_key(&chat)).await;

    let sender = bob.device.driver.machine();
    let keys = must(sender.store().export_room_keys(|_| true).await);
    let own = chat.session.crypto.machine();
    must(own.store().import_room_keys(keys, None, |_, _| {}).await);

    chat.app.heard.until(|_| row_reads(&chat, "secret")).await;
    assert!(!row_awaits_key(&chat));
    at_once.release();
}

/// To-device events may never run out on a busy account, so one answer is all
/// that is waited for, even with more to come.
#[tokio::test(crate = "crate::testing::scoped")]
async fn one_answer_ends_the_wait_with_more_to_come() {
    let chat = Chat::start("one-answer", true).await;
    let bob = Writer::new(&chat).await;
    let long_polls = long_poll_under_way(&chat).await;
    chat.app.server.state().to_device_limit = Some(1);
    let at_once = chat.app.server.requests.hold("timeout=0");
    let other_room = must(ruma::RoomId::parse("!other:localhost"));
    bob.device.send_room_key(ALICE, &other_room).await;
    bob.new_session().await;
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    at_once.until_arrived().await;
    chat.app.heard.until(|_| row_awaits_key(&chat)).await;

    at_once.release();

    chat.app
        .heard
        .until(|_| row_tells_undecryptable(&chat))
        .await;
    chat.app.server.state().e2ee_long_polls = None;
    long_polls.release();
    chat.app.heard.until(|_| row_reads(&chat, "secret")).await;
}

/// Anyone may publish a room once its events are stored, ahead of the sync
/// that stored them getting to decrypt them.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refresh_right_after_storing_does_not_tell_of_what_was_not_tried_yet() {
    let chat = Chat::start("refresh-race", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    let stored = pause::arm("rooms.sync.stored");
    let refresh_meanwhile = async {
        stored.until_arrived().await;
        let rooms = BTreeSet::from([room().to_owned()]);
        must(chat.session.rooms.refresh(rooms).await);
        assert!(row_awaits_key(&chat));
        stored.release();
    };

    tokio::join!(chat.say(vec![event]), refresh_meanwhile);

    chat.app
        .heard
        .until(|_| row_tells_undecryptable(&chat))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn messages_lacking_keys_together_break_off_one_long_poll() {
    let chat = Chat::start("one-catch-up", true).await;
    let bob = Writer::new(&chat).await;
    let long_polls = long_poll_under_way(&chat).await;
    let at_first = requests_at_once(&chat);
    let mut events = Vec::new();
    for (number, id) in ["$a", "$b", "$c"].into_iter().enumerate() {
        bob.new_session().await;
        bob.device.send_room_key(ALICE, room()).await;
        let body = format!("message {id}");
        let (event, _) = bob.encrypted(id, plain(&body), number as u64 + 1).await;
        events.push(event);
    }

    chat.say(events).await;

    chat.app
        .heard
        .until(|_| row_reads(&chat, "message $c"))
        .await;
    long_polls.until_hung_up().await;
    assert_eq!(requests_at_once(&chat) - at_first, 1);
}

/// Has the connection fail with `failure` on what it sends to catch up.
async fn a_failed_catch_up_tells_at_once_and_reads_well_once_the_key_comes(
    name: &str,
    failure: Route,
) {
    let chat = Chat::start(name, true).await;
    let bob = Writer::new(&chat).await;
    let long_polls = long_poll_under_way(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    let e2ee = meteor_sync::E2EE_CONNECTION.to_owned();
    chat.app.server.state().outages.push((e2ee, failure));

    chat.say(vec![event]).await;

    chat.app
        .heard
        .until(|_| row_tells_undecryptable(&chat))
        .await;
    long_polls.until_hung_up().await;

    chat.app.server.state().outages.clear();
    chat.app.server.state().e2ee_long_polls = None;
    chat.app.heard.until(|_| row_reads(&chat, "secret")).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn offline_the_room_list_does_not_wait_for_the_network() {
    let mut gone = Route::ok(json!({}));
    gone.hangs_up = true;
    a_failed_catch_up_tells_at_once_and_reads_well_once_the_key_comes("offline-key", gone).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_in_trouble_does_not_hold_up_the_room_list() {
    let trouble = Route::with_status("503 Service Unavailable", json!({}));
    a_failed_catch_up_tells_at_once_and_reads_well_once_the_key_comes("troubled-key", trouble)
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_no_key_opens_is_told_without_asking_the_server() {
    let chat = Chat::start("broken-event", true).await;
    let bob = Writer::new(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let (first, _) = bob.encrypted("$a", plain("first"), 1).await;
    chat.say(vec![first]).await;
    chat.app.heard.until(|_| row_reads(&chat, "first")).await;
    let (mut broken, _) = bob.encrypted("$b", plain("second"), 2).await;
    broken["content"]["ciphertext"] = json!("not what the key opens");
    let _long_polls = long_poll_under_way(&chat).await;
    let at_first = requests_at_once(&chat);

    chat.say(vec![broken]).await;

    chat.app
        .heard
        .until(|_| row_tells_undecryptable(&chat))
        .await;
    assert_eq!(requests_at_once(&chat), at_first);
}

fn row_reads(chat: &Chat, text: &str) -> bool {
    let snapshot = chat.session.rooms.snapshot();
    let row = snapshot.rows.iter().find(|row| row.room_id == ROOM);
    row.is_some_and(|row| String::from_utf8_lossy(&row.encoded).contains(text))
}

fn row(chat: &Chat) -> Value {
    let snapshot = chat.session.rooms.snapshot();
    let row = snapshot.rows.iter().find(|row| row.room_id == ROOM);
    row.map_or(Value::Null, |row| {
        must(serde_json::from_slice(&row.encoded))
    })
}

fn row_awaits_key(chat: &Chat) -> bool {
    row(chat)["lastMessage"]["awaitsKey"] == true
}

fn row_tells_undecryptable(chat: &Chat) -> bool {
    row(chat)["lastMessage"]["preview"]["type"] == "unableToDecrypt" && !row_awaits_key(chat)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_late_key_showing_no_message_sends_the_preview_through_older_history() {
    let chat = Chat::start("late-preview-history", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let request = json!({
        "msgtype": "m.key.verification.request",
        "body": "wants to verify",
        "from_device": "BOB",
        "methods": ["m.sas.v1"],
        "to": ALICE,
    });
    let (older_message, _) = bob.encrypted("$message", plain("secret"), 1).await;
    let (older_request, _) = bob.encrypted("$older", request.clone(), 2).await;
    let (newest_request, _) = bob.encrypted("$newest", request, 3).await;
    chat.answer(move |line, _| {
        if line.contains("from=t1") {
            let page = json!({ "chunk": [older_request.clone()], "start": "t1", "end": "t2" });
            return Some(Route::ok(page));
        }
        line.contains("from=t2")
            .then(|| Route::ok(json!({ "chunk": [older_message.clone()], "start": "t2" })))
    });
    chat.deliver(json!({
        "timeline": [newest_request],
        "prev_batch": "t1",
        "limited": true,
    }))
    .await;

    release_keys(&chat);

    chat.app
        .heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "room_summary"
                    && heard.data["id"] == ROOM
                    && heard.data.to_string().contains("secret")
            })
        })
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_row_keeps_its_undecryptable_message_until_history_shows_what_came_before() {
    let chat = Chat::start("kept-placeholder", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let request = json!({
        "msgtype": "m.key.verification.request",
        "body": "wants to verify",
        "from_device": "BOB",
        "methods": ["m.sas.v1"],
        "to": ALICE,
    });
    let (older_message, _) = bob.encrypted("$message", plain("secret"), 1).await;
    let (newest_request, _) = bob.encrypted("$newest", request, 7).await;
    chat.answer(move |line, _| {
        line.contains("from=t1")
            .then(|| Route::ok(json!({ "chunk": [older_message.clone()], "start": "t1" })))
    });
    let held = chat.app.server.requests.hold("/messages");
    chat.deliver(json!({
        "timeline": [newest_request],
        "prev_batch": "t1",
        "limited": true,
    }))
    .await;

    release_keys(&chat);

    held.until_arrived().await;
    let rows = rows_of(&chat.app.heard.all(), ROOM);
    let shown = rows.iter().position(|row| !row["lastMessage"].is_null());
    let since_shown = &rows[shown.unwrap_or(rows.len())..];
    assert!(!since_shown.is_empty(), "{rows:?}");
    for row in since_shown {
        assert_eq!(row["lastMessage"]["eventId"], "$newest", "{row}");
        assert_eq!(row["lastMessage"]["timestampMillis"], 7, "{row}");
        assert_eq!(
            row["lastMessage"]["preview"]["type"], "unableToDecrypt",
            "{row}"
        );
    }
    held.release();
    until_row(&chat, ROOM, |row| row.to_string().contains("secret")).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_original_from_the_server_asks_the_backup_for_a_key_it_lacks() {
    let chat = Chat::start("original-in-backup", true).await;
    let bob = Writer::new(&chat).await;
    bob.new_session().await;
    let (original, session) = bob.encrypted("$original", plain("first"), 1).await;
    let key = BackupDecryptionKey::new();
    serve_backup(&chat, &bob, &key, "1", Some(&session)).await;
    open_backup(&chat, &key.to_base64()).await;
    bob.new_session().await;
    bob.device.send_room_key(ALICE, room()).await;
    let (edit, _) = bob
        .encrypted("$edit", edit_of("$original", "edited"), 2)
        .await;
    chat.answer(move |line, _| {
        line.contains("/event/")
            .then(|| Route::ok(original.clone()))
    });
    let held = chat.app.server.requests.hold(&in_the_path(&session));

    chat.say(vec![edit]).await;

    held.until_arrived().await;
    held.release();
    until_row(&chat, ROOM, shows_edit_of_original).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_from_the_server_arrives_decrypted() {
    let chat = Chat::start("page-keys", true).await;
    let bob = Writer::new(&chat).await;
    bob.device.send_room_key(ALICE, room()).await;
    let (old, session) = bob.encrypted("$old", plain("old"), 1).await;
    let known = chat.session.crypto.clone();
    let mut keys = known.machine().store().room_keys_received_stream();
    while !must(
        known
            .machine()
            .store()
            .get_inbound_group_session(room(), &session)
            .await,
    )
    .is_some()
    {
        keys.next().await;
    }
    chat.deliver(json!({
        "timeline": [text("$new", "new", 2)],
        "prev_batch": "t1",
        "limited": true,
    }))
    .await;
    chat.answer(move |line, _| {
        line.contains("from=t1")
            .then(|| Route::ok(json!({ "chunk": [old.clone()], "start": "t1" })))
    });
    let target = chat.open().await;

    let paged = chat.session.timelines.load_previous(&target, 20).await;

    assert!(paged.is_ok(), "{paged:?}");
    chat.until_bodies(&target, &["old", "new"]).await;
}

pub(super) const ROOM_KEY: &str = "/room_keys/keys/";

/// A backup with Bob's session in it, unless `session` is `None`. Gives the
/// key that opens it.
pub(super) async fn backup_on_server(
    chat: &Chat,
    bob: &Writer,
    version: &str,
    session: Option<&str>,
) -> String {
    let key = BackupDecryptionKey::new();
    serve_backup(chat, bob, &key, version, session).await;
    key.to_base64()
}

/// What Bob's device puts into a backup with this key, by room.
async fn backed_up(bob: &Writer, key: &BackupDecryptionKey, version: &str) -> Value {
    let public_key = key.megolm_v1_public_key();
    public_key.set_version(version.to_owned());
    let guard = must(bob.device.driver.guard().await);
    must(guard.backup_machine().enable_backup_v1(public_key).await);
    let Some((_, request)) = must(guard.backup_machine().backup().await) else {
        panic!("Bob has no key to back up");
    };
    must(serde_json::to_value(&request.rooms))
}

fn backup_version(key: &BackupDecryptionKey, version: &str) -> Route {
    Route::ok(json!({
        "algorithm": "m.megolm_backup.v1.curve25519-aes-sha2",
        "auth_data": { "public_key": key.megolm_v1_public_key().to_base64() },
        "count": 1,
        "etag": "1",
        "version": version,
    }))
}

async fn serve_backup(
    chat: &Chat,
    bob: &Writer,
    key: &BackupDecryptionKey,
    version: &str,
    session: Option<&str>,
) {
    let answer = match session {
        Some(session) => {
            let rooms = backed_up(bob, key, version).await;
            Route::ok(rooms[ROOM]["sessions"][session].clone())
        }
        None => Route::with_status(
            "404 Not Found",
            json!({ "errcode": "M_NOT_FOUND", "error": "No room_keys found" }),
        ),
    };
    let mut state = chat.app.server.state();
    state.outages.clear();
    state.outages.push((
        "/room_keys/version".to_owned(),
        backup_version(key, version),
    ));
    state.outages.push((ROOM_KEY.to_owned(), answer));
}

/// Two messages of Bob's in sessions of their own, which Alice lacks the keys
/// of. Gives the key that opens the backup holding them, by session.
async fn two_messages_in_a_backup(chat: &Chat, bob: &Writer) -> (BackupDecryptionKey, Value) {
    hold_keys(chat);
    let mut events = Vec::new();
    for (id, body, ts) in [("$first", "first", 1), ("$second", "second", 2)] {
        bob.new_session().await;
        bob.device.send_room_key(ALICE, room()).await;
        events.push(bob.encrypted(id, plain(body), ts).await.0);
    }
    chat.say(events).await;
    let key = BackupDecryptionKey::new();
    let rooms = backed_up(bob, &key, "1").await;
    (key, rooms[ROOM].clone())
}

/// Where all keys of [`ROOM`] are asked for at once.
fn whole_room() -> String {
    format!("{ROOM_KEY}{ROOM}?")
}

fn in_the_path(session: &str) -> String {
    session.replace('/', "%2F")
}

fn nothing_backed_up() -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_NOT_FOUND", "error": "No room_keys found" }),
    )
}

/// Answers with the routes given and has nothing else in the backup.
fn serve_only(chat: &Chat, key: &BackupDecryptionKey, routes: Vec<(String, Route)>) {
    let mut state = chat.app.server.state();
    state.outages.clear();
    state
        .outages
        .push(("/room_keys/version".to_owned(), backup_version(key, "1")));
    state.outages.extend(routes);
    state
        .outages
        .push((ROOM_KEY.to_owned(), nothing_backed_up()));
}

fn sessions_of(room_keys: &Value) -> Vec<(String, Value)> {
    let sessions = room_keys["sessions"].as_object().cloned();
    sessions.into_iter().flatten().collect()
}

fn one_by_one(room_keys: &Value) -> Vec<(String, Route)> {
    sessions_of(room_keys)
        .into_iter()
        .map(|(session, key)| (in_the_path(&session), Route::ok(key)))
        .collect()
}

/// Holds every request for a single key of the room. What waits for the room
/// to be filled in needs that: a key that came in by itself before would leave
/// too few lacking to fill the room in.
fn hold_one_by_one(chat: &Chat, room_keys: &Value) -> Vec<HeldAnswers> {
    sessions_of(room_keys)
        .iter()
        .map(|(session, _)| chat.app.server.requests.hold(&in_the_path(session)))
        .collect()
}

/// A key that is sound as far as the backup goes, but that no session can be
/// made of.
fn impossible_key(key: &BackupDecryptionKey, backed_up: &Value) -> Value {
    let data = must(serde_json::from_value(backed_up["session_data"].clone()));
    let mut session = must(serde_json::to_value(must(key.decrypt_session_data(data))));
    session["algorithm"] = json!("m.unknown.algorithm");
    let public_key = key.megolm_v1_public_key().to_base64();
    let encryption = PkEncryption::from_key(must(Curve25519PublicKey::from_base64(&public_key)));
    let message = must(encryption.encrypt(&must(serde_json::to_vec(&session))));
    let mut backed_up = backed_up.clone();
    backed_up["session_data"] = json!({
        "ephemeral": message.ephemeral_key.to_base64(),
        "ciphertext": Base64::<Standard, _>::new(message.ciphertext).encode(),
        "mac": Base64::<Standard, _>::new(message.mac).encode(),
    });
    backed_up
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_keys_of_a_room_come_by_one_request() {
    let chat = Chat::start("whole-room", true).await;
    let bob = Writer::new(&chat).await;
    let (key, room_keys) = two_messages_in_a_backup(&chat, &bob).await;
    let held = hold_one_by_one(&chat, &room_keys);
    serve_only(
        &chat,
        &key,
        vec![(whole_room(), Route::ok(room_keys.clone()))],
    );
    open_backup(&chat, &key.to_base64()).await;

    let target = chat.open().await;

    chat.until_bodies(&target, &["first", "second"]).await;
    assert_eq!(chat.app.server.requests.count(&whole_room()), 1);
    held.iter().for_each(|answer| answer.release());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_is_on_screen_reads_while_the_room_is_still_being_filled_in() {
    let chat = Chat::start("slow-room", true).await;
    let bob = Writer::new(&chat).await;
    let (key, room_keys) = two_messages_in_a_backup(&chat, &bob).await;
    let one_by_one_held = hold_one_by_one(&chat, &room_keys);
    let filling_in = chat.app.server.requests.hold(&whole_room());
    let mut routes = one_by_one(&room_keys);
    routes.push((whole_room(), Route::ok(room_keys.clone())));
    serve_only(&chat, &key, routes);
    open_backup(&chat, &key.to_base64()).await;

    let target = chat.open().await;
    filling_in.until_arrived().await;
    one_by_one_held.iter().for_each(HeldAnswers::release);

    chat.until_bodies(&target, &["first", "second"]).await;
    filling_in.release();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_slow_key_leaves_the_rest_of_the_screen_alone() {
    let chat = Chat::start("slow-key", true).await;
    let bob = Writer::new(&chat).await;
    let (key, room_keys) = two_messages_in_a_backup(&chat, &bob).await;
    let held = hold_one_by_one(&chat, &room_keys);
    serve_only(&chat, &key, one_by_one(&room_keys));
    open_backup(&chat, &key.to_base64()).await;

    let target = chat.open().await;

    for answer in &held {
        answer.until_arrived().await;
    }
    held.iter().for_each(|answer| answer.release());
    chat.until_bodies(&target, &["first", "second"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_too_big_for_one_request_gets_its_keys_one_by_one() {
    let chat = Chat::start("too-big-room", true).await;
    let bob = Writer::new(&chat).await;
    let (key, room_keys) = two_messages_in_a_backup(&chat, &bob).await;
    let mut routes = vec![(
        whole_room(),
        Route::with_status(
            "403 Forbidden",
            json!({ "errcode": "M_FORBIDDEN", "error": "too much" }),
        ),
    )];
    routes.extend(one_by_one(&room_keys));
    serve_only(&chat, &key, routes);
    open_backup(&chat, &key.to_base64()).await;

    let target = chat.open().await;

    chat.until_bodies(&target, &["first", "second"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_the_room_answer_could_not_open_counts_as_missing() {
    let chat = Chat::start("unreadable-room-key", true).await;
    let bob = Writer::new(&chat).await;
    let (key, mut room_keys) = two_messages_in_a_backup(&chat, &bob).await;
    if let Some(sessions) = room_keys["sessions"].as_object_mut() {
        for (_, session) in sessions.iter_mut().take(1) {
            session["session_data"]["ciphertext"] = json!("broken");
        }
    }
    serve_only(&chat, &key, vec![(whole_room(), Route::ok(room_keys))]);
    open_backup(&chat, &key.to_base64()).await;

    chat.open().await;

    until_key_download(&chat, "keysNotInBackup").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_no_session_can_be_made_of_is_asked_for_again() {
    let chat = Chat::start("impossible-key", true).await;
    let bob = Writer::new(&chat).await;
    let (key, room_keys) = two_messages_in_a_backup(&chat, &bob).await;
    let impossible: Vec<(String, Route)> = sessions_of(&room_keys)
        .iter()
        .map(|(session, backed_up)| {
            let answer = Route::ok(impossible_key(&key, backed_up));
            (in_the_path(session), answer)
        })
        .collect();
    serve_only(&chat, &key, impossible);
    open_backup(&chat, &key.to_base64()).await;
    let target = chat.open().await;
    until_key_download(&chat, "keysNotInBackup").await;
    let flow = verification_about_to_finish(&chat).await;

    let mut routes = one_by_one(&room_keys);
    routes.push((whole_room(), Route::ok(room_keys)));
    serve_only(&chat, &key, routes);
    chat.session.security.finish_flow_for_test(ALICE, &flow);

    chat.until_bodies(&target, &["first", "second"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_of_a_room_answer_no_session_can_be_made_of_is_asked_for_again() {
    let chat = Chat::start("impossible-room-key", true).await;
    let bob = Writer::new(&chat).await;
    let (key, room_keys) = two_messages_in_a_backup(&chat, &bob).await;
    let one_by_one_held = hold_one_by_one(&chat, &room_keys);
    let mut impossible = room_keys.clone();
    for (session, backed_up) in &sessions_of(&room_keys) {
        impossible["sessions"][session] = impossible_key(&key, backed_up);
    }
    let filling_in = chat.app.server.requests.hold(&whole_room());
    serve_only(&chat, &key, vec![(whole_room(), Route::ok(impossible))]);
    open_backup(&chat, &key.to_base64()).await;
    let target = chat.open().await;
    filling_in.until_arrived().await;
    filling_in.release();
    one_by_one_held.iter().for_each(HeldAnswers::release);
    until_key_download(&chat, "keysNotInBackup").await;
    let flow = verification_about_to_finish(&chat).await;

    let mut routes = one_by_one(&room_keys);
    routes.push((whole_room(), Route::ok(room_keys)));
    serve_only(&chat, &key, routes);
    chat.session.security.finish_flow_for_test(ALICE, &flow);

    chat.until_bodies(&target, &["first", "second"]).await;
}

/// A view that read an event before the page with it got decrypted has only
/// that decryption to tell it, as no key arrives after.
async fn shown_undecrypted_with_its_key_at_hand(
    chat: &Chat,
    bob: &Writer,
) -> (
    crate::timelines::TimelineTarget,
    Raw<ruma::events::AnySyncTimelineEvent>,
) {
    hold_keys(chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event.clone()]).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 1 && utd(&shown[0]))
        .await;
    suspend_e2ee_sync(chat);
    take_in_elsewhere(chat, &own_device(chat)).await;
    (target, must(serde_json::from_value(event)))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_decrypted_after_a_view_read_it_shows_decrypted() {
    let chat = Chat::start("page-seen", true).await;
    let bob = Writer::new(&chat).await;
    let (target, event) = shown_undecrypted_with_its_key_at_hand(&chat, &bob).await;

    chat.session
        .timelines
        .decrypt_page(room(), &[event], KeyRequest::History)
        .await;

    chat.until_bodies(&target, &["secret"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn history_decrypted_after_a_view_read_it_shows_decrypted() {
    let chat = Chat::start("history-seen", true).await;
    let bob = Writer::new(&chat).await;
    let (target, event) = shown_undecrypted_with_its_key_at_hand(&chat, &bob).await;

    must(chat.session.timelines.store_history(room(), &[event]).await);

    chat.until_bodies(&target, &["secret"]).await;
}

/// What a new event asks for comes a moment later, and could otherwise be what
/// finds a key that a test wants found some other way.
async fn until_new_events_were_asked_for(chat: &Chat) {
    tokio::time::sleep(UNDECRYPTABLE_GRACE * 3).await;
    chat.session.security.until_room_keys_settled(room()).await;
}

pub(super) async fn open_backup(chat: &Chat, key: &str) {
    assert!(must(
        chat.session.security.enable_backup_with_key(key).await
    ));
}

async fn until_key_download(chat: &Chat, status: &str) {
    chat.app
        .heard
        .until(|heard| {
            heard
                .iter()
                .any(|heard| heard.name == "room_key_download" && heard.data["status"] == status)
        })
        .await;
}

async fn key_downloads_told(chat: &Chat) -> usize {
    let told = AtomicUsize::new(0);
    chat.app
        .heard
        .until(|heard| {
            let downloads = heard
                .iter()
                .filter(|heard| heard.name == "room_key_download");
            told.store(downloads.count(), Ordering::SeqCst);
            true
        })
        .await;
    told.into_inner()
}

/// Bob's message, with its key kept from reaching Alice.
async fn message_without_key(chat: &Chat, bob: &Writer) -> String {
    hold_keys(chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, session) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    session
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn opening_a_room_tells_when_only_the_backup_could_help_and_is_out_of_reach() {
    let chat = Chat::start("no-backup", true).await;
    let bob = Writer::new(&chat).await;
    message_without_key(&chat, &bob).await;

    chat.open().await;

    until_key_download(&chat, "backupUnavailable").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_from_before_the_backup_opened_reads_on_opening_its_room() {
    let chat = Chat::start("backup-then-open", true).await;
    let bob = Writer::new(&chat).await;
    let session = message_without_key(&chat, &bob).await;
    let key = backup_on_server(&chat, &bob, "1", Some(&session)).await;
    open_backup(&chat, &key).await;

    let target = chat.open().await;

    chat.until_bodies(&target, &["secret"]).await;
    until_key_download(&chat, "complete").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_backup_opening_reads_what_an_open_room_waits_for() {
    let chat = Chat::start("open-then-backup", true).await;
    let bob = Writer::new(&chat).await;
    let lacking = backup_on_server(&chat, &bob, "1", None).await;
    open_backup(&chat, &lacking).await;
    let session = message_without_key(&chat, &bob).await;
    let target = chat.open().await;
    until_key_download(&chat, "keysNotInBackup").await;
    until_new_events_were_asked_for(&chat).await;
    let holding = backup_on_server(&chat, &bob, "2", Some(&session)).await;

    open_backup(&chat, &holding).await;

    chat.until_bodies(&target, &["secret"]).await;
}

const OTHER_ROOM: &str = "!other:localhost";
/// Where the backup walk comes first, its room ID sorting before the others.
const FIRST_ROOM: &str = "!first:localhost";

/// Bob's message in a room of its own, which Alice lacks the key of. Gives its
/// session.
async fn message_in_another_room(chat: &Chat, bob: &Writer, room_id: &str, id: &str) -> String {
    let other = must(ruma::RoomId::parse(room_id));
    let guard = must(bob.device.driver.guard().await);
    must(
        guard
            .share_room_key(&other, std::iter::empty(), EncryptionSettings::default())
            .await,
    );
    let content: RoomMessageEventContent = must(serde_json::from_value(plain("elsewhere")));
    let encrypted = must(guard.encrypt_room_event(&other, content).await);
    drop(guard);
    let content: Value = must(serde_json::from_str(encrypted.content.json().get()));
    let session = content["session_id"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    let mut event = super::event(id, BOB, 1, content);
    event["type"] = json!("m.room.encrypted");
    let members = vec![
        crate::runtime::testing::member(ALICE, "join", None),
        crate::runtime::testing::member(BOB, "join", Some("Bob")),
    ];
    let mut room = crate::runtime::testing::new_room(members, true);
    room["timeline"] = json!([event]);
    chat.app.sync_rooms(json!({ room_id: room })).await;
    session
}

/// Opens a backup holding these sessions, by room, with the request for
/// `walk_first` held. What was asked for so far found no backup.
async fn restore_with_the_walk_held(
    chat: &Chat,
    bob: &Writer,
    sessions: &[(&str, &str)],
    walk_first: &str,
) -> HeldAnswers {
    until_new_events_were_asked_for(chat).await;
    let key = BackupDecryptionKey::new();
    let rooms = backed_up(bob, &key, "1").await;
    let walk = chat.app.server.requests.hold(&in_the_path(walk_first));
    let routes = sessions
        .iter()
        .map(|(room_id, session)| {
            let backed_up = rooms[*room_id]["sessions"][*session].clone();
            (in_the_path(session), Route::ok(backed_up))
        })
        .collect();
    serve_only(chat, &key, routes);
    open_backup(chat, &key.to_base64()).await;
    walk
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_backup_opening_asks_first_for_what_an_open_room_shows() {
    let chat = Chat::start("restore-while-open", true).await;
    let bob = Writer::new(&chat).await;
    let elsewhere = message_in_another_room(&chat, &bob, OTHER_ROOM, "$elsewhere").await;
    let session = message_without_key(&chat, &bob).await;
    let target = chat.open().await;
    until_key_download(&chat, "backupUnavailable").await;

    let walk = restore_with_the_walk_held(
        &chat,
        &bob,
        &[(ROOM, &session), (OTHER_ROOM, &elsewhere)],
        &elsewhere,
    )
    .await;

    walk.until_arrived().await;
    chat.until_bodies(&target, &["secret"]).await;
    until_key_download(&chat, "complete").await;
    walk.release();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_backup_opening_leaves_a_room_no_longer_shown_to_the_walk() {
    let chat = Chat::start("restore-after-close", true).await;
    let bob = Writer::new(&chat).await;
    let first = message_in_another_room(&chat, &bob, FIRST_ROOM, "$first").await;
    let shown = message_in_another_room(&chat, &bob, OTHER_ROOM, "$shown").await;
    let closed = message_without_key(&chat, &bob).await;
    let kept = chat.open().await;
    chat.session.timelines.close(&kept).await;
    let other = must(ruma::RoomId::parse(OTHER_ROOM));
    let target = crate::timelines::TimelineTarget::room(&other);
    chat.open_target(&target).await;
    until_key_download(&chat, "backupUnavailable").await;
    let asked_for_closed = || chat.requests_with(&in_the_path(&closed)).len();
    let asked_before = asked_for_closed();

    let walk = restore_with_the_walk_held(
        &chat,
        &bob,
        &[(FIRST_ROOM, &first), (OTHER_ROOM, &shown), (ROOM, &closed)],
        &first,
    )
    .await;

    walk.until_arrived().await;
    chat.until_bodies(&target, &["elsewhere"]).await;
    assert_eq!(asked_for_closed(), asked_before);
    walk.release();
    chat.session.security.until_room_keys_settled(room()).await;
    assert_eq!(asked_for_closed(), asked_before + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_backup_opening_asks_first_for_what_an_open_thread_shows() {
    let chat = Chat::start("restore-thread", true).await;
    let bob = Writer::new(&chat).await;
    let first = message_in_another_room(&chat, &bob, FIRST_ROOM, "$first").await;
    chat.say(vec![text("$root", "root", 1)]).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let content = json!({
        "msgtype": "m.text",
        "body": "in the thread",
        "m.relates_to": { "rel_type": "m.thread", "event_id": "$root" },
    });
    let (reply, session) = bob.encrypted("$reply", content, 2).await;
    chat.say(vec![reply]).await;
    let thread = thread_of("$root");
    chat.open_target(&thread).await;
    until_key_download(&chat, "backupUnavailable").await;

    let walk = restore_with_the_walk_held(
        &chat,
        &bob,
        &[(FIRST_ROOM, &first), (ROOM, &session)],
        &first,
    )
    .await;

    walk.until_arrived().await;
    chat.until_bodies(&thread, &["root", "in the thread"]).await;
    walk.release();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_opened_around_gets_its_key_from_the_backup() {
    let chat = Chat::start("focused-backup", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (focused, session) = bob.encrypted("$focused", plain("secret"), 1).await;
    let key = backup_on_server(&chat, &bob, "1", Some(&session)).await;
    open_backup(&chat, &key).await;
    chat.answer(move |line, _| {
        line.contains("/context/").then(|| {
            Route::ok(json!({
                "event": focused.clone(),
                "events_before": [],
                "events_after": [],
                "start": "b0",
                "end": "f0",
                "state": [],
            }))
        })
    });
    let target = focused_on("$focused");

    must(chat.session.timelines.open_focused(&target).await);

    chat.until_bodies(&target, &["secret"]).await;
    until_key_download(&chat, "complete").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_backup_opening_makes_a_room_never_opened_readable_in_the_room_list() {
    let chat = Chat::start("unopened-backup", true).await;
    let bob = Writer::new(&chat).await;
    let session = message_without_key(&chat, &bob).await;
    until_new_events_were_asked_for(&chat).await;
    let key = backup_on_server(&chat, &bob, "1", Some(&session)).await;

    open_backup(&chat, &key).await;

    chat.app
        .heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "room_summary"
                    && heard.data["id"] == ROOM
                    && heard.data.to_string().contains("secret")
            })
        })
        .await;
    assert_eq!(key_downloads_told(&chat).await, 0);
}

/// Finishing this verification is a reason to ask for what the backup lacked.
async fn verification_about_to_finish(chat: &Chat) -> String {
    until_new_events_were_asked_for(chat).await;
    let second = TestDevice::new(&chat.app.server, ALICE, "SECOND").await;
    must(second.outgoing.send_pending().await);
    shields::learn_keys_of(chat, ALICE).await;
    must(
        chat.session
            .security
            .start_sas_verification("SECOND", false)
            .await,
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_finished_verification_reads_what_the_same_backup_lacked_before() {
    let chat = Chat::start("verified-backup", true).await;
    let bob = Writer::new(&chat).await;
    let key = BackupDecryptionKey::new();
    serve_backup(&chat, &bob, &key, "1", None).await;
    open_backup(&chat, &key.to_base64()).await;
    let session = message_without_key(&chat, &bob).await;
    let target = chat.open().await;
    until_key_download(&chat, "keysNotInBackup").await;
    let flow = verification_about_to_finish(&chat).await;
    serve_backup(&chat, &bob, &key, "1", Some(&session)).await;

    chat.session.security.finish_flow_for_test(ALICE, &flow);

    chat.until_bodies(&target, &["secret"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn reading_a_page_again_does_not_ask_for_what_the_backup_lacked() {
    let chat = Chat::start("page-again", true).await;
    let bob = Writer::new(&chat).await;
    let key = BackupDecryptionKey::new();
    serve_backup(&chat, &bob, &key, "1", None).await;
    open_backup(&chat, &key.to_base64()).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event.clone()]).await;
    until_new_events_were_asked_for(&chat).await;
    let asked = chat.requests_with("/room_keys/keys/").len();
    assert!(asked > 0);

    let page = [must(Raw::from_json_string(event.to_string()))];
    chat.session
        .timelines
        .decrypt_page(room(), &page, KeyRequest::History)
        .await;

    until_new_events_were_asked_for(&chat).await;
    assert_eq!(chat.requests_with("/room_keys/keys/").len(), asked);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_of_a_session_being_fetched_shares_the_request_and_its_end() {
    let chat = Chat::start("page-decrypting", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (old, session) = bob.encrypted("$old", plain("old"), 1).await;
    let (new, _) = bob.encrypted("$new", plain("new"), 2).await;
    chat.deliver(json!({
        "timeline": [new],
        "prev_batch": "t1",
        "limited": true,
    }))
    .await;
    chat.answer(move |line, _| {
        line.contains("from=t1")
            .then(|| Route::ok(json!({ "chunk": [old.clone()], "start": "t1" })))
    });
    until_new_events_were_asked_for(&chat).await;
    let key = backup_on_server(&chat, &bob, "1", Some(&session)).await;
    let held = chat.app.server.requests.hold(ROOM_KEY);
    open_backup(&chat, &key).await;
    held.until_arrived().await;
    let target = chat.open().await;

    let paged = chat.session.timelines.load_previous(&target, 20).await;

    assert!(paged.is_ok(), "{paged:?}");
    assert!(chat.session.timelines.is_decrypting(room()));
    held.release();
    chat.until_bodies(&target, &["old", "new"]).await;
    until_key_download(&chat, "complete").await;
    assert!(!chat.session.timelines.is_decrypting(room()));
    assert_eq!(chat.app.server.requests.count(ROOM_KEY), 1);
    assert_eq!(key_downloads_told(&chat).await, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_became_readable_is_told_once_it_is_stored() {
    let chat = Chat::start("told-decrypted", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    let mut decrypted = chat.session.security.events_decrypted();

    release_keys(&chat);

    let told = must(decrypted.recv().await);
    assert_eq!(told.room_id, room());
    assert_eq!(told.event_ids, [event_id!("$a").to_owned()]);
    let stored = must(
        chat.session
            .store
            .read(|tx| tx.event(room(), event_id!("$a")))
            .await,
    );
    assert!(stored.is_some_and(|event| event.utd_session_id.is_none()));
}

/// As the app coming back, with what its store and the server hold.
async fn restarted(chat: Chat) -> Chat {
    let Chat {
        app,
        session,
        account,
    } = chat;
    drop((session, account));
    let (server, dir) = app.stop().await;
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;
    app.heard.until_listed(ROOM).await;
    let account = app.foreground();
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    Chat {
        app,
        account,
        session,
    }
}

/// A backup opening makes a request running at that moment run again, which
/// tests counting requests have to stay clear of.
async fn until_backup_resumed(chat: &Chat) {
    let mut phases = chat.session.security.backup_phases();
    must(
        phases
            .wait_for(|phase| *phase == BackupPhase::Enabled)
            .await,
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_start_does_not_ask_again_for_what_the_backup_was_looked_through_for() {
    let chat = Chat::start("start-look", true).await;
    let bob = Writer::new(&chat).await;
    message_without_key(&chat, &bob).await;
    until_new_events_were_asked_for(&chat).await;
    let key = backup_on_server(&chat, &bob, "1", None).await;
    open_backup(&chat, &key).await;
    while must(
        chat.session
            .store
            .read(|tx| tx.meta(MetaKey::KeysLookedUpInBackup))
            .await,
    )
    .is_none()
    {
        tokio::task::yield_now().await;
    }
    let asked = chat.app.server.requests.count(ROOM_KEY);
    assert_eq!(asked, 1);

    let chat = restarted(chat).await;
    until_backup_resumed(&chat).await;
    bob.new_session().await;
    bob.device.send_room_key(ALICE, room()).await;
    let (later, _) = bob.encrypted("$later", plain("later"), 2).await;
    chat.say(vec![later]).await;

    // The queue goes in order, so this one came after any look at the old one.
    while chat.app.server.requests.count(ROOM_KEY) == asked {
        tokio::task::yield_now().await;
    }
    until_new_events_were_asked_for(&chat).await;
    assert_eq!(chat.app.server.requests.count(ROOM_KEY), asked + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn opening_a_room_asks_only_for_what_comes_into_view() {
    let chat = Chat::start("view-only", true).await;
    let bob = Writer::new(&chat).await;
    let key = backup_on_server(&chat, &bob, "1", None).await;
    open_backup(&chat, &key).await;
    hold_keys(&chat);
    let beyond_the_view = 2;
    let mut events = Vec::new();
    for ts in 0..INITIAL_EVENTS + beyond_the_view {
        bob.new_session().await;
        bob.device.send_room_key(ALICE, room()).await;
        let id = format!("$event{ts}");
        let ts = u64::try_from(ts).unwrap_or_default();
        events.push(bob.encrypted(&id, plain("secret"), ts).await.0);
    }
    chat.say(events).await;
    until_new_events_were_asked_for(&chat).await;
    let chat = restarted(chat).await;
    until_backup_resumed(&chat).await;
    let requests = &chat.app.server.requests;
    let keys_asked_for = || requests.count(ROOM_KEY) - requests.count(&whole_room());
    let asked = keys_asked_for();
    let filling_in = requests.hold(&whole_room());

    let target = chat.open().await;

    until_key_download(&chat, "keysNotInBackup").await;
    assert_eq!(keys_asked_for() - asked, INITIAL_EVENTS);
    filling_in.release();

    chat.session.timelines.close(&target).await;
    chat.open_target(&target).await;
    assert_eq!(keys_asked_for() - asked, INITIAL_EVENTS);

    let paged = chat.session.timelines.load_previous(&target, 20).await;
    assert!(paged.is_ok(), "{paged:?}");
    chat.session.security.until_room_keys_settled(room()).await;
    assert_eq!(keys_asked_for() - asked, INITIAL_EVENTS + beyond_the_view);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_the_backup_lacks_is_told_from_a_backup_out_of_reach() {
    let chat = Chat::start("not-in-backup", true).await;
    let bob = Writer::new(&chat).await;
    message_without_key(&chat, &bob).await;
    let key = backup_on_server(&chat, &bob, "1", None).await;
    open_backup(&chat, &key).await;

    chat.open().await;

    until_key_download(&chat, "keysNotInBackup").await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_from_the_server_gets_its_keys_from_the_backup() {
    let chat = Chat::start("page-backup", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (old, session) = bob.encrypted("$old", plain("old"), 1).await;
    let key = backup_on_server(&chat, &bob, "1", Some(&session)).await;
    open_backup(&chat, &key).await;
    chat.deliver(json!({
        "timeline": [text("$new", "new", 2)],
        "prev_batch": "t1",
        "limited": true,
    }))
    .await;
    chat.answer(move |line, _| {
        line.contains("from=t1")
            .then(|| Route::ok(json!({ "chunk": [old.clone()], "start": "t1" })))
    });
    let target = chat.open().await;

    let paged = chat.session.timelines.load_previous(&target, 20).await;

    assert!(paged.is_ok(), "{paged:?}");
    chat.until_bodies(&target, &["old", "new"]).await;
}

mod shields {
    use super::*;
    use crate::timelines::tests::event;

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_message_in_a_room_without_encryption_has_no_shield() {
        let chat = Chat::start("shield-plain", false).await;
        chat.say(vec![text("$a", "a", 1)]).await;
        let target = chat.open().await;
        chat.until_bodies(&target, &["a"]).await;

        assert!(chat.shown(&target)[0]["shield"].is_null());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_message_sent_in_the_clear_in_an_encrypted_room_is_marked() {
        let chat = Chat::start("shield-clear", true).await;
        chat.say(vec![event("$a", BOB, 1, plain("clear"))]).await;
        let target = chat.open().await;
        chat.until_bodies(&target, &["clear"]).await;

        let expected = json!({ "colour": "red", "code": "sentInClear" });
        assert_eq!(chat.shown(&target)[0]["shield"], expected);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_message_that_could_not_be_decrypted_has_no_shield() {
        let chat = Chat::start("shield-utd", true).await;
        let bob = Writer::new(&chat).await;
        hold_keys(&chat);
        bob.device.send_room_key(ALICE, room()).await;
        let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
        chat.say(vec![event]).await;
        let target = chat.open().await;
        chat.until_shown(&target, |shown| shown.len() == 1 && utd(&shown[0]))
            .await;

        assert!(chat.shown(&target)[0]["shield"].is_null());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_decrypted_message_takes_its_shield_from_the_sending_device() {
        let chat = Chat::start("shield-device", true).await;
        let bob = Writer::new(&chat).await;
        bob.device.send_room_key(ALICE, room()).await;
        let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
        chat.say(vec![event]).await;
        let target = chat.open().await;
        chat.until_bodies(&target, &["secret"]).await;

        let expected = json!({ "colour": "red", "code": "unsignedDevice" });
        assert_eq!(chat.shown(&target)[0]["shield"], expected);
    }

    fn has_shield(shown: &[Value], code: &str) -> bool {
        shown
            .first()
            .is_some_and(|message| message["shield"]["code"] == code)
    }

    fn has_no_shield(shown: &[Value]) -> bool {
        shown
            .first()
            .is_some_and(|message| message["shield"].is_null())
    }

    async fn bootstrapped(device: &TestDevice) {
        must(
            device
                .driver
                .bootstrap_cross_signing_if_needed(&device.net, &device.outgoing, None)
                .await,
        );
    }

    /// Has Alice fetch the keys of `user`, and returns once she holds what
    /// the server has. She may have taken them in before this asks, from a
    /// query of her own that the server answered late, and then hears of no
    /// change, so what she holds is what is waited for.
    pub(super) async fn learn_keys_of(chat: &Chat, user: &str) {
        chat.app.server.state().announce_device_change(user);
        chat.app.sync_rooms(json!({})).await;
        loop {
            let machine = chat.session.crypto.machine();
            let mut changes = machine.store().identities_stream_raw().boxed();
            drop(machine);
            loop {
                if holds_keys_of(chat, user).await {
                    return;
                }
                // A machine that was replaced ends its stream.
                if changes.next().await.is_none() {
                    break;
                }
            }
        }
    }

    /// Whether Alice holds the cross-signing keys of `user` and the device
    /// keys, with every signature, that the server answers a query with.
    async fn holds_keys_of(chat: &Chat, user: &str) -> bool {
        let on_server = {
            let state = chat.app.server.state();
            let answer = state.query_keys(&json!({ "device_keys": { user: [] } }));
            must(serde_json::from_slice::<Value>(&answer.body))
        };
        let machine = chat.session.crypto.machine();
        let user_id = owned_user(user);
        let identity = must(machine.get_identity(&user_id, None).await);
        let (master, self_signing) = match &identity {
            None => (Value::Null, Value::Null),
            Some(UserIdentity::Own(identity)) => (
                must(serde_json::to_value(identity.master_key().as_ref())),
                must(serde_json::to_value(identity.self_signing_key().as_ref())),
            ),
            Some(UserIdentity::Other(identity)) => (
                must(serde_json::to_value(identity.master_key().as_ref())),
                must(serde_json::to_value(identity.self_signing_key().as_ref())),
            ),
        };
        let devices = must(machine.get_user_devices(&user_id, None).await);
        let held: serde_json::Map<String, Value> = devices
            .devices()
            .map(|device| {
                let keys = must(serde_json::to_value(device.as_device_keys()));
                (device.device_id().to_string(), keys["signatures"].clone())
            })
            .collect();
        let served: serde_json::Map<String, Value> = on_server["device_keys"][user]
            .as_object()
            .into_iter()
            .flatten()
            .map(|(id, keys)| (id.clone(), keys["signatures"].clone()))
            .collect();
        let same = |held: &Value, served: &Value| {
            ["keys", "signatures"]
                .iter()
                .all(|field| held[field] == served[field])
        };
        same(&master, &on_server["master_keys"][user])
            && same(&self_signing, &on_server["self_signing_keys"][user])
            && held == served
    }

    async fn identity_of(chat: &Chat, user: &str) -> UserIdentity {
        let machine = chat.session.crypto.machine();
        let identity = must(machine.get_identity(&owned_user(user), None).await);
        identity.unwrap_or_else(|| panic!("no identity of {user}"))
    }

    /// A device of Alice that makes her a new identity, and with it signs
    /// the identity of Bob.
    async fn new_identity_trusting_bob(chat: &Chat, device: &str) -> TestDevice {
        let device = TestDevice::new(&chat.app.server, ALICE, device).await;
        bootstrapped(&device).await;
        let bob = owned_user(BOB);
        let guard = must(device.driver.guard().await);
        must(guard.update_tracked_users([&*bob]).await);
        drop(guard);
        must(device.outgoing.send_pending().await);
        let machine = device.driver.machine();
        let identity = must(machine.get_identity(&bob, None).await);
        drop(machine);
        let Some(UserIdentity::Other(identity)) = identity else {
            panic!("the new device knows nothing of Bob");
        };
        let signature = must(identity.verify().await);
        must(
            device
                .net
                .send_with(signature, SendOptions::until_cancelled())
                .await,
        );
        device
    }

    /// As after verifying herself, which only a device with the keys can
    /// follow up on with a signature.
    async fn trust_own_identity(chat: &Chat) {
        let UserIdentity::Own(identity) = identity_of(chat, ALICE).await else {
            panic!("Alice is someone else");
        };
        let _no_keys_to_sign_with = identity.verify().await;
    }

    /// Leaves Alice having verified Bob, which she will remember.
    async fn verified_bob(chat: &Chat) {
        learn_keys_of(chat, BOB).await;
        let UserIdentity::Other(identity) = identity_of(chat, BOB).await else {
            panic!("Bob is Alice");
        };
        let signature = must(identity.verify().await);
        must(
            chat.session
                .net
                .send_with(signature, SendOptions::until_cancelled())
                .await,
        );
        learn_keys_of(chat, BOB).await;
        assert!(identity_of(chat, BOB).await.is_verified());
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_device_its_owner_signs_loses_its_warning_without_decrypting_again() {
        let chat = Chat::start("shield-signed", true).await;
        let bob = Writer::new(&chat).await;
        bob.device.send_room_key(ALICE, room()).await;
        let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
        chat.say(vec![event]).await;
        let target = chat.open().await;
        chat.until_shown(&target, |shown| has_shield(shown, "unsignedDevice"))
            .await;
        let attempts = chat.session.timelines.decrypt_attempts();

        bootstrapped(&bob.device).await;
        learn_keys_of(&chat, BOB).await;

        chat.until_shown(&target, has_no_shield).await;
        assert_eq!(chat.session.timelines.decrypt_attempts(), attempts);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_new_identity_of_someone_verified_turns_the_warning_to_a_violation() {
        let chat = Chat::start("shield-violation", true).await;
        let bob = Writer::new(&chat).await;
        bootstrapped(&bob.device).await;
        verified_bob(&chat).await;
        let phone = Writer {
            device: TestDevice::new(&chat.app.server, BOB, "BOBPHONE").await,
        };
        must(phone.device.outgoing.send_pending().await);
        learn_keys_of(&chat, BOB).await;
        phone.device.send_room_key(ALICE, room()).await;
        let (event, _) = phone.encrypted("$a", plain("secret"), 1).await;
        chat.say(vec![event]).await;
        let target = chat.open().await;
        chat.until_shown(&target, |shown| has_shield(shown, "unsignedDevice"))
            .await;
        let attempts = chat.session.timelines.decrypt_attempts();

        chat.app.server.state().forget_signing_keys(BOB);
        bootstrapped(&phone.device).await;
        learn_keys_of(&chat, BOB).await;

        chat.until_shown(&target, |shown| has_shield(shown, "verificationViolation"))
            .await;

        must(identity_of(&chat, BOB).await.withdraw_verification().await);

        chat.until_shown(&target, has_no_shield).await;
        assert_eq!(chat.session.timelines.decrypt_attempts(), attempts);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn verifying_a_new_identity_of_ones_own_clears_those_it_trusts() {
        let chat = Chat::start("shield-own", true).await;
        let bob = Writer::new(&chat).await;
        bootstrapped(&bob.device).await;
        verified_bob(&chat).await;
        chat.app.server.state().forget_signing_keys(ALICE);
        let _alices_tablet = new_identity_trusting_bob(&chat, "ALICETABLET").await;
        learn_keys_of(&chat, ALICE).await;
        learn_keys_of(&chat, BOB).await;
        assert!(identity_of(&chat, BOB).await.was_previously_verified());
        assert!(!identity_of(&chat, BOB).await.is_verified());
        bob.device.send_room_key(ALICE, room()).await;
        let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
        chat.say(vec![event]).await;
        let target = chat.open().await;
        chat.until_shown(&target, |shown| has_shield(shown, "verificationViolation"))
            .await;
        let attempts = chat.session.timelines.decrypt_attempts();

        trust_own_identity(&chat).await;

        chat.until_shown(&target, has_no_shield).await;
        assert_eq!(chat.session.timelines.decrypt_attempts(), attempts);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn a_new_device_signed_under_a_known_identity_loses_its_warning() {
        let chat = Chat::start("shield-signed-later", true).await;
        let bob = Writer::new(&chat).await;
        bootstrapped(&bob.device).await;
        learn_keys_of(&chat, BOB).await;
        let phone = Writer {
            device: TestDevice::new(&chat.app.server, BOB, "BOBPHONE").await,
        };
        phone.device.send_room_key(ALICE, room()).await;
        let (event, _) = phone.encrypted("$a", plain("secret"), 1).await;
        chat.say(vec![event]).await;
        let target = chat.open().await;
        chat.until_shown(&target, |shown| has_shield(shown, "unsignedDevice"))
            .await;

        let bobs_machine = bob.device.driver.machine();
        must(bobs_machine.update_tracked_users([&*owned_user(BOB)]).await);
        must(bobs_machine.mark_all_tracked_users_as_dirty().await);
        must(bob.device.outgoing.send_pending().await);
        let phones_keys = must(
            bobs_machine
                .get_device(&owned_user(BOB), &owned_device("BOBPHONE"), None)
                .await,
        );
        let Some(phones_keys) = phones_keys else {
            panic!("Bob's device knows nothing of his phone");
        };
        let signature = must(phones_keys.verify().await);
        must(
            bob.device
                .net
                .send_with(signature, SendOptions::until_cancelled())
                .await,
        );
        learn_keys_of(&chat, BOB).await;

        chat.until_shown(&target, has_no_shield).await;
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn trust_keeps_being_followed_after_another_process_had_the_store() {
        let chat = Chat::start("shield-rebuilt", true).await;
        let bob = Writer::new(&chat).await;
        bob.device.send_room_key(ALICE, room()).await;
        let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
        chat.say(vec![event]).await;
        let target = chat.open().await;
        chat.until_shown(&target, |shown| has_shield(shown, "unsignedDevice"))
            .await;
        let mut rebuilds = chat.session.crypto.rebuilds();

        hold_keys(&chat);
        bob.new_session().await;
        bob.device.send_room_key(ALICE, room()).await;
        let suspended = suspend_e2ee_sync(&chat);
        take_in_elsewhere(&chat, &own_device(&chat)).await;
        suspended.store(false, Ordering::SeqCst);
        release_keys(&chat);
        chat.app.sync_rooms(json!({})).await;
        must(rebuilds.changed().await);
        bootstrapped(&bob.device).await;
        chat.app.server.state().announce_device_change(BOB);
        chat.app.sync_rooms(json!({})).await;

        chat.until_shown(&target, has_no_shield).await;
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_stayed_undecrypted_reads_after_a_restart_once_the_key_is_there() {
    let chat = Chat::start("restart-retry", true).await;
    let bob = Writer::new(&chat).await;
    hold_keys(&chat);
    bob.device.send_room_key(ALICE, room()).await;
    let (event, _) = bob.encrypted("$a", plain("secret"), 1).await;
    chat.say(vec![event]).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == 1 && utd(&shown[0]))
        .await;

    let device = own_device(&chat);
    let store = chat.account.dir().store();
    let Chat {
        app,
        session,
        account,
    } = chat;
    drop((session, account));
    let (server, dir) = app.stop().await;
    take_in_at(&server, &store, &device).await;

    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;
    app.heard.until_listed(ROOM).await;
    let account = app.foreground();
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let chat = Chat {
        app,
        account,
        session,
    };
    chat.open_target(&target).await;

    chat.until_bodies(&target, &["secret"]).await;
}

/// Bob's keys went up before anyone shared a room with him, so no device list
/// change will ever speak of him: joining alone has to bring him to Alice's
/// attention, for her to encrypt to him.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_who_uploaded_keys_before_being_invited_gets_the_room_key() {
    let app = App::start("keys-before-invite").await;
    let bob = TestDevice::new(&app.server, BOB, "BOBDEVICE").await;
    must(bob.outgoing.send_pending().await);
    let chat = Chat::on(app, true).await;

    let bob_id = owned_user(BOB);
    let net = chat.session.net.clone();
    let machine = chat.session.crypto.machine();
    let mut devices = machine.store().devices_stream();
    while must(
        machine
            .get_device(&bob_id, &owned_device("BOBDEVICE"), None)
            .await,
    )
    .is_none()
    {
        devices.next().await;
    }
    let outgoing =
        OutgoingRequests::new(chat.session.crypto.clone(), net.clone(), Arc::new(NoRooms));
    must(
        outgoing
            .establish_sessions([bob_id.as_ref()].into_iter())
            .await,
    );

    let guard = must(chat.session.crypto.guard().await);
    let requests = must(
        guard
            .share_room_key(
                room(),
                [bob_id.as_ref()].into_iter(),
                EncryptionSettings::default(),
            )
            .await,
    );
    assert!(!requests.is_empty(), "Alice doesn't know of Bob's device");
    for request in requests {
        let response = must(
            net.send(send_event_to_device::v3::Request::new_raw(
                request.event_type.clone(),
                request.txn_id.clone(),
                request.messages.clone(),
            ))
            .await,
        );
        must(guard.mark_request_as_sent(&request.txn_id, &response).await);
    }
    let content: RoomMessageEventContent = must(serde_json::from_value(plain("hello")));
    let encrypted = must(guard.encrypt_room_event(room(), content).await);
    drop(guard);

    let events = chat.app.server.state().inbox(BOB, "BOBDEVICE");
    let events: Vec<Raw<AnyToDeviceEvent>> = must(serde_json::from_value(json!(events)));
    let guard = must(bob.driver.guard().await);
    must(
        guard
            .receive_sync_changes_msc4186(
                EncryptionSyncChanges {
                    to_device_events: events,
                    changed_devices: &DeviceLists::new(),
                    one_time_keys_counts: &BTreeMap::new(),
                    unused_fallback_keys: None,
                    next_batch_token: None,
                },
                &DecryptionSettings {
                    sender_device_trust_requirement: TrustRequirement::Untrusted,
                },
            )
            .await,
    );
    drop(guard);
    let wire = json!({
        "type": "m.room.encrypted",
        "event_id": "$hello",
        "sender": ALICE,
        "origin_server_ts": 1,
        "room_id": ROOM,
        "content": must(serde_json::from_str::<Value>(encrypted.content.json().get())),
    });
    let wire: Raw<matrix_sdk_crypto::types::events::room::encrypted::EncryptedEvent> =
        must(serde_json::from_value(wire));
    let decrypted = must(
        bob.driver
            .machine()
            .try_decrypt_room_event(
                &wire,
                room(),
                &DecryptionSettings {
                    sender_device_trust_requirement: TrustRequirement::Untrusted,
                },
            )
            .await,
    );
    let RoomEventDecryptionResult::Decrypted(decrypted) = decrypted else {
        panic!("Bob can't read what Alice sent him");
    };
    let decrypted: Value = must(decrypted.event.deserialize_as_unchecked());
    assert_eq!(decrypted["content"]["body"], "hello");
}
