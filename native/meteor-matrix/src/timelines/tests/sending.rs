//! What the send queue holds, in the timelines of its room.

use super::{Chat, event, must, room, text, thread_of};
use crate::runtime::testing::state_event;
use crate::send::{
    LocalEcho, OutgoingMentions, OutgoingText, RoomMessages, SendTarget, SendUpdate,
};
use meteor_dto::{ChangedIdentityData, ChatSendFailureData};
use meteor_net::testing::Route;
use meteor_store::SendKind;
use meteor_timeline::item::{ItemId, LocalSendState};
use ruma::OwnedTransactionId;
use ruma::{MilliSecondsSinceUnixEpoch, TransactionId, UInt, owned_event_id};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

fn hello() -> OutgoingText {
    OutgoingText {
        body: "hello".to_owned(),
        formatted_body: None,
        mentions: OutgoingMentions::default(),
        is_emote: false,
    }
}

fn target() -> SendTarget {
    SendTarget::room(room().to_owned())
}

async fn send_hello(chat: &Chat, target: &SendTarget) -> OwnedTransactionId {
    let messages = RoomMessages::new(chat.session.clone());
    must(messages.send_text(target, hello(), None).await)
}

fn unique_ids(shown: &[Value]) -> usize {
    let ids = shown.iter().map(|message| message["id"].to_string());
    ids.collect::<HashSet<_>>().len()
}

fn has_hello(shown: &[Value]) -> bool {
    shown.iter().any(|message| message["body"] == "hello")
}

fn hello_state(shown: &[Value]) -> Option<&Value> {
    let hello = shown.iter().find(|message| message["body"] == "hello")?;
    hello.get("sendState").filter(|state| !state.is_null())
}

/// The event a send becomes, as sync brings it back.
fn came_back(transaction_id: &TransactionId) -> Value {
    let mut sent = event(
        "$sent",
        crate::crypto::test_server::ALICE,
        50,
        json!({ "msgtype": "m.text", "body": "hello" }),
    );
    sent["unsigned"] = json!({ "transaction_id": transaction_id.as_str() });
    sent
}

/// A row the queue has yet to send, kept away from any server.
fn local_echo_of_hello() -> LocalEcho {
    LocalEcho {
        room_id: room().to_owned(),
        transaction_id: "queued".into(),
        kind: SendKind::Message,
        event_type: "m.room.message".to_owned(),
        content: json!({ "msgtype": "m.text", "body": "hello" }),
        timestamp: MilliSecondsSinceUnixEpoch(UInt::MIN),
        state: LocalSendState::Queued,
        target: None,
        place_in_line: Some(2),
    }
}

fn queued_hello() -> SendUpdate {
    SendUpdate::Echo(local_echo_of_hello())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_shows_at_once_and_stays_one_row_when_it_comes_back() {
    let chat = Chat::start("timeline-send-echo", false).await;
    let target_view = chat.open().await;
    let transaction_id = send_hello(&chat, &target()).await;
    chat.until_shown(&target_view, has_hello).await;
    chat.until_shown(&target_view, |shown| hello_state(shown).is_none())
        .await;

    chat.say(vec![came_back(&transaction_id)]).await;
    chat.settled(&target_view).await;

    let hellos = chat.bodies(&target_view);
    assert_eq!(hellos.iter().filter(|body| *body == "hello").count(), 1);
    assert!(
        chat.shown(&target_view)
            .iter()
            .any(|message| message["eventId"] == "$sent"),
    );
}

/// Reconnecting brings the room's state along with what was sent meanwhile,
/// and new state projects every item again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_coming_back_along_with_new_state_stays_one_row() {
    let chat = Chat::start("timeline-send-echo-with-state", false).await;
    let target_view = chat.open().await;
    let transaction_id = send_hello(&chat, &target()).await;
    chat.until_shown(&target_view, |shown| {
        has_hello(shown) && hello_state(shown).is_none()
    })
    .await;

    let pins = state_event("m.room.pinned_events", "", json!({ "pinned": ["$a"] }));
    chat.deliver(json!({
        "required_state": [pins],
        "timeline": [came_back(&transaction_id)],
    }))
    .await;
    chat.settled(&target_view).await;

    let shown = chat.shown(&target_view);
    assert_eq!(shown.iter().filter(|m| m["body"] == "hello").count(), 1);
    assert_eq!(unique_ids(&shown), shown.len(), "{shown:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_went_out_before_the_room_opened_shows_when_it_does() {
    let chat = Chat::start("timeline-send-before-open", false).await;
    send_hello(&chat, &target()).await;
    chat.app
        .heard
        .until(|_| !chat.requests_with("/send/").is_empty())
        .await;

    let target_view = chat.open().await;

    chat.until_shown(&target_view, has_hello).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_to_a_thread_shows_in_the_thread_alone() {
    let chat = Chat::start("timeline-send-thread", false).await;
    chat.say(vec![text("$root", "root", 1)]).await;
    let main = chat.open().await;
    let thread = thread_of("$root");
    chat.open_target(&thread).await;
    let in_thread = SendTarget {
        room_id: room().to_owned(),
        thread_root: Some(owned_event_id!("$root")),
    };
    let _still_going_out = chat.app.server.requests.hold("/send/m.room.message");

    let transaction_id = send_hello(&chat, &in_thread).await;

    chat.until_shown(&thread, has_hello).await;
    chat.all_taken().await;
    assert!(!has_hello(&chat.shown(&main)));

    let gone = SendUpdate::Gone {
        room_id: room().to_owned(),
        transaction_id,
    };
    chat.session.timelines.take_send_update(gone).await;
    assert!(!has_hello(&chat.shown(&thread)));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_paused_queue_shows_its_messages_as_waiting_until_it_goes_on() {
    let chat = Chat::start("timeline-send-paused", false).await;
    let target_view = chat.open().await;
    chat.all_taken().await;
    let timelines = &chat.session.timelines;
    timelines.take_send_update(queued_hello()).await;
    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("sending"))
    );
    let pause = |paused| SendUpdate::Paused {
        room_id: room().to_owned(),
        paused,
    };

    timelines.take_send_update(pause(true)).await;
    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("waiting"))
    );

    timelines.take_send_update(pause(false)).await;
    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("sending"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_behind_a_failed_one_shows_as_waiting_until_that_one_is_dealt_with() {
    let chat = Chat::start("timeline-send-behind-failed", false).await;
    let target_view = chat.open().await;
    chat.all_taken().await;
    let timelines = &chat.session.timelines;
    timelines.take_send_update(queued_hello()).await;
    let failed = |kind, state| {
        SendUpdate::Echo(LocalEcho {
            transaction_id: "refused".into(),
            kind,
            state,
            content: json!({ "msgtype": "m.text", "body": "refused" }),
            place_in_line: Some(1),
            ..local_echo_of_hello()
        })
    };

    timelines
        .take_send_update(failed(SendKind::Message, LocalSendState::Failed(None)))
        .await;
    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("waiting"))
    );

    timelines
        .take_send_update(failed(SendKind::Message, LocalSendState::Queued))
        .await;
    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("sending"))
    );

    timelines
        .take_send_update(failed(SendKind::Message, LocalSendState::Failed(None)))
        .await;
    timelines
        .take_send_update(SendUpdate::Gone {
            room_id: room().to_owned(),
            transaction_id: "refused".into(),
        })
        .await;
    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("sending"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_reaction_holds_no_message_back() {
    let chat = Chat::start("timeline-send-failed-reaction", false).await;
    let target_view = chat.open().await;
    chat.all_taken().await;
    let timelines = &chat.session.timelines;
    timelines.take_send_update(queued_hello()).await;

    timelines
        .take_send_update(SendUpdate::Echo(LocalEcho {
            transaction_id: "reaction".into(),
            kind: SendKind::Reaction,
            state: LocalSendState::Failed(None),
            place_in_line: None,
            ..local_echo_of_hello()
        }))
        .await;

    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("sending"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_large_file_holds_no_text_back() {
    let chat = Chat::start("timeline-send-failed-large-file", false).await;
    let target_view = chat.open().await;
    chat.all_taken().await;
    let timelines = &chat.session.timelines;
    timelines
        .take_send_update(SendUpdate::Echo(LocalEcho {
            transaction_id: "large".into(),
            state: LocalSendState::Failed(None),
            content: json!({ "msgtype": "m.file", "body": "large.bin" }),
            place_in_line: None,
            ..local_echo_of_hello()
        }))
        .await;

    timelines.take_send_update(queued_hello()).await;

    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("sending"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_file_goes_on_uploading_behind_a_failed_text() {
    let chat = Chat::start("timeline-send-large-behind-failed", false).await;
    let target_view = chat.open().await;
    chat.all_taken().await;
    let timelines = &chat.session.timelines;
    timelines
        .take_send_update(SendUpdate::Echo(LocalEcho {
            place_in_line: None,
            ..local_echo_of_hello()
        }))
        .await;

    timelines
        .take_send_update(SendUpdate::Echo(LocalEcho {
            transaction_id: "refused".into(),
            state: LocalSendState::Failed(None),
            content: json!({ "msgtype": "m.text", "body": "refused" }),
            place_in_line: Some(1),
            ..local_echo_of_hello()
        }))
        .await;

    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("sending"))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failure_holds_back_only_what_stands_behind_it() {
    let chat = Chat::start("timeline-send-failure-behind", false).await;
    let target_view = chat.open().await;
    chat.all_taken().await;
    let timelines = &chat.session.timelines;
    timelines.take_send_update(queued_hello()).await;

    timelines
        .take_send_update(SendUpdate::Echo(LocalEcho {
            transaction_id: "refused".into(),
            state: LocalSendState::Failed(None),
            content: json!({ "msgtype": "m.text", "body": "refused" }),
            place_in_line: Some(3),
            ..local_echo_of_hello()
        }))
        .await;

    assert_eq!(
        hello_state(&chat.shown(&target_view)),
        Some(&json!("sending"))
    );
}

fn hello_rows(shown: &[Value]) -> Vec<&Value> {
    let hellos = shown.iter().filter(|message| message["body"] == "hello");
    hellos.collect()
}

/// Pins fetch what they miss, which takes the event in far from where it
/// belongs: the view only gets to it through the gap in front of it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_loaded_ahead_of_its_place_shows_throughout_and_lands_there() {
    let chat = Chat::start("timeline-send-loaded-ahead", false).await;
    chat.say(vec![text("$1", "before", 1)]).await;
    let target_view = chat.open().await;
    let transaction_id = send_hello(&chat, &target()).await;
    chat.until_shown(&target_view, |shown| {
        has_hello(shown) && hello_state(shown).is_none()
    })
    .await;
    let shown = chat.shown(&target_view);
    let sent_id = hello_rows(&shown)[0]["eventId"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    let row_id = hello_rows(&shown)[0]["id"].clone();

    let sent = event(
        &sent_id,
        crate::crypto::test_server::ALICE,
        50,
        json!({ "msgtype": "m.text", "body": "hello" }),
    );
    let gap_is_open = Arc::new(AtomicBool::new(false));
    let (fetched, page, can_page) = (sent.clone(), sent, gap_is_open.clone());
    chat.answer(move |line, _| {
        if line.contains("/event/") {
            return Some(Route::ok(fetched.clone()));
        }
        (line.contains("/messages") && can_page.load(Ordering::SeqCst)).then(|| {
            Route::ok(json!({ "chunk": [page.clone()], "start": "gap", "end": "gap-end" }))
        })
    });
    chat.deliver(
        json!({ "timeline": [text("$2", "after", 60)], "limited": true, "prev_batch": "gap" }),
    )
    .await;
    chat.all_taken().await;

    let pins = state_event("m.room.pinned_events", "", json!({ "pinned": [&sent_id] }));
    chat.deliver(json!({ "required_state": [pins] })).await;
    chat.app
        .heard
        .until(|_| !chat.requests_with("/event/").is_empty())
        .await;
    chat.app
        .heard
        .until(|heard| {
            let mut pins = heard.iter().filter(|heard| heard.name == "pinned_messages");
            pins.next_back()
                .is_some_and(|pins| pins.data["messages"][0]["message"]["body"] == "hello")
        })
        .await;
    chat.settled(&target_view).await;

    let shown = chat.shown(&target_view);
    let rows = hello_rows(&shown);
    assert_eq!(rows.len(), 1, "{shown:?}");
    assert_eq!(rows[0]["id"], row_id);
    assert_eq!(rows[0]["eventId"], sent_id.as_str());
    assert!(hello_state(&shown).is_none());

    let gone = SendUpdate::Gone {
        room_id: room().to_owned(),
        transaction_id,
    };
    chat.session.timelines.take_send_update(gone).await;
    chat.settled(&target_view).await;
    assert_eq!(hello_rows(&chat.shown(&target_view)).len(), 1);

    gap_is_open.store(true, Ordering::SeqCst);
    must(chat.session.timelines.load_previous(&target_view, 20).await);
    chat.until_shown(&target_view, |shown| {
        shown.iter().position(|message| message["body"] == "hello") == Some(1)
    })
    .await;

    let shown = chat.shown(&target_view);
    let rows = hello_rows(&shown);
    assert_eq!(rows.len(), 1, "{shown:?}");
    assert_eq!(rows[0]["id"], row_id);
    assert_eq!(chat.bodies(&target_view)[..3], ["before", "hello", "after"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_row_that_left_unseen_goes_when_the_queue_is_read_again() {
    let chat = Chat::start("timeline-send-lost-update", false).await;
    let target_view = chat.open().await;
    chat.all_taken().await;
    let timelines = &chat.session.timelines;
    timelines.take_send_update(queued_hello()).await;
    assert!(has_hello(&chat.shown(&target_view)));

    timelines.send_updates_lost().await;

    assert!(!has_hello(&chat.shown(&target_view)));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_a_limited_batch_skipped_stays_until_a_page_brings_it() {
    let chat = Chat::start("timeline-send-limited", false).await;
    chat.say(vec![text("$1", "before", 1)]).await;
    let target_view = chat.open().await;
    let transaction_id = send_hello(&chat, &target()).await;
    chat.until_shown(&target_view, |shown| {
        has_hello(shown) && hello_state(shown).is_none()
    })
    .await;

    chat.deliver(
        json!({ "timeline": [text("$2", "after", 60)], "limited": true, "prev_batch": "gap" }),
    )
    .await;
    chat.app
        .heard
        .until(|_| !chat.requests_with("/messages").is_empty())
        .await;
    chat.all_taken().await;
    let gone = SendUpdate::Gone {
        room_id: room().to_owned(),
        transaction_id: transaction_id.clone(),
    };
    chat.session.timelines.take_send_update(gone).await;
    assert!(has_hello(&chat.shown(&target_view)));

    chat.say(vec![came_back(&transaction_id)]).await;
    chat.settled(&target_view).await;
    let hellos = chat.bodies(&target_view);
    assert_eq!(hellos.iter().filter(|body| *body == "hello").count(), 1);
}

const IMAGE_KEY: &str = "mxc://localhost/party";

fn party_shortcode(shown: &[Value]) -> Option<&Value> {
    shown
        .iter()
        .find(|message| message["eventId"] == "$1")?
        .get("reactions")?
        .as_array()?
        .iter()
        .find(|reaction| reaction["key"] == IMAGE_KEY)?
        .get("shortcode")
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_image_reaction_keeps_its_name_from_the_echo_to_its_event() {
    let chat = Chat::start("timeline-send-shortcode", false).await;
    chat.say(vec![text("$1", "party?", 1)]).await;
    let target_view = chat.open().await;
    let messages = RoomMessages::new(chat.session.clone());
    let added = messages
        .toggle_reaction(&target(), &owned_event_id!("$1"), IMAGE_KEY, Some("party"))
        .await;
    assert_eq!(added.ok(), Some(true));
    chat.until_shown(&target_view, |shown| {
        party_shortcode(shown) == Some(&json!(":party:"))
    })
    .await;

    let mut reaction = event(
        "$reaction",
        crate::crypto::test_server::ALICE,
        2,
        json!({
            "m.relates_to": { "rel_type": "m.annotation", "event_id": "$1", "key": IMAGE_KEY },
            "com.beeper.reaction.shortcode": ":party:",
        }),
    );
    reaction["type"] = json!("m.reaction");
    chat.say(vec![reaction]).await;
    chat.settled(&target_view).await;
    assert_eq!(
        party_shortcode(&chat.shown(&target_view)),
        Some(&json!(":party:")),
    );
}

fn failed_change_of_first(shown: &[Value]) -> Option<&Value> {
    let message = shown.iter().find(|message| message["eventId"] == "$1")?;
    message
        .get("failedChange")
        .filter(|change| !change.is_null())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_edit_shows_on_its_message_until_it_is_retried() {
    let chat = Chat::start("timeline-send-failed-edit", false).await;
    chat.say(vec![text("$1", "before", 1)]).await;
    let target_view = chat.open().await;
    chat.all_taken().await;
    let timelines = &chat.session.timelines;
    let edit = |state| {
        SendUpdate::Echo(LocalEcho {
            transaction_id: "edit".into(),
            kind: SendKind::Edit,
            content: json!({
                "msgtype": "m.text",
                "body": "* after",
                "m.new_content": { "msgtype": "m.text", "body": "after" },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$1" },
            }),
            state,
            target: Some(ItemId::Event(owned_event_id!("$1"))),
            ..local_echo_of_hello()
        })
    };
    let failure = ChatSendFailureData::VerifiedIdentityChanged {
        users: vec![ChangedIdentityData {
            user_id: "@bob:localhost".to_owned(),
            display_name: "Bob".to_owned(),
        }],
    };

    timelines
        .take_send_update(edit(LocalSendState::Failed(Some(failure))))
        .await;
    let shown = chat.shown(&target_view);
    assert_eq!(
        failed_change_of_first(&shown),
        Some(&json!({
            "transactionId": "edit",
            "failure": {
                "kind": "verifiedIdentityChanged",
                "users": [{ "userId": "@bob:localhost", "displayName": "Bob" }],
            },
        })),
        "{shown:?}"
    );

    timelines
        .take_send_update(edit(LocalSendState::Queued))
        .await;
    assert_eq!(failed_change_of_first(&chat.shown(&target_view)), None);
}

fn poll_of_first(shown: &[Value]) -> Option<&Value> {
    shown
        .iter()
        .find(|message| message["eventId"] == "$poll")?
        .get("content")?
        .get("poll")
}

fn own_choice(poll: &Value) -> Vec<&str> {
    let answers = poll["answers"].as_array().into_iter().flatten();
    answers
        .filter(|answer| answer["isSelected"] == true)
        .filter_map(|answer| answer["id"].as_str())
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn votes_and_the_end_of_a_poll_show_before_they_come_back() {
    let chat = Chat::start("timeline-send-poll-votes", false).await;
    let mut poll = event(
        "$poll",
        crate::crypto::test_server::ALICE,
        1,
        json!({
            "org.matrix.msc1767.text": "Fruit?",
            "org.matrix.msc3381.poll.start": {
                "question": { "org.matrix.msc1767.text": "Fruit?" },
                "kind": "org.matrix.msc3381.poll.disclosed",
                "max_selections": 3,
                "answers": [
                    { "id": "a", "org.matrix.msc1767.text": "Apple" },
                    { "id": "b", "org.matrix.msc1767.text": "Banana" },
                ],
            },
        }),
    );
    poll["type"] = json!("org.matrix.msc3381.poll.start");
    chat.say(vec![poll]).await;
    let target_view = chat.open().await;
    let messages = RoomMessages::new(chat.session.clone());
    let poll_id = owned_event_id!("$poll");

    must(
        messages
            .toggle_poll_answer(&target(), &poll_id, "a".to_owned())
            .await,
    );
    must(
        messages
            .toggle_poll_answer(&target(), &poll_id, "b".to_owned())
            .await,
    );
    chat.until_shown(&target_view, |shown| {
        poll_of_first(shown).is_some_and(|poll| own_choice(poll) == ["a", "b"])
    })
    .await;

    must(messages.end_poll(&target(), &poll_id).await);
    chat.until_shown(&target_view, |shown| {
        poll_of_first(shown).is_some_and(|poll| poll["isClosed"] == true)
    })
    .await;
}
