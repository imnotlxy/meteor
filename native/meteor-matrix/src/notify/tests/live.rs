//! What the running session tells of the events sync brings: the rules the
//! app's notification coordinator had for itself, which it worked out from
//! how the rows of the room list changed.

mod interleaved;

use super::*;
use crate::accounts::NotificationSwitches;
use meteor_dto::IncomingCallKindData;
use std::sync::atomic::{AtomicUsize, Ordering};

const OTHER: &str = "!other:localhost";
/// A room whose messages mark how far the telling has got.
const MARKS: &str = "!marks:localhost";
const CAROL: &str = "@carol:localhost";
/// Where what arrived for a room has been looked at.
const LOOKED: &str = "notify.live.looked";
/// Where the wait for the keys of what arrived for a room is over.
const SETTLED: &str = "notify.live.waited";

/// Alice's app, running and in the rooms, with nothing in them yet.
struct Live {
    app: App,
    _account: Arc<Account>,
    marks: AtomicUsize,
}

async fn live(test: &str) -> Live {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let written = std::fs::write(app.dir.join("settings.json"), r#"{"language":"en"}"#);
    assert!(written.is_ok(), "{written:?}");
    app.sync_rooms(json!({
        ROOM: room_with(Vec::new()),
        OTHER: room_with(Vec::new()),
        MARKS: room_with(Vec::new()),
    }))
    .await;
    Live {
        app,
        _account: account,
        marks: AtomicUsize::new(0),
    }
}

fn at(mut event: Value, timestamp: u64) -> Value {
    event["origin_server_ts"] = json!(timestamp);
    event
}

fn mention(id: &str, body: &str) -> Value {
    let mut event = message(id, BOB, body);
    event["content"]["m.mentions"] = json!({ "user_ids": [ALICE] });
    event
}

/// The server's default rules with `rule` in front of those of its `kind`.
fn push_rules(kind: &str, rule: Value) -> Value {
    let defaults = ruma::push::Ruleset::server_default(&owned_user(ALICE));
    let mut ruleset = serde_json::to_value(defaults).unwrap_or_default();
    match ruleset[kind].as_array_mut() {
        Some(rules) => rules.insert(0, rule),
        None => ruleset[kind] = json!([rule]),
    }
    json!({ "account_data": { "global": [{
        "type": "m.push_rules",
        "content": { "global": ruleset },
    }] } })
}

/// The rule Element and Meteor write for a muted room.
fn muted(room: &str) -> Value {
    let rule = json!({
        "rule_id": room, "default": false, "enabled": true, "actions": [],
        "conditions": [{ "kind": "event_match", "key": "room_id", "pattern": room }],
    });
    push_rules("override", rule)
}

/// The rule of a room that notifies for mentions only.
fn mentions_only(room: &str) -> Value {
    let rule = json!({ "rule_id": room, "default": false, "enabled": true, "actions": [] });
    push_rules("room", rule)
}

impl Live {
    fn settings(&self, settings: Value) {
        let written = std::fs::write(self.app.dir.join("settings.json"), settings.to_string());
        assert!(written.is_ok(), "{written:?}");
    }

    /// One response with `timeline` for the room.
    async fn receive(&self, timeline: Vec<Value>) {
        self.receive_in(ROOM, timeline).await;
    }

    async fn receive_in(&self, room: &str, timeline: Vec<Value>) {
        self.app
            .sync_rooms(json!({ room: { "timeline": timeline } }))
            .await;
    }

    /// Everything told of so far, once all that arrived was looked at: what
    /// arrives is looked at in the order it came in, so a message that came
    /// last and was told of has everything else behind it.
    async fn told(&self) -> Vec<Value> {
        let mark = format!("$mark{}", self.marks.fetch_add(1, Ordering::SeqCst));
        self.receive_in(MARKS, vec![message(&mark, CAROL, "mark")])
            .await;
        let is_mark = |news: &Value| news["notification"]["roomId"] == MARKS;
        self.app
            .heard
            .until(|heard| {
                heard.iter().any(|heard| {
                    heard.name == "notification" && heard.data["notification"]["eventId"] == mark
                })
            })
            .await;
        let news = self.app.heard.named("notification");
        news.into_iter().filter(|news| !is_mark(news)).collect()
    }

    /// The events told of so far, with what to do about each.
    async fn told_briefly(&self) -> Vec<(String, String)> {
        let brief = |news: &Value| {
            let field = |value: &Value| value.as_str().unwrap_or_default().to_owned();
            (
                field(&news["action"]),
                field(&news["notification"]["eventId"]),
            )
        };
        self.told().await.iter().map(brief).collect()
    }
}

fn tell(event_id: &str) -> (String, String) {
    ("tell".to_owned(), event_id.to_owned())
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_message_is_told_of_with_all_that_shows_of_it() {
    let live = live("live-message").await;

    live.receive(vec![message("$one", BOB, "hello")]).await;

    let told = live.told().await;
    assert_eq!(told.len(), 1, "{told:?}");
    let (action, notification) = (&told[0]["action"], &told[0]["notification"]);
    assert_eq!(action, "tell");
    assert_eq!(notification["status"], "event");
    assert_eq!(notification["roomId"], ROOM);
    assert_eq!(notification["eventId"], "$one");
    assert_eq!(notification["senderId"], BOB);
    assert_eq!(notification["senderName"], "Bob");
    assert_eq!(notification["timestampMillis"], 10);
    assert_eq!(notification["title"], "The room");
    assert_eq!(notification["body"], "Bob: hello");
    assert_eq!(notification["text"], "hello");
    assert_eq!(notification["isMention"], false);
    assert_eq!(notification["isUnreadable"], false);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_history_a_room_comes_with_is_no_news() {
    let live = live("live-history").await;
    let mut room = room_with(Vec::new());
    room["timeline"] = json!([message("$old", BOB, "from before")]);

    live.app
        .sync_rooms(json!({ "!joined:localhost": room }))
        .await;

    assert_eq!(live.told_briefly().await, []);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_newer_message_in_an_unread_room_is_told_of_again() {
    let live = live("live-again").await;

    live.receive(vec![message("$one", BOB, "one")]).await;
    live.receive(vec![at(message("$two", BOB, "two"), 20)])
        .await;

    assert_eq!(live.told_briefly().await, [tell("$one"), tell("$two")]);
}

/// What a sync that catches up brings: all that piled up in a room comes in
/// one response.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn of_the_messages_one_response_brings_only_the_newest_is_told_of() {
    let live = live("live-catching-up").await;

    live.receive(vec![
        message("$one", BOB, "one"),
        at(mention("$two", "Alice: two"), 20),
        at(message("$three", BOB, "three"), 30),
    ])
    .await;
    live.receive_in(OTHER, vec![message("$elsewhere", BOB, "elsewhere")])
        .await;

    assert_eq!(
        live.told_briefly().await,
        [tell("$three"), tell("$elsewhere")]
    );
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn nothing_that_came_before_a_message_of_the_users_own_is_told_of() {
    let live = live("live-own").await;

    live.receive(vec![
        message("$one", BOB, "one"),
        at(message("$mine", ALICE, "from my phone"), 20),
    ])
    .await;

    assert_eq!(live.told_briefly().await, []);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_message_that_comes_with_the_receipt_for_it_is_no_news() {
    let live = live("live-read").await;
    let read = json!({ "receipts": { "rooms": { ROOM: {
        "type": "m.receipt",
        "content": { "$one": { "m.read": { ALICE: { "ts": 1 } } } },
    } } } });

    live.app
        .sync_response(
            json!({ ROOM: { "timeline": [message("$one", BOB, "read elsewhere")] } }),
            read,
        )
        .await;

    assert_eq!(live.told_briefly().await, []);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_room_set_to_mentions_only_tells_of_a_mention_but_of_no_plain_message() {
    let live = live("live-room-mentions-only").await;
    live.app.sync_response(json!({}), mentions_only(ROOM)).await;

    live.receive(vec![message("$plain", BOB, "plain")]).await;
    live.receive(vec![at(mention("$mention", "Alice: look"), 20)])
        .await;
    live.receive(vec![at(message("$later", BOB, "later"), 30)])
        .await;

    let told = live.told().await;
    assert_eq!(told.len(), 1, "{told:?}");
    assert_eq!(told[0]["notification"]["eventId"], "$mention");
    assert_eq!(told[0]["notification"]["isMention"], true);
    assert_eq!(told[0]["notification"]["body"], "@ Bob: Alice: look");
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_muted_room_tells_of_nothing_and_leaves_other_rooms_telling() {
    let live = live("live-muted").await;
    live.app.sync_response(json!({}), muted(ROOM)).await;

    live.receive(vec![message("$plain", BOB, "plain")]).await;
    live.receive(vec![at(mention("$mention", "Alice: look"), 20)])
        .await;
    live.receive_in(OTHER, vec![message("$elsewhere", BOB, "elsewhere")])
        .await;

    assert_eq!(live.told_briefly().await, [tell("$elsewhere")]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn with_notifications_off_nothing_is_told_of() {
    let live = live("live-off").await;
    live.settings(json!({ "notificationsEnabled": false }));
    let looked = pause::arm_of(LOOKED, ROOM.to_owned());

    live.receive(vec![mention("$mention", "Alice: look")]).await;
    looked.until_arrived().await;
    looked.release();
    live.settings(json!({ "language": "en" }));

    assert_eq!(live.told_briefly().await, []);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn mentions_only_on_the_device_narrows_a_room_set_to_all_messages() {
    let live = live("live-device-mentions-only").await;
    live.settings(json!({ "notifyMentionsOnly": true, "language": "en" }));

    for event in [
        message("$plain", BOB, "plain"),
        at(mention("$mention", "Alice: look"), 20),
    ] {
        let looked = pause::arm_of(LOOKED, ROOM.to_owned());
        live.receive(vec![event]).await;
        looked.until_arrived().await;
        looked.release();
    }
    live.settings(json!({ "language": "en" }));

    assert_eq!(live.told_briefly().await, [tell("$mention")]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_plain_message_after_an_unread_mention_is_no_mention() {
    let live = live("live-after-mention").await;

    live.receive(vec![mention("$mention", "Alice: look")]).await;
    live.receive(vec![at(message("$plain", BOB, "plain"), 20)])
        .await;

    let told = live.told().await;
    let mentions: Vec<_> = told
        .iter()
        .map(|news| news["notification"]["isMention"].clone())
        .collect();
    assert_eq!(mentions, [json!(true), json!(false)]);
    assert_eq!(told[1]["notification"]["body"], "Bob: plain");
}

fn reaction(id: &str, to: &str) -> Value {
    json!({
        "type": "m.reaction",
        "sender": BOB,
        "event_id": id,
        "origin_server_ts": 30,
        "content": { "m.relates_to": { "rel_type": "m.annotation", "event_id": to, "key": "👍" } },
    })
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_reaction_is_no_news_and_keeps_no_message_that_came_with_it_back() {
    let live = live("live-reaction").await;
    live.receive(vec![message("$mine", ALICE, "mine")]).await;

    live.receive(vec![reaction("$reaction", "$mine")]).await;
    assert_eq!(live.told_briefly().await, []);

    live.receive(vec![
        at(message("$one", BOB, "one"), 40),
        at(reaction("$again", "$mine"), 50),
    ])
    .await;
    assert_eq!(live.told_briefly().await, [tell("$one")]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn an_edit_is_no_news() {
    let live = live("live-edit").await;
    live.receive(vec![message("$one", BOB, "one")]).await;
    let mut edit = at(message("$edit", BOB, "* won"), 20);
    edit["content"]["m.new_content"] = json!({ "msgtype": "m.text", "body": "won" });
    edit["content"]["m.relates_to"] = json!({ "rel_type": "m.replace", "event_id": "$one" });

    live.receive(vec![edit]).await;

    assert_eq!(live.told_briefly().await, [tell("$one")]);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_reply_in_a_thread_is_no_news() {
    let live = live("live-thread").await;
    live.receive(vec![message("$root", ALICE, "root")]).await;
    let mut reply = at(message("$reply", BOB, "in the thread"), 20);
    reply["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": "$root" });

    live.receive(vec![reply]).await;

    assert_eq!(live.told_briefly().await, []);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_message_of_an_ignored_user_is_no_news() {
    let live = live("live-ignored").await;
    let ignored = json!({ "account_data": { "global": [{
        "type": "m.ignored_user_list",
        "content": { "ignored_users": { BOB: {} } },
    }] } });
    live.app.sync_response(json!({}), ignored).await;

    live.receive(vec![message("$one", BOB, "psst")]).await;

    assert_eq!(live.told_briefly().await, []);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_message_type_the_settings_hide_is_no_news() {
    let live = live("live-hidden").await;
    live.app.manager.settings().set_hide_unknown_events(true);
    let mut strange = message("$strange", BOB, "strange");
    strange["content"]["msgtype"] = json!("org.example.strange");

    live.receive(vec![strange]).await;

    assert_eq!(live.told_briefly().await, []);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn what_was_told_of_is_taken_back_once_it_is_redacted() {
    let live = live("live-redacted").await;
    live.receive(vec![message("$one", BOB, "oops")]).await;
    assert_eq!(live.told_briefly().await, [tell("$one")]);

    live.receive(vec![json!({
        "type": "m.room.redaction",
        "sender": BOB,
        "event_id": "$redaction",
        "origin_server_ts": 20,
        "redacts": "$one",
        "content": { "redacts": "$one" },
    })])
    .await;

    let told = live.told().await;
    assert_eq!(told.len(), 2, "{told:?}");
    assert_eq!(told[1]["action"], "withdraw");
    assert_eq!(told[1]["notification"]["eventId"], "$one");
    assert_eq!(told[1]["notification"]["timestampMillis"], 10);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_words_are_in_the_language_of_the_settings() {
    let live = live("live-chinese").await;
    live.settings(json!({ "language": "zh_Hans" }));

    live.receive(vec![message("$one", BOB, "hello")]).await;

    let told = live.told().await;
    assert_eq!(told[0]["notification"]["body"], "Bob：hello");
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_direct_chat_names_no_sender_in_front() {
    let live = live("live-direct").await;
    let direct = json!({ "account_data": { "global": [{
        "type": "m.direct",
        "content": { BOB: [ROOM] },
    }] } });
    live.app.sync_response(json!({}), direct).await;

    live.receive(vec![message("$one", BOB, "hello")]).await;

    let told = live.told().await;
    assert_eq!(told[0]["notification"]["isDirect"], true);
    assert_eq!(told[0]["notification"]["body"], "hello");
}

mod calls {
    use super::super::calls::{bobs_membership, bobs_ring, now};
    use super::*;

    fn ring(id: &str) -> Value {
        let mut ring = bobs_ring(now());
        ring["event_id"] = json!(id);
        ring
    }

    /// The room list shows a call by its notification, and so does what sync
    /// tells of it: whether it rings is for the alerts of the call, which the
    /// app has where the platform does.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_call_is_told_of_as_the_room_list_shows_it_with_how_it_rings() {
        let live = live("live-call-rings").await;
        live.app
            .sync_rooms(json!({ ROOM: { "required_state": [bobs_membership()] } }))
            .await;

        live.receive(vec![ring("$ring")]).await;

        let told = live.told().await;
        assert_eq!(told.len(), 1, "{told:?}");
        let notification = &told[0]["notification"];
        assert_eq!(notification["status"], "event");
        assert_eq!(notification["preview"]["type"], "call");
        assert_eq!(notification["text"], "Voice call");
        assert_eq!(
            notification["ringing"]["kind"],
            json!(IncomingCallKindData::Ring)
        );
    }

    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_call_that_does_not_ring_is_told_of_as_a_message() {
        let live = live("live-call-silent").await;

        live.receive(vec![ring("$ring")]).await;

        let told = live.told().await;
        assert_eq!(told.len(), 1, "{told:?}");
        assert_eq!(told[0]["notification"]["preview"]["type"], "call");
        assert_eq!(told[0]["notification"]["ringing"], Value::Null);
    }

    /// Its caller's membership may come only after the call was told of.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_call_that_starts_to_ring_after_it_was_told_of_says_so() {
        let live = live("live-call-rings-later").await;
        live.receive(vec![ring("$ring")]).await;
        assert_eq!(live.told_briefly().await, [tell("$ring")]);

        live.app
            .sync_rooms(json!({ ROOM: { "required_state": [bobs_membership()] } }))
            .await;
        live.app
            .heard
            .until(|heard| {
                heard
                    .iter()
                    .any(|heard| heard.name == "notification" && heard.data["action"] == "replace")
            })
            .await;

        let told = live.told().await;
        assert_eq!(told.len(), 2, "{told:?}");
        assert_eq!(told[1]["notification"]["eventId"], "$ring");
        assert_eq!(told[1]["notification"]["ringing"]["kind"], "ring");
    }
}

mod encrypted {
    use super::*;
    use ruma::events::Mentions;

    /// Bob's device, whose key for the room is on its way to Alice but held
    /// up at the server.
    async fn sender_whose_key_is_held_up(live: &Live) -> Sender {
        if let Some(session) = live._account.session() {
            session.sync.encryption_set_up_tried().await;
        }
        let device = TestDevice::new(&live.app.server, BOB, "BOB").await;
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
        let sender = Sender { device };
        live.app.server.state().to_device_limit = Some(0);
        sender.share_key().await;
        sender
    }

    async fn until_told_to(live: &Live, action: &str) {
        live.app
            .heard
            .until(|heard| {
                heard
                    .iter()
                    .any(|heard| heard.name == "notification" && heard.data["action"] == action)
            })
            .await;
    }

    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_message_without_its_key_is_told_of_as_unreadable_and_reads_once_the_key_comes() {
        let live = live("live-late-key").await;
        let sender = sender_whose_key_is_held_up(&live).await;

        live.receive(vec![sender.encrypted("secret").await]).await;
        // Told of once the wait for the key is over, which is not when the
        // response was taken in.
        until_told_to(&live, "tell").await;

        let told = live.told().await;
        assert_eq!(told.len(), 1, "{told:?}");
        assert_eq!(told[0]["action"], "tell");
        assert_eq!(
            told[0]["notification"]["preview"]["type"],
            "unableToDecrypt"
        );
        assert_eq!(told[0]["notification"]["isUnreadable"], true);
        assert_eq!(told[0]["notification"]["awaitingKey"], false);

        live.app.server.state().to_device_limit = None;
        until_told_to(&live, "replace").await;

        let told = live.told().await;
        assert_eq!(told.len(), 2, "{told:?}");
        assert_eq!(told[1]["notification"]["eventId"], EVENT);
        assert_eq!(told[1]["notification"]["body"], "Bob: secret");
        assert_eq!(told[1]["notification"]["isUnreadable"], false);

        // It reads well once, however often it is said to be readable.
        if let (Some(session), Ok(event)) =
            (live._account.session(), ruma::OwnedEventId::try_from(EVENT))
        {
            session
                .security
                .note_events_decrypted(&room_id(), vec![event]);
        }
        assert_eq!(live.told().await.len(), 2);
    }

    /// Before its key an event can't tell whether it mentions the user.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_mention_held_back_for_mentions_only_is_told_of_once_its_key_shows_it() {
        let live = live("live-late-mention").await;
        live.settings(json!({ "notifyMentionsOnly": true, "language": "en" }));
        let sender = sender_whose_key_is_held_up(&live).await;
        let content = RoomMessageEventContent::text_plain("Alice: look")
            .add_mentions(Mentions::with_user_ids([owned_user(ALICE)]));
        let looked = pause::arm_of(LOOKED, ROOM.to_owned());

        live.receive(vec![sender.encrypted_message(content).await])
            .await;
        looked.until_arrived().await;
        looked.release();
        assert_eq!(live.app.heard.named("notification").len(), 0);

        live.app.server.state().to_device_limit = None;
        until_told_to(&live, "tell").await;

        let told = live.app.heard.named("notification");
        assert_eq!(told.len(), 1, "{told:?}");
        assert_eq!(told[0]["notification"]["isMention"], true);
        assert_eq!(told[0]["notification"]["body"], "@ Bob: Alice: look");
    }

    /// The event turns out to be one that shows nothing: what told of it
    /// before its key goes, while one that still can't be read stays.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn what_was_told_of_before_its_key_is_taken_back_once_it_shows_nothing() {
        let live = live("live-late-nothing").await;
        let sender = sender_whose_key_is_held_up(&live).await;
        let request = KeyVerificationRequestEventContent::new(
            "Bob wants to verify, which your client can't do.".to_owned(),
            vec![VerificationMethod::SasV1],
            owned_device_id!("BOB"),
            owned_user(ALICE),
        );
        let content = RoomMessageEventContent::new(MessageType::VerificationRequest(request));

        live.receive(vec![sender.encrypted_message(content).await])
            .await;
        until_told_to(&live, "tell").await;
        assert_eq!(live.told_briefly().await, [tell(EVENT)]);

        live.app.server.state().to_device_limit = None;
        until_told_to(&live, "withdraw").await;

        let told = live.told().await;
        assert_eq!(told.len(), 2, "{told:?}");
        assert_eq!(told[1]["notification"]["eventId"], EVENT);
    }
}

/// What a review of the first telling found it to get wrong.
mod reviewed {
    use super::*;
    use ruma::events::Mentions;

    async fn sender_whose_key_is_held_up(live: &Live) -> Sender {
        if let Some(session) = live._account.session() {
            session.sync.encryption_set_up_tried().await;
        }
        let device = TestDevice::new(&live.app.server, BOB, "BOB").await;
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
        let sender = Sender { device };
        live.app.server.state().to_device_limit = Some(0);
        sender.share_key().await;
        sender
    }

    fn named(mut event: Value, id: &str, timestamp: u64) -> Value {
        event["event_id"] = json!(id);
        event["origin_server_ts"] = json!(timestamp);
        event
    }

    /// The key reaches the session and what it opens is stored.
    async fn key_arrives(live: &Live, opens: &str) {
        let Some(session) = live._account.session() else {
            panic!("no session");
        };
        let mut decrypted = session.security.events_decrypted();
        live.app.server.state().to_device_limit = None;
        loop {
            match decrypted.recv().await {
                Ok(news) if news.event_ids.iter().any(|id| id == opens) => return,
                Ok(_) => {}
                Err(error) => panic!("{error}"),
            }
        }
    }

    fn redaction(id: &str, of: &str, timestamp: u64) -> Value {
        json!({
            "type": "m.room.redaction",
            "sender": BOB,
            "event_id": id,
            "origin_server_ts": timestamp,
            "redacts": of,
            "content": { "redacts": of },
        })
    }

    /// The rules of such a room don't notify for what can't be read, so the
    /// room is read all the while the mention waits for its key.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_mention_in_a_room_set_to_mentions_only_is_told_of_once_its_key_comes() {
        let live = live("live-room-mention-late-key").await;
        live.app.sync_response(json!({}), mentions_only(ROOM)).await;
        let sender = sender_whose_key_is_held_up(&live).await;
        let content = RoomMessageEventContent::text_plain("Alice: look")
            .add_mentions(Mentions::with_user_ids([owned_user(ALICE)]));
        let settled = pause::arm_of(SETTLED, ROOM.to_owned());

        live.receive(vec![sender.encrypted_message(content).await])
            .await;
        settled.until_arrived().await;
        settled.release();
        assert_eq!(live.told_briefly().await, []);

        key_arrives(&live, EVENT).await;

        let told = live.told().await;
        assert_eq!(told.len(), 1, "{told:?}");
        assert_eq!(told[0]["action"], "tell");
        assert_eq!(told[0]["notification"]["eventId"], EVENT);
        assert_eq!(told[0]["notification"]["isMention"], true);
        assert_eq!(told[0]["notification"]["body"], "@ Bob: Alice: look");
    }

    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_message_that_waits_for_its_key_is_not_told_of_after_a_newer_one_of_its_response() {
        let live = live("live-older-late-key").await;
        let sender = sender_whose_key_is_held_up(&live).await;

        live.receive(vec![
            sender.encrypted("older").await,
            at(message("$newer", BOB, "newer"), 20),
        ])
        .await;
        key_arrives(&live, EVENT).await;

        assert_eq!(live.told_briefly().await, [tell("$newer")]);
    }

    /// The room's newest message decides, as it did when the room list's row
    /// was what told of it: what came before it in the response waits with it.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_message_is_not_told_of_while_a_newer_one_of_its_response_waits_for_its_key() {
        let live = live("live-newer-late-key").await;
        let sender = sender_whose_key_is_held_up(&live).await;
        let looked = pause::arm_of(LOOKED, ROOM.to_owned());

        live.receive(vec![
            message("$older", BOB, "older"),
            named(sender.encrypted("newer").await, EVENT, 20),
        ])
        .await;
        looked.until_arrived().await;
        assert_eq!(live.app.heard.named("notification").len(), 0);
        looked.release();
        let told_of_any = |heard: &[crate::runtime::testing::Heard]| {
            heard.iter().any(|heard| heard.name == "notification")
        };
        live.app.heard.until(told_of_any).await;

        let told = live.told().await;
        assert_eq!(told.len(), 1, "{told:?}");
        assert_eq!(told[0]["notification"]["eventId"], EVENT);
        assert_eq!(told[0]["notification"]["isUnreadable"], true);
    }

    /// A message of the user's own ends what is unread, whichever of the
    /// events before it could be read when it came.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_message_that_waits_for_its_key_is_read_by_a_message_of_the_users_own_after_it() {
        let live = live("live-late-key-before-own").await;
        let sender = sender_whose_key_is_held_up(&live).await;

        live.receive(vec![
            sender.encrypted("older").await,
            at(message("$mine", ALICE, "from my phone"), 20),
        ])
        .await;
        key_arrives(&live, EVENT).await;

        assert_eq!(live.told_briefly().await, []);
    }

    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_mention_read_elsewhere_is_not_told_of_for_a_plain_message_after_it() {
        let live = live("live-read-mention").await;
        live.settings(json!({ "notifyMentionsOnly": true, "language": "en" }));
        let read = json!({ "receipts": { "rooms": { ROOM: {
            "type": "m.receipt",
            "content": { "$mention": { "m.read": { ALICE: { "ts": 1 } } } },
        } } } });
        let looked = pause::arm_of(LOOKED, ROOM.to_owned());

        live.app
            .sync_response(
                json!({ ROOM: { "timeline": [
                    mention("$mention", "Alice: look"),
                    at(message("$plain", BOB, "plain"), 20),
                ] } }),
                read,
            )
            .await;
        looked.until_arrived().await;
        looked.release();
        live.settings(json!({ "language": "en" }));

        assert_eq!(live.told_briefly().await, []);
    }

    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_reply_of_the_users_own_in_a_thread_reads_nothing_of_the_room() {
        let live = live("live-own-thread-reply").await;
        live.receive(vec![message("$root", ALICE, "root")]).await;
        let mut reply = at(message("$reply", ALICE, "from my phone, in the thread"), 30);
        reply["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": "$root" });

        live.receive(vec![at(message("$one", BOB, "one"), 20), reply])
            .await;

        assert_eq!(live.told_briefly().await, [tell("$one")]);
    }

    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_room_the_user_followed_to_its_new_version_tells_of_nothing() {
        let live = live("live-outdated").await;
        let tombstone = json!({ "body": "moved", "replacement_room": OTHER });
        live.app
            .sync_rooms(json!({ ROOM: { "required_state": [
                state_event("m.room.tombstone", "", tombstone),
            ] } }))
            .await;

        live.receive(vec![message("$late", BOB, "anyone still here?")])
            .await;
        live.receive_in(OTHER, vec![message("$elsewhere", BOB, "over here")])
            .await;

        assert_eq!(live.told_briefly().await, [tell("$elsewhere")]);
    }

    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_redacted_message_is_taken_back_though_a_newer_one_was_told_of() {
        let live = live("live-redacted-earlier").await;
        live.receive(vec![message("$one", BOB, "oops")]).await;
        live.receive(vec![at(message("$two", BOB, "fine"), 20)])
            .await;

        live.receive(vec![redaction("$redaction", "$one", 30)])
            .await;

        let told = live.told().await;
        assert_eq!(told.len(), 3, "{told:?}");
        assert_eq!(told[2]["action"], "withdraw");
        let withdrawn = &told[2]["notification"];
        assert_eq!(withdrawn["eventId"], "$one");
        assert_eq!(withdrawn["roomId"], ROOM);
        assert_eq!(withdrawn["senderId"], BOB);
        assert_eq!(withdrawn["timestampMillis"], 10);
    }

    /// The system may hold a notification this process never told of: one of
    /// a push, or of the app as it ran before.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn a_redacted_message_is_taken_back_whoever_told_of_it() {
        let live = live("live-redacted-untold").await;
        live.receive(vec![
            message("$one", BOB, "oops"),
            at(message("$two", BOB, "fine"), 20),
        ])
        .await;
        assert_eq!(live.told_briefly().await, [tell("$two")]);

        live.receive(vec![redaction("$redaction", "$one", 30)])
            .await;

        let told = live.told_briefly().await;
        assert_eq!(
            told,
            [tell("$two"), ("withdraw".to_owned(), "$one".to_owned())]
        );
    }

    /// The app goes by the switches it has in memory, also where it could
    /// not write them to its file.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn the_switches_the_app_told_hold_whatever_its_file_says() {
        let live = live("live-told-switches").await;
        let switches = |enabled, mentions_only| {
            let told = NotificationSwitches {
                enabled,
                mentions_only,
            };
            live.app.manager.settings().set_notification_switches(told);
        };

        live.settings(json!({ "notificationsEnabled": false, "language": "en" }));
        switches(true, false);
        live.receive(vec![message("$on", BOB, "on")]).await;
        assert_eq!(live.told_briefly().await, [tell("$on")]);

        live.settings(json!({ "language": "en" }));
        switches(false, false);
        let looked = pause::arm_of(LOOKED, ROOM.to_owned());
        live.receive(vec![at(mention("$off", "Alice: off"), 20)])
            .await;
        looked.until_arrived().await;
        looked.release();

        switches(true, true);
        live.receive(vec![at(message("$plain", BOB, "plain"), 30)])
            .await;
        live.receive(vec![at(mention("$mention", "Alice: look"), 40)])
            .await;
        let looked = pause::arm_of(LOOKED, OTHER.to_owned());
        live.receive_in(OTHER, vec![message("$elsewhere", BOB, "elsewhere")])
            .await;
        looked.until_arrived().await;
        looked.release();
        switches(true, false);
        assert_eq!(live.told_briefly().await, [tell("$on"), tell("$mention")]);
    }

    /// A switch flipped after an event was looked at brings nothing up of it.
    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn what_was_held_back_for_a_switch_stays_back_once_the_switch_is_flipped() {
        let live = live("live-switch-flipped").await;
        let switches = |enabled| {
            let told = NotificationSwitches {
                enabled,
                mentions_only: false,
            };
            live.app.manager.settings().set_notification_switches(told);
        };
        switches(false);
        let looked = pause::arm_of(LOOKED, ROOM.to_owned());
        live.receive(vec![message("$quiet", BOB, "quiet")]).await;
        looked.until_arrived().await;
        looked.release();

        switches(true);
        live.receive(vec![reaction("$reaction", "$quiet")]).await;

        assert_eq!(live.told_briefly().await, []);
    }

    #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
    async fn someone_the_room_has_no_name_of_goes_by_what_the_room_list_calls_them() {
        let live = live("live-no-profile").await;

        live.receive(vec![message("$one", "@ada:example.org", "hello")])
            .await;

        let told = live.told().await;
        assert_eq!(told.len(), 1, "{told:?}");
        assert_eq!(told[0]["notification"]["senderId"], "@ada:example.org");
        assert_eq!(told[0]["notification"]["senderName"], "ada");
        assert_eq!(told[0]["notification"]["body"], "ada: hello");
    }

    mod standing {
        use super::*;

        async fn standing_of(live: &Live, event_id: &str) -> PushNotificationData {
            let Some(session) = live._account.session() else {
                panic!("no session");
            };
            let Ok(event_id) = ruma::OwnedEventId::try_from(event_id) else {
                panic!("{event_id}");
            };
            crate::notify::standing(&live._account, &session, &room_id(), &event_id).await
        }

        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn an_unread_event_stands_as_it_was_told_of() {
            let live = live("live-stands").await;
            live.receive(vec![mention("$one", "Alice: look")]).await;
            let told = live.told().await;

            let standing = standing_of(&live, "$one").await;

            assert_status(&standing, PushNotificationStatus::Event);
            let standing = serde_json::to_value(&standing).unwrap_or_default();
            assert_eq!(standing, told[0]["notification"]);
        }

        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn an_event_read_since_it_was_told_of_stands_no_more() {
            let live = live("live-stands-read").await;
            live.receive(vec![message("$one", BOB, "one")]).await;
            assert_eq!(live.told_briefly().await, [tell("$one")]);
            let read = json!({ "receipts": { "rooms": { ROOM: {
                "type": "m.receipt",
                "content": { "$one": { "m.read": { ALICE: { "ts": 1 } } } },
            } } } });

            live.app.sync_response(json!({}), read).await;

            let standing = standing_of(&live, "$one").await;
            assert_status(&standing, PushNotificationStatus::FilteredOut);
            assert_eq!(standing.body, None);
        }

        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn an_older_event_stands_no_more_once_the_user_wrote_after_it() {
            let live = live("live-stands-answered").await;
            live.receive(vec![message("$one", BOB, "one")]).await;

            live.receive(vec![at(message("$mine", ALICE, "from my phone"), 20)])
                .await;

            assert_eq!(live.told_briefly().await, [tell("$one")]);
            let standing = standing_of(&live, "$one").await;
            assert_status(&standing, PushNotificationStatus::FilteredOut);
        }

        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn nothing_stands_with_the_switch_off_or_narrowed_to_mentions() {
            let live = live("live-stands-switched").await;
            let switches = |enabled, mentions_only| {
                let told = NotificationSwitches {
                    enabled,
                    mentions_only,
                };
                live.app.manager.settings().set_notification_switches(told);
            };
            live.receive(vec![message("$one", BOB, "one")]).await;
            assert_eq!(live.told_briefly().await, [tell("$one")]);

            switches(true, true);
            let narrowed = standing_of(&live, "$one").await;
            switches(false, false);
            let off = standing_of(&live, "$one").await;
            switches(true, false);
            let on = standing_of(&live, "$one").await;

            assert_status(&narrowed, PushNotificationStatus::FilteredOut);
            assert_status(&off, PushNotificationStatus::FilteredOut);
            assert_status(&on, PushNotificationStatus::Event);
        }

        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn nothing_stands_in_a_room_that_was_muted_or_left() {
            let live = live("live-stands-muted").await;
            live.receive(vec![message("$one", BOB, "one")]).await;
            live.receive_in(OTHER, vec![message("$other", BOB, "other")])
                .await;
            assert_eq!(live.told_briefly().await, [tell("$one"), tell("$other")]);

            live.app.sync_response(json!({}), muted(ROOM)).await;
            let muted = standing_of(&live, "$one").await;
            let left = member(ALICE, "leave", None);
            live.app
                .sync_rooms(json!({ ROOM: { "required_state": [left] } }))
                .await;
            let gone = standing_of(&live, "$one").await;

            assert_status(&muted, PushNotificationStatus::FilteredOut);
            assert_status(&gone, PushNotificationStatus::NotFound);
        }

        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn a_redacted_event_stands_no_more() {
            let live = live("live-stands-redacted").await;
            live.receive(vec![message("$one", BOB, "oops")]).await;
            live.receive(vec![redaction("$redaction", "$one", 20)])
                .await;
            assert_eq!(live.told_briefly().await.len(), 2);

            let standing = standing_of(&live, "$one").await;

            assert_status(&standing, PushNotificationStatus::FilteredOut);
        }
    }

    /// What the room list's rows had rules of their own for, when a row
    /// changing was what told of a message.
    mod as_the_rows_told {
        use super::*;

        /// Where the wait for the keys of a response ends.
        const KEYS_WAITED: &str = "timelines.keys.waited";

        /// The order the events came in decides, not when they say they
        /// were sent: a server may deliver a message late.
        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn a_message_timed_before_what_came_earlier_is_told_of_when_it_comes() {
            let live = live("live-delayed").await;
            live.receive(vec![at(message("$mine", ALICE, "mine"), 40)])
                .await;
            live.receive(vec![at(message("$one", BOB, "one"), 50)])
                .await;
            live.receive(vec![at(reaction("$reaction", "$mine"), 90)])
                .await;

            live.receive(vec![at(message("$delayed", BOB, "delayed"), 45)])
                .await;

            assert_eq!(live.told_briefly().await, [tell("$one"), tell("$delayed")]);
        }

        /// Counts that rise with no message behind them tell of nothing old.
        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn a_room_no_longer_muted_tells_of_nothing_that_came_while_it_was() {
            let live = live("live-unmuted").await;
            live.app.sync_response(json!({}), muted(ROOM)).await;
            live.receive(vec![mention("$quiet", "Alice: psst")]).await;
            assert_eq!(live.told_briefly().await, []);

            let defaults = ruma::push::Ruleset::server_default(&owned_user(ALICE));
            let unmuted = json!({ "account_data": { "global": [{
                "type": "m.push_rules",
                "content": { "global": defaults },
            }] } });
            live.app.sync_response(json!({}), unmuted).await;
            assert_eq!(live.told_briefly().await, []);

            live.receive(vec![at(message("$next", BOB, "next"), 20)])
                .await;
            assert_eq!(live.told_briefly().await, [tell("$next")]);
        }

        /// Servers repeat a room's latest events when a connection starts
        /// over.
        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn an_event_a_later_response_repeats_is_told_of_once() {
            let live = live("live-repeated").await;
            live.receive(vec![message("$one", BOB, "one")]).await;

            live.receive(vec![message("$one", BOB, "one")]).await;
            live.receive(vec![
                message("$one", BOB, "one"),
                at(message("$two", BOB, "two"), 20),
            ])
            .await;

            assert_eq!(live.told_briefly().await, [tell("$one"), tell("$two")]);
        }

        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn a_message_told_of_readable_is_left_alone_when_it_is_said_to_be_readable() {
            let live = live("live-readable-again").await;
            live.receive(vec![message("$one", BOB, "one")]).await;
            assert_eq!(live.told_briefly().await, [tell("$one")]);

            if let (Some(session), Ok(event)) = (
                live._account.session(),
                ruma::OwnedEventId::try_from("$one"),
            ) {
                session
                    .security
                    .note_events_decrypted(&room_id(), vec![event]);
            }

            assert_eq!(live.told_briefly().await, [tell("$one")]);
        }

        /// Showing unknown events makes one of them the room's latest
        /// message, which is nothing new.
        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn a_message_that_showing_unknown_events_reveals_is_not_told_of() {
            let live = live("live-revealed").await;
            live.app.manager.settings().set_hide_unknown_events(true);
            let mut strange = message("$strange", BOB, "strange");
            strange["content"]["msgtype"] = json!("org.example.strange");
            live.receive(vec![strange]).await;
            assert_eq!(live.told_briefly().await, []);

            live.app.manager.settings().set_hide_unknown_events(false);
            assert_eq!(live.told_briefly().await, []);

            live.receive(vec![at(message("$two", BOB, "two"), 20)])
                .await;
            assert_eq!(live.told_briefly().await, [tell("$two")]);
        }

        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn another_language_tells_of_nothing_again() {
            let live = live("live-language-switched").await;
            live.receive(vec![message("$one", BOB, "hello")]).await;
            assert_eq!(live.told_briefly().await, [tell("$one")]);

            live.settings(json!({ "language": "zh_Hans" }));
            crate::notify::set_system_locales("zh-Hans-CN");

            assert_eq!(live.told_briefly().await, [tell("$one")]);
        }

        /// The key usually comes with the next answer of the e2ee
        /// connection: the message is then told of as it reads, and was
        /// never told of as unreadable.
        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn a_message_whose_key_comes_while_it_is_waited_for_is_told_of_once_as_it_reads() {
            let live = live("live-key-in-time").await;
            let sender = sender_whose_key_is_held_up(&live).await;
            let waited = pause::arm(KEYS_WAITED);
            let looked = pause::arm_of(LOOKED, ROOM.to_owned());

            live.receive(vec![sender.encrypted("secret").await]).await;
            looked.until_arrived().await;
            looked.release();
            waited.until_arrived().await;
            assert_eq!(live.app.heard.named("notification").len(), 0);
            key_arrives(&live, EVENT).await;
            waited.release();

            let told = live.told().await;
            assert_eq!(told.len(), 1, "{told:?}");
            assert_eq!(told[0]["action"], "tell");
            assert_eq!(told[0]["notification"]["body"], "Bob: secret");
            assert_eq!(told[0]["notification"]["isUnreadable"], false);
        }

        /// A call rings with alerts of its own, which a notification that
        /// can only say "unable to decrypt" must not get ahead of.
        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn a_call_whose_key_comes_while_it_is_waited_for_is_told_of_once_as_ringing() {
            use super::super::super::calls::{bobs_membership, bobs_ring, now};
            let live = live("live-call-key-in-time").await;
            live.app
                .sync_rooms(json!({ ROOM: { "required_state": [bobs_membership()] } }))
                .await;
            let sender = sender_whose_key_is_held_up(&live).await;
            let ring = bobs_ring(now());
            let waited = pause::arm(KEYS_WAITED);
            let looked = pause::arm_of(LOOKED, ROOM.to_owned());

            live.receive(vec![sender.encrypted_as(&ring).await]).await;
            looked.until_arrived().await;
            looked.release();
            waited.until_arrived().await;
            assert_eq!(live.app.heard.named("notification").len(), 0);
            key_arrives(&live, EVENT).await;
            waited.release();

            let told = live.told().await;
            assert_eq!(told.len(), 1, "{told:?}");
            assert_eq!(told[0]["action"], "tell");
            assert_eq!(told[0]["notification"]["preview"]["type"], "call");
            assert_eq!(told[0]["notification"]["ringing"]["kind"], "ring");
            assert_eq!(told[0]["notification"]["isUnreadable"], false);
        }

        /// With notifications off nothing was shown that a key could make
        /// read well, nor is anything shown for the key.
        #[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
        async fn a_message_that_came_with_notifications_off_is_not_told_of_for_its_key() {
            let live = live("live-off-then-key").await;
            let switches = |enabled| {
                let told = NotificationSwitches {
                    enabled,
                    mentions_only: false,
                };
                live.app.manager.settings().set_notification_switches(told);
            };
            let sender = sender_whose_key_is_held_up(&live).await;
            switches(false);
            let settled = pause::arm_of(SETTLED, ROOM.to_owned());
            live.receive(vec![sender.encrypted("secret").await]).await;
            settled.until_arrived().await;
            settled.release();

            switches(true);
            key_arrives(&live, EVENT).await;

            assert_eq!(live.told_briefly().await, []);
        }
    }
}
