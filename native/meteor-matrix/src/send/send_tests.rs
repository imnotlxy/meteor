//! The queue at work in a running account, judged by what reaches the server
//! and what another device makes of it.

use super::events::known_event;
use super::{
    OutgoingMentions, OutgoingText, PollDraft, RoomMessages, SendFailure, SendOutcome, SendTarget,
    SendUpdate,
};
use crate::{
    crypto::{
        Round, pause,
        test_server::{ALICE, BOB, RoomEvent, TestDevice},
    },
    ops::{NewRoom, create_room, enable_room_encryption},
    runtime::{
        Session, reload_members,
        testing::{App, member, new_room, state_event},
    },
};
use matrix_sdk_crypto::{
    DecryptionSettings, MegolmError, TrustRequirement,
    types::events::room::encrypted::EncryptedEvent, types::requests::RoomMessageRequest,
};
use meteor_dto::{ErrorCode, ImagePackImageData, JoinRuleData, NewRoomAccessData};
use meteor_net::{
    SendOptions,
    testing::{HeldAnswers, Route},
};
use meteor_rules::spoilers::{MSC4193_SPOILER_KEY, MSC4193_SPOILER_REASON_KEY};
use meteor_store::RoomEncryption;
use ruma::{
    EventId, OwnedEventId, OwnedTransactionId, RoomId, TransactionId, event_id,
    events::{AnyMessageLikeEventContent, room::message::RoomMessageEventContent},
    owned_event_id, owned_room_id, room_id,
    serde::Raw,
};
use serde_json::{Value, json};
use std::sync::Arc;
use tokio::sync::broadcast::Receiver;

pub(super) const ROOM: &str = "!room:localhost";

pub(super) fn room() -> &'static RoomId {
    room_id!("!room:localhost")
}

pub(super) fn target() -> SendTarget {
    SendTarget::room(room().to_owned())
}

pub(super) fn text(body: &str) -> OutgoingText {
    OutgoingText {
        body: body.to_owned(),
        formatted_body: None,
        mentions: OutgoingMentions::default(),
        is_emote: false,
    }
}

pub(super) fn forbidden() -> Route {
    Route::with_status(
        "403 Forbidden",
        json!({ "errcode": "M_FORBIDDEN", "error": "no" }),
    )
}

/// Alice in the room, with Bob in it as far as the server's member list goes.
pub(super) struct Chat {
    pub(super) app: App,
    pub(super) session: Arc<Session>,
    pub(super) messages: RoomMessages,
}

impl Chat {
    pub(super) async fn signed_in(name: &str) -> Self {
        let app = App::start(name).await;
        let account = app.login("alice").await;
        let Some(session) = account.session() else {
            panic!("the account has no session");
        };
        let messages = RoomMessages::new(session.clone());
        Self {
            app,
            session,
            messages,
        }
    }

    pub(super) async fn in_room(name: &str, encrypted: bool) -> Self {
        let chat = Self::signed_in(name).await;
        chat.enter_room(encrypted).await;
        chat
    }

    async fn enter_room(&self, encrypted: bool) {
        self.server_members(vec![
            member(ALICE, "join", None),
            member(BOB, "join", Some("Bob")),
        ]);
        let synced = vec![member(ALICE, "join", None)];
        self.app
            .sync_rooms(json!({ ROOM: new_room(synced, encrypted) }))
            .await;
    }

    pub(super) fn server_members(&self, members: Vec<Value>) {
        let mut state = self.app.server.state();
        state.members.insert(ROOM.to_owned(), members);
    }

    /// What a sync brought along, for those who ask the server.
    pub(super) fn encrypted_on_the_server(&self) {
        let key = (
            ROOM.to_owned(),
            "m.room.encryption".to_owned(),
            String::new(),
        );
        let content = json!({ "algorithm": "m.megolm.v1.aes-sha2" });
        self.app.server.state().room_state.insert(key, content);
    }

    pub(super) async fn bob(&self) -> TestDevice {
        let bob = TestDevice::new(&self.app.server, BOB, "BOB").await;
        let sent = bob.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
        bob
    }

    pub(super) async fn send(&self, body: &str) -> SendOutcome {
        let sent = self
            .messages
            .send_text_and_wait(&target(), text(body), None)
            .await;
        match sent {
            Ok(outcome) => outcome,
            Err(error) => panic!("{error:?}"),
        }
    }

    pub(super) async fn sent(&self, body: &str) -> OwnedEventId {
        match self.send(body).await {
            SendOutcome::Sent(event_id) => event_id,
            other => panic!("{body} wasn't sent: {other:?}"),
        }
    }

    pub(super) fn events(&self) -> Vec<RoomEvent> {
        self.app.server.state().room_events.clone()
    }

    pub(super) fn event(&self, event_id: &OwnedEventId) -> RoomEvent {
        let events = self.events();
        let found = events.into_iter().find(|e| e.event_id == event_id.as_str());
        match found {
            Some(event) => event,
            None => panic!("the server has no {event_id}"),
        }
    }

    pub(super) fn session_of(&self, event_id: &OwnedEventId) -> String {
        let event = self.event(event_id);
        assert_eq!(event.event_type, "m.room.encrypted");
        let id = event.content["session_id"].as_str();
        id.unwrap_or_default().to_owned()
    }

    /// Syncs a change of the room's state, committed when this returns.
    pub(super) async fn sync_state(&self, events: Vec<Value>) {
        let update = json!({ "required_state": events, "timeline": [] });
        self.app.sync_rooms(json!({ ROOM: update })).await;
    }
}

/// What `reader` reads of `event`, with all that was sent to it taken in.
async fn decrypted_as(reader: &TestDevice, event: &RoomEvent) -> Result<Value, MegolmError> {
    match reader.e2ee_sync().await.round().await {
        Ok(Round::Applied(_)) => {}
        other => panic!("the round was not applied: {other:?}"),
    }
    let raw = match Raw::new(&event.as_synced()) {
        Ok(raw) => raw.cast_unchecked::<EncryptedEvent>(),
        Err(error) => panic!("{error}"),
    };
    let settings = DecryptionSettings {
        sender_device_trust_requirement: TrustRequirement::Untrusted,
    };
    let machine = reader.driver.machine();
    let decrypted = machine.decrypt_room_event(&raw, room(), &settings).await?;
    match decrypted.event.deserialize_as_unchecked() {
        Ok(event) => Ok(event),
        Err(error) => panic!("{error}"),
    }
}

pub(super) async fn decrypts(reader: &TestDevice, event: &RoomEvent) -> bool {
    decrypted_as(reader, event).await.is_ok()
}

pub(super) async fn read_as(reader: &TestDevice, event: &RoomEvent) -> Value {
    match decrypted_as(reader, event).await {
        Ok(event) => event,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_reaches_the_room_as_it_is() {
    let chat = Chat::in_room("send-clear", false).await;

    let event_id = chat.sent("hello").await;

    let event = chat.event(&event_id);
    assert_eq!(event.event_type, "m.room.message");
    assert_eq!(event.content["body"], "hello");
    assert_eq!(chat.events().len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_lost_on_the_way_changes_nothing_for_the_room() {
    let chat = Chat::in_room("send-lost-answer", false).await;
    chat.app.server.state().answers_lost = 1;

    let event_id = chat.sent("once").await;

    assert_eq!(chat.events().len(), 1);
    assert_eq!(chat.events()[0].event_id, event_id.as_str());
    assert_eq!(chat.app.server.requests.count("/send/m.room.message"), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_in_an_encrypted_room_only_its_members_can_read() {
    let chat = Chat::in_room("send-encrypted", true).await;
    let bob = chat.bob().await;

    let event_id = chat.sent("secret").await;

    let event = chat.event(&event_id);
    assert_eq!(event.event_type, "m.room.encrypted");
    assert!(!event.content.to_string().contains("secret"));
    let read = read_as(&bob, &event).await;
    assert_eq!(read["content"]["body"], "secret");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_members_are_loaded_before_the_key_goes_to_them() {
    let chat = Chat::in_room("send-members-first", true).await;
    let bob = chat.bob().await;

    let event_id = chat.sent("for bob too").await;

    assert_eq!(chat.app.server.requests.count("/members"), 1);
    let read = read_as(&bob, &chat.event(&event_id)).await;
    assert_eq!(read["content"]["body"], "for bob too");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_key_that_reached_only_some_is_given_up() {
    let chat = Chat::in_room("send-share-fails", true).await;
    let bob = chat.bob().await;
    let mut updates = chat.session.send.subscribe();
    chat.app
        .server
        .state()
        .failures
        .push(("/sendToDevice/", forbidden()));

    let txn_id = chat.messages.send_text(&target(), text("late"), None).await;
    let txn_id = match txn_id {
        Ok(txn_id) => txn_id,
        Err(error) => panic!("{error:?}"),
    };
    let outcome = chat.session.send.outcome(&mut updates, &txn_id).await;
    assert!(
        matches!(outcome, Ok(SendOutcome::Failed(SendFailure::Forbidden))),
        "{outcome:?}"
    );
    assert!(chat.events().is_empty());
    let machine = chat.session.crypto.machine();
    let kept = machine.store().get_outbound_group_session(room()).await;
    assert!(
        matches!(kept, Ok(None)) || kept.is_ok_and(|kept| kept.is_none_or(|k| k.invalidated()))
    );

    let retried = chat.messages.retry(&txn_id).await;
    assert!(retried.is_ok(), "{retried:?}");
    let outcome = chat.session.send.outcome(&mut updates, &txn_id).await;
    let Ok(SendOutcome::Sent(event_id)) = outcome else {
        panic!("{outcome:?}");
    };
    let read = read_as(&bob, &chat.event(&event_id)).await;
    assert_eq!(read["content"]["body"], "late");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_display_name_keeps_the_room_key() {
    let chat = Chat::in_room("send-rename", true).await;
    let _bob = chat.bob().await;
    let first = chat.sent("one").await;

    chat.sync_state(vec![member(BOB, "join", Some("Robert"))])
        .await;
    let second = chat.sent("two").await;

    assert_eq!(chat.session_of(&first), chat.session_of(&second));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_leaving_ends_the_room_key() {
    let chat = Chat::in_room("send-leave", true).await;
    let _bob = chat.bob().await;
    let first = chat.sent("one").await;

    chat.sync_state(vec![member(BOB, "leave", None)]).await;
    let second = chat.sent("two").await;

    assert_ne!(chat.session_of(&first), chat.session_of(&second));
}

/// Nothing tells of the keys of someone who uploaded them before sharing a
/// room, so joining has to be what gets them looked up.
#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_uploaded_before_the_invite_are_found() {
    let chat = Chat::signed_in("send-keys-first").await;
    let bob = chat.bob().await;
    let alone = vec![member(ALICE, "join", None)];
    chat.server_members(alone.clone());
    chat.app
        .sync_rooms(json!({ ROOM: new_room(alone, true) }))
        .await;
    chat.sent("before bob").await;

    chat.server_members(vec![
        member(ALICE, "join", None),
        member(BOB, "invite", None),
    ]);
    chat.sync_state(vec![member(BOB, "invite", None)]).await;
    let event_id = chat.sent("hello bob").await;

    let read = read_as(&bob, &chat.event(&event_id)).await;
    assert_eq!(read["content"]["body"], "hello bob");
}

/// Bob was looked up, with no device, when he was invited. His joining is all
/// there is to tell he has one by now: the server need not say so.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_who_got_a_device_after_the_invite_reads_what_is_sent_once_joined() {
    let chat = bob_looked_up_while_invited("send-late-device").await;
    let bob = chat.bob().await;
    let joined = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    chat.server_members(joined);
    chat.sync_state(vec![member(BOB, "join", None)]).await;
    let event_id = chat.sent("hello bob").await;

    let read = read_as(&bob, &chat.event(&event_id)).await;
    assert_eq!(read["content"]["body"], "hello bob");
}

/// A room the store knows Bob in as invited, whom Alice looked up while he had
/// no device.
async fn bob_looked_up_while_invited(name: &str) -> Chat {
    let chat = Chat::signed_in(name).await;
    let invited = vec![member(ALICE, "join", None), member(BOB, "invite", None)];
    chat.server_members(invited.clone());
    chat.app
        .sync_rooms(json!({ ROOM: new_room(invited, true) }))
        .await;
    chat.sent("before bob has a device").await;
    chat
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_only_loading_the_members_finds_joined_reads_what_is_sent() {
    let chat = bob_looked_up_while_invited("send-late-device-reload").await;
    let bob = chat.bob().await;
    chat.server_members(vec![member(ALICE, "join", None), member(BOB, "join", None)]);

    let reloaded = reload_members(&chat.session, room(), SendOptions::until_cancelled()).await;
    assert!(reloaded.is_ok(), "{reloaded:?}");
    let event_id = chat.sent("hello bob").await;

    let read = read_as(&bob, &chat.event(&event_id)).await;
    assert_eq!(read["content"]["body"], "hello bob");
}

async fn is_dirty(session: &Session, user: &str) -> bool {
    let machine = session.crypto.machine();
    match machine.store().load_tracked_users().await {
        Ok(users) => users
            .iter()
            .any(|tracked| tracked.dirty && tracked.user_id == user),
        Err(error) => panic!("{error}"),
    }
}

/// Bob as joined on the server, with a device no one looked up yet.
async fn bob_joined_unseen(name: &str) -> (Chat, TestDevice) {
    let chat = bob_looked_up_while_invited(name).await;
    let bob = chat.bob().await;
    chat.server_members(vec![member(ALICE, "join", None), member(BOB, "join", None)]);
    (chat, bob)
}

/// The reload runs on its own, as the one after a room comes up does, and has
/// just made the members public when the message gets ready.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_during_a_reload_in_the_background_finds_the_new_devices() {
    let (chat, bob) = bob_joined_unseen("send-late-device-background").await;
    let looking_up = chat.app.server.requests.hold("/keys/query");
    let committed = pause::arm("rooms.members.committed");
    let session = chat.session.clone();
    let reloading = reload_members(&session, room(), SendOptions::until_cancelled());
    let interleaved = async {
        committed.until_arrived().await;
        assert!(chat.session.send.gates().is_key_taken(room()));
        assert!(is_dirty(&chat.session, BOB).await);
        let at_the_key = pause::arm("send.key_turn");
        let letting_go = async {
            at_the_key.until_arrived().await;
            at_the_key.release();
            looking_up.release();
            committed.release();
        };
        tokio::join!(chat.sent("hello bob"), letting_go).0
    };

    let (reloaded, event_id) = tokio::join!(reloading, interleaved);

    assert!(reloaded.is_ok(), "{reloaded:?}");
    let read = read_as(&bob, &chat.event(&event_id)).await;
    assert_eq!(read["content"]["body"], "hello bob");
}

/// Nothing after the members went in may be what the devices depend on: the
/// next reload finds no one new in them.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reload_stopped_right_after_storing_the_members_loses_no_device() {
    let (chat, bob) = bob_joined_unseen("send-late-device-stopped").await;
    let committed = pause::arm("rooms.members.committed");
    let session = chat.session.clone();
    let reloading = tokio::spawn(async move {
        reload_members(&session, room(), SendOptions::until_cancelled()).await
    });
    committed.until_arrived().await;
    reloading.abort();
    assert!(matches!(reloading.await, Err(error) if error.is_cancelled()));
    committed.release();

    let event_id = chat.sent("hello bob").await;

    let read = read_as(&bob, &chat.event(&event_id)).await;
    assert_eq!(read["content"]["body"], "hello bob");
}

/// A reaction needs no key, but what it takes in about the members is for the
/// messages behind it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn members_a_reaction_has_to_load_go_in_during_its_key_turn() {
    let chat = Chat::in_room("send-reaction-members", true).await;
    let event_id = chat.sent("react to me").await;
    let outdated = chat.session.rooms.mark_members_outdated(room()).await;
    assert!(outdated.is_ok(), "{outdated:?}");
    let committed = pause::arm("rooms.members.committed");

    let reacted = chat
        .messages
        .toggle_reaction(&target(), &event_id, "👍", None)
        .await;
    assert!(matches!(reacted, Ok(true)), "{reacted:?}");
    committed.until_arrived().await;

    assert!(chat.session.send.gates().is_key_taken(room()));
    committed.release();
}

/// Bob was followed already, so turning the room encrypted changes nothing
/// for the machine by itself.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_followed_member_of_a_room_turning_encrypted_reads_what_is_sent() {
    const OTHER: &str = "!other:localhost";
    let chat = bob_looked_up_while_invited("send-late-device-encrypted").await;
    let _bob = chat.bob().await;
    let joined = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    chat.app
        .server
        .state()
        .members
        .insert(OTHER.to_owned(), joined.clone());
    chat.app
        .sync_rooms(json!({ OTHER: new_room(joined, false) }))
        .await;
    let turned = state_event("m.room.encryption", "", encryption());
    let update = json!({ "required_state": [turned], "timeline": [] });
    chat.app.sync_rooms(json!({ OTHER: update })).await;

    let target = SendTarget::room(owned_room_id!("!other:localhost"));
    let sent = chat
        .messages
        .send_text_and_wait(&target, text("hello bob"), None)
        .await;

    assert!(matches!(sent, Ok(SendOutcome::Sent(_))), "{sent:?}");
    assert!(!chat.app.server.state().inbox(BOB, "BOB").is_empty());
}

const CLEAR_ROOM: &str = "!clear:localhost";

fn clear_room() -> &'static RoomId {
    room_id!("!clear:localhost")
}

/// Bob, looked up with no device and holding one by now, is joined to a room
/// that is still unencrypted, of whose members the store knows only Alice.
async fn bob_unseen_in_a_clear_room(name: &str) -> (Chat, TestDevice) {
    let chat = bob_looked_up_while_invited(name).await;
    let bob = chat.bob().await;
    let joined = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    chat.app
        .server
        .state()
        .members
        .insert(CLEAR_ROOM.to_owned(), joined);
    let synced = vec![member(ALICE, "join", None)];
    chat.app
        .sync_rooms(json!({ CLEAR_ROOM: new_room(synced, false) }))
        .await;
    (chat, bob)
}

fn turning_encrypted() -> Value {
    let turned = state_event("m.room.encryption", "", encryption());
    json!({ CLEAR_ROOM: { "required_state": [turned], "timeline": [] } })
}

async fn bob_gets_the_key_of_the_next_message(chat: &Chat) {
    let target = SendTarget::room(clear_room().to_owned());
    let sent = chat
        .messages
        .send_text_and_wait(&target, text("hello bob"), None)
        .await;

    assert!(matches!(sent, Ok(SendOutcome::Sent(_))), "{sent:?}");
    assert!(!chat.app.server.state().inbox(BOB, "BOB").is_empty());
}

/// The answer was read against the room as unencrypted, and the sync that
/// turns it encrypted would read the members before Bob went in.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_turning_encrypted_before_the_members_go_in_finds_their_devices() {
    let (chat, _bob) = bob_unseen_in_a_clear_room("send-encrypted-before-members").await;
    let found = pause::arm("rooms.members.found");
    let session = chat.session.clone();
    let reloading = tokio::spawn(async move {
        reload_members(&session, clear_room(), SendOptions::until_cancelled()).await
    });
    found.until_arrived().await;

    let turn = pause::arm("rooms.members.turn");
    let syncing = chat.app.sync_rooms(turning_encrypted());
    tokio::pin!(syncing);
    let synced = tokio::select! {
        () = &mut syncing => true,
        () = turn.until_arrived() => false,
    };
    turn.release();
    found.release();
    if !synced {
        syncing.await;
    }
    let reloaded = reloading.await;
    assert!(matches!(reloaded, Ok(Ok(()))), "{reloaded:?}");

    bob_gets_the_key_of_the_next_message(&chat).await;
}

/// The sync that turns the room encrypted read the members before Bob went
/// in, and the answer would be read against the room as still unencrypted.
#[tokio::test(crate = "crate::testing::scoped")]
async fn members_going_in_while_the_room_turns_encrypted_have_their_devices_found() {
    let (chat, _bob) = bob_unseen_in_a_clear_room("send-members-while-encrypted").await;
    let followed = pause::arm("rooms.sync.followed");
    let syncing = chat.app.sync_rooms(turning_encrypted());
    tokio::pin!(syncing);
    tokio::select! {
        () = &mut syncing => panic!("the sync went in without stopping"),
        () = followed.until_arrived() => {}
    }

    let turn = pause::arm("rooms.members.turn");
    let reloading = reload_members(&chat.session, clear_room(), SendOptions::until_cancelled());
    tokio::pin!(reloading);
    let reloaded = tokio::select! {
        reloaded = &mut reloading => Some(reloaded),
        () = turn.until_arrived() => None,
    };
    turn.release();
    followed.release();
    syncing.await;
    let reloaded = match reloaded {
        Some(reloaded) => reloaded,
        None => reloading.await,
    };
    assert!(reloaded.is_ok(), "{reloaded:?}");

    bob_gets_the_key_of_the_next_message(&chat).await;
}

/// Creates the encrypted room with Bob invited. Sync hasn't brought it, so
/// what `create_room` left behind is all there is to go by.
pub(super) async fn created_before_any_sync(chat: &Chat) {
    chat.app.server.state().next_room_id = Some(ROOM.to_owned());
    let new = NewRoom {
        name: "Created".to_owned(),
        topic: None,
        alias: None,
        invitees: vec![BOB.to_owned()],
        access: NewRoomAccessData {
            join_rule: JoinRuleData::Invite,
            publish_in_directory: false,
        },
        is_encrypted: true,
        parent_space: None,
    };
    let created = create_room(&chat.app.foreground(), new).await;
    assert!(created.is_ok(), "{:?}", created.err());
}

pub(super) fn encryption() -> Value {
    json!({ "algorithm": "m.megolm.v1.aes-sha2" })
}

/// The test server only hands out what the test queued, so the first sync of
/// the room is held back for exactly as long as these tests say.
#[tokio::test(crate = "crate::testing::scoped")]
async fn sending_before_the_first_sync_of_a_created_room_stays_encrypted() {
    let chat = Chat::signed_in("send-before-sync").await;
    let bob = chat.bob().await;
    let members = vec![member(ALICE, "join", None), member(BOB, "invite", None)];
    chat.server_members(members);
    created_before_any_sync(&chat).await;

    let first = chat.sent("right away").await;

    let events = chat.events();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].event_type, "m.room.encrypted");
    assert!(!events[0].content.to_string().contains("right away"));
    assert_eq!(chat.app.server.requests.count("/members"), 1);

    let mut joined = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    chat.server_members(joined.clone());
    joined.push(state_event("m.room.encryption", "", encryption()));
    chat.app
        .sync_rooms(json!({ ROOM: { "initial": true, "required_state": joined, "timeline": [] } }))
        .await;
    let second = chat.sent("after the sync").await;

    assert_eq!(chat.session_of(&first), chat.session_of(&second));
    let read = read_as(&bob, &chat.event(&first)).await;
    assert_eq!(read["content"]["body"], "right away");
    let read = read_as(&bob, &chat.event(&second)).await;
    assert_eq!(read["content"]["body"], "after the sync");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_right_after_enabling_encryption_stays_encrypted() {
    let chat = Chat::in_room("send-just-enabled", false).await;
    let bob = chat.bob().await;
    let levels = state_event(
        "m.room.power_levels",
        "",
        json!({ "users": { ALICE: 100 } }),
    );
    let update = json!({ "required_state": [levels], "timeline": [] });
    chat.app.sync_rooms(json!({ ROOM: update })).await;
    let enabled = enable_room_encryption(&chat.app.foreground(), ROOM).await;
    assert_eq!(enabled, Ok(()));

    let event_id = chat.sent("before the sync").await;

    let event = chat.event(&event_id);
    assert_eq!(event.event_type, "m.room.encrypted");
    assert!(!event.content.to_string().contains("before the sync"));
    let read = read_as(&bob, &event).await;
    assert_eq!(read["content"]["body"], "before the sync");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_room_the_server_has_no_details_of_gets_nothing_in_the_clear() {
    let chat = Chat::signed_in("send-no-details").await;
    chat.server_members(vec![member(ALICE, "join", None)]);
    created_before_any_sync(&chat).await;
    chat.app.server.state().room_state.clear();

    let outcome = chat.send("kept back").await;

    assert!(matches!(outcome, SendOutcome::Failed(_)), "{outcome:?}");
    assert!(chat.events().is_empty());
}

pub(super) fn rate_limited() -> Route {
    Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow", "retry_after_ms": 1 }),
    )
}

/// Waiting out the limit happens within the attempt. A lane that paused
/// instead would go again at the next sign of life, whatever the server asked.
pub(super) fn assert_no_pause(updates: &mut Receiver<SendUpdate>) {
    while let Ok(update) = updates.try_recv() {
        assert!(!matches!(update, SendUpdate::Paused { .. }), "{update:?}");
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_is_waited_out_by_a_message() {
    let chat = Chat::in_room("send-limited", false).await;
    chat.app
        .server
        .state()
        .failures
        .push(("/send/", rate_limited()));
    let mut updates = chat.session.send.subscribe();

    chat.sent("patient").await;

    assert_eq!(chat.events().len(), 1);
    assert!(chat.app.server.state().failures.is_empty());
    assert_no_pause(&mut updates);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_is_waited_out_by_a_redaction() {
    let chat = Chat::in_room("send-limited-redaction", false).await;
    let event_id = chat.sent("taken back").await;
    chat.app
        .server
        .state()
        .failures
        .push(("/redact/", rate_limited()));
    let mut updates = chat.session.send.subscribe();

    let deleted = chat.messages.delete_message(&target(), &event_id).await;

    assert!(deleted.is_ok(), "{deleted:?}");
    assert!(chat.app.server.state().failures.is_empty());
    assert_no_pause(&mut updates);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_is_waited_out_when_asking_for_members_and_encryption() {
    let chat = Chat::signed_in("send-limited-state").await;
    chat.server_members(vec![member(ALICE, "join", None)]);
    created_before_any_sync(&chat).await;
    {
        let mut server = chat.app.server.state();
        server.failures.push(("/members", rate_limited()));
        server
            .failures
            .push(("/state/m.room.encryption", rate_limited()));
    }
    let mut updates = chat.session.send.subscribe();

    chat.sent("still encrypted").await;

    assert_eq!(chat.events()[0].event_type, "m.room.encrypted");
    assert!(chat.app.server.state().failures.is_empty());
    assert_no_pause(&mut updates);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_reaction_holds_up_no_message() {
    let chat = Chat::in_room("send-reaction-fails", false).await;
    let event_id = chat.sent("react to me").await;
    chat.app
        .server
        .state()
        .failures
        .push(("/send/m.reaction", forbidden()));

    let reacted = chat
        .messages
        .toggle_reaction(&target(), &event_id, "👍", None)
        .await;
    assert!(matches!(reacted, Ok(true)), "{reacted:?}");
    chat.sent("still going").await;

    let events = chat.events();
    assert_eq!(
        events.last().map(|e| e.content["body"].clone()),
        Some(json!("still going"))
    );
    assert!(!events.iter().any(|event| event.event_type == "m.reaction"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_message_holds_up_the_ones_behind_it_until_it_is_discarded() {
    let chat = Chat::in_room("send-holds-up", false).await;
    chat.app
        .server
        .state()
        .failures
        .push(("/send/m.room.message", forbidden()));
    let mut updates = chat.session.send.subscribe();
    let first = chat
        .messages
        .send_text(&target(), text("first"), None)
        .await;
    let Ok(first) = first else {
        panic!("{first:?}");
    };
    let outcome = chat.session.send.outcome(&mut updates, &first).await;
    assert!(matches!(outcome, Ok(SendOutcome::Failed(_))), "{outcome:?}");
    let second = chat
        .messages
        .send_text(&target(), text("second"), None)
        .await;
    let Ok(second) = second else {
        panic!("{second:?}");
    };

    let discarded = chat.messages.discard(&first).await;
    assert!(discarded.is_ok(), "{discarded:?}");
    let outcome = chat.session.send.outcome(&mut updates, &second).await;

    assert!(matches!(outcome, Ok(SendOutcome::Sent(_))), "{outcome:?}");
    let bodies: Vec<_> = chat
        .events()
        .iter()
        .map(|e| e.content["body"].clone())
        .collect();
    assert_eq!(bodies, [json!("second")]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_message_goes_out_first_when_retried() {
    let chat = Chat::in_room("send-retry-order", false).await;
    chat.app
        .server
        .state()
        .failures
        .push(("/send/m.room.message", forbidden()));
    let mut updates = chat.session.send.subscribe();
    let first = chat
        .messages
        .send_text(&target(), text("first"), None)
        .await;
    let Ok(first) = first else {
        panic!("{first:?}");
    };
    let outcome = chat.session.send.outcome(&mut updates, &first).await;
    assert!(matches!(outcome, Ok(SendOutcome::Failed(_))), "{outcome:?}");
    let second = chat
        .messages
        .send_text(&target(), text("second"), None)
        .await;
    let Ok(second) = second else {
        panic!("{second:?}");
    };

    let retried = chat.messages.retry(&first).await;
    assert!(retried.is_ok(), "{retried:?}");
    let outcome = chat.session.send.outcome(&mut updates, &second).await;

    assert!(matches!(outcome, Ok(SendOutcome::Sent(_))), "{outcome:?}");
    let bodies: Vec<_> = chat
        .events()
        .iter()
        .map(|e| e.content["body"].clone())
        .collect();
    assert_eq!(bodies, [json!("first"), json!("second")]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_a_reaction_and_a_deletion_reach_their_event() {
    let chat = Chat::in_room("send-actions", false).await;
    let event_id = chat.sent("orignal").await;

    let edited = chat
        .messages
        .edit_message(&target(), &event_id, text("original"))
        .await;
    assert!(edited.is_ok(), "{edited:?}");
    let reacted = chat
        .messages
        .toggle_reaction(&target(), &event_id, "👍", None)
        .await;
    assert!(matches!(reacted, Ok(true)), "{reacted:?}");
    let deleted = chat.messages.delete_message(&target(), &event_id).await;
    assert!(deleted.is_ok(), "{deleted:?}");
    let mut updates = chat.session.send.subscribe();
    while chat.events().len() < 4 {
        let updated = updates.recv().await;
        assert!(updated.is_ok(), "{updated:?}");
    }

    let events = chat.events();
    let of_type = |event_type: &str| {
        let found = events
            .iter()
            .find(|e| e.event_type == event_type && e.event_id != event_id.as_str());
        match found {
            Some(event) => event.content.clone(),
            None => panic!("no {event_type} in {events:?}"),
        }
    };
    let edit = of_type("m.room.message");
    assert_eq!(edit["m.relates_to"]["rel_type"], "m.replace");
    assert_eq!(edit["m.relates_to"]["event_id"], event_id.as_str());
    assert_eq!(edit["m.new_content"]["body"], "original");
    let reaction = of_type("m.reaction");
    assert_eq!(reaction["m.relates_to"]["event_id"], event_id.as_str());
    assert_eq!(reaction["m.relates_to"]["key"], "👍");
    assert_eq!(of_type("m.room.redaction")["redacts"], event_id.as_str());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_for_the_machine_goes_out_under_its_transaction_id() {
    let chat = Chat::in_room("send-machine", true).await;
    let _bob = chat.bob().await;
    chat.encrypted_on_the_server();
    let content = RoomMessageEventContent::text_plain("verification");
    let request = RoomMessageRequest {
        room_id: room().to_owned(),
        txn_id: TransactionId::new(),
        content: Box::new(AnyMessageLikeEventContent::RoomMessage(content)),
    };

    let security = &chat.session.security;
    let sent = security
        .room_events
        .send_request(security.outgoing(), &request, None)
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    let events = chat.events();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].txn_id, request.txn_id.as_str());
    assert_eq!(events[0].event_type, "m.room.encrypted");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_the_last_run_left_goes_out_on_the_next() {
    let chat = Chat::in_room("send-restart", false).await;
    let Chat {
        app,
        session,
        messages,
    } = chat;
    app.server
        .state()
        .failures
        .push(("/send/m.room.message", forbidden()));
    let mut updates = session.send.subscribe();
    let txn_id = messages.send_text(&target(), text("again"), None).await;
    let Ok(txn_id) = txn_id else {
        panic!("{txn_id:?}");
    };
    let outcome = session.send.outcome(&mut updates, &txn_id).await;
    assert!(matches!(outcome, Ok(SendOutcome::Failed(_))), "{outcome:?}");
    drop((messages, session));

    let (server, dir) = app.stop().await;
    let echoes = {
        let ender = crate::runtime::testing::SessionEnder::default();
        let runtime = crate::runtime::MatrixRuntime::new(ender.callback());
        let app = App::on(server, dir, Arc::new(runtime), ender).await;
        let account = app.foreground();
        let session = account.session();
        let Some(session) = session else {
            panic!("the account did not come back");
        };
        session.send.local_echoes(room()).await
    };

    let echoes = match echoes {
        Ok(echoes) => echoes,
        Err(error) => panic!("{error}"),
    };
    assert_eq!(echoes.len(), 1);
    assert_eq!(echoes[0].transaction_id, txn_id);
    assert_eq!(echoes[0].content["body"], "again");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sent_row_goes_when_its_event_comes_back() {
    let chat = Chat::in_room("send-settles", false).await;
    let event_id = chat.sent("echo").await;
    let echoes = chat.session.send.local_echoes(room()).await;
    assert!(echoes.is_ok_and(|echoes| echoes.len() == 1));

    let mut updates = chat.session.send.subscribe();
    let echo = chat.event(&event_id).as_synced();
    let update = json!({ "required_state": [], "timeline": [echo] });
    chat.app.sync_rooms(json!({ ROOM: update })).await;
    loop {
        match updates.recv().await {
            Ok(SendUpdate::Gone { .. }) => break,
            Ok(_) => {}
            Err(error) => panic!("{error}"),
        }
    }

    let echoes = chat.session.send.local_echoes(room()).await;
    assert!(echoes.is_ok_and(|echoes| echoes.is_empty()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_report_goes_to_the_event() {
    let chat = Chat::in_room("send-report", false).await;
    let event_id = chat.sent("rude").await;

    let reported = chat
        .messages
        .report_message(room(), &event_id, Some("spam".to_owned()))
        .await;

    assert!(reported.is_ok(), "{reported:?}");
    let reports = chat.app.server.state().reports.clone();
    assert_eq!(reports.len(), 1);
    assert_eq!(reports[0].1["reason"], "spam");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_says_what_it_answers() {
    let chat = Chat::in_room("send-reply", false).await;
    let question = chat.sent("question").await;

    let reply = chat
        .messages
        .send_text_and_wait(&target(), text("answer"), Some(&question))
        .await;

    let Ok(SendOutcome::Sent(reply)) = reply else {
        panic!("{reply:?}");
    };
    let content = chat.event(&reply).content;
    assert_eq!(
        content["m.relates_to"]["m.in_reply_to"]["event_id"],
        question.as_str()
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_in_a_thread_belongs_to_its_root() {
    let chat = Chat::in_room("send-thread", false).await;
    let root = chat.sent("root").await;
    let thread = SendTarget {
        room_id: room().to_owned(),
        thread_root: Some(root.clone()),
    };

    let sent = chat
        .messages
        .send_text_and_wait(&thread, text("in the thread"), None)
        .await;

    let Ok(SendOutcome::Sent(event_id)) = sent else {
        panic!("{sent:?}");
    };
    let content = chat.event(&event_id).content;
    assert_eq!(content["m.relates_to"]["rel_type"], "m.thread");
    assert_eq!(content["m.relates_to"]["event_id"], root.as_str());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_in_a_thread_falls_back_to_the_latest_of_it_unless_it_replies() {
    let chat = Chat::in_room("send-thread-reply", false).await;
    let in_thread = json!({
        "msgtype": "m.text",
        "body": "latest",
        "m.relates_to": { "rel_type": "m.thread", "event_id": "$root" },
    });
    let timeline = json!([
        from_bob("$root", 1, json!({ "msgtype": "m.text", "body": "root" })),
        from_bob("$latest", 2, in_thread),
    ]);
    chat.app
        .sync_rooms(json!({ ROOM: { "timeline": timeline } }))
        .await;
    let root = event_id!("$root");
    let thread = SendTarget {
        room_id: room().to_owned(),
        thread_root: Some(root.to_owned()),
    };
    let sent_in_thread = |sent| match sent {
        Ok(SendOutcome::Sent(event_id)) => event_id,
        other => panic!("{other:?}"),
    };
    let messages = &chat.messages;

    let plain = messages.send_text_and_wait(&thread, text("plain"), None);
    let plain = sent_in_thread(plain.await);
    let answer = messages.send_text_and_wait(&thread, text("answer"), Some(root));
    let answer = sent_in_thread(answer.await);

    let falling_back = chat.event(&plain).content["m.relates_to"].clone();
    assert_eq!(falling_back["is_falling_back"], true);
    assert_eq!(falling_back["m.in_reply_to"]["event_id"], "$latest");
    let replying = chat.event(&answer).content["m.relates_to"].clone();
    assert_eq!(replying["rel_type"], "m.thread");
    assert_ne!(replying["is_falling_back"], true);
    assert_eq!(replying["m.in_reply_to"]["event_id"], "$root");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_on_its_way_back_counts_as_encrypted_unless_the_room_is_known_to_be_clear() {
    let chat = Chat::in_room("send-just-sent-encryption", false).await;
    let event_id = chat.sent("sent").await;
    let room = target().room_id;
    let was_encrypted = || async {
        let known = known_event(&chat.session, &chat.session.send, &room, &event_id).await;
        match known {
            Ok(known) => known.encrypted,
            Err(error) => panic!("{error:?}"),
        }
    };
    assert!(!was_encrypted().await);

    let forgotten = room.clone();
    let written = chat
        .session
        .store
        .write_replayable(move |tx| {
            let Some(mut stored) = tx.room(&forgotten)? else {
                panic!("the room is gone");
            };
            stored.encryption = RoomEncryption::Unknown;
            tx.put_room(&stored)
        })
        .await;
    assert!(written.is_ok(), "{written:?}");

    assert!(was_encrypted().await);
}

/// Until a row settles the queue knows the clear content, and after that only
/// the ciphertext sync stored is left to go by.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_message_sync_brought_back_can_still_be_edited() {
    let chat = Chat::in_room("send-edit-synced", true).await;
    let bob = chat.bob().await;
    let event_id = chat.sent("orignal").await;
    let mut updates = chat.session.send.subscribe();
    let echo = chat.event(&event_id).as_synced();
    let update = json!({ "required_state": [], "timeline": [echo] });
    chat.app.sync_rooms(json!({ ROOM: update })).await;
    loop {
        match updates.recv().await {
            Ok(SendUpdate::Gone { .. }) => break,
            Ok(_) => {}
            Err(error) => panic!("{error}"),
        }
    }

    let edited = chat
        .messages
        .edit_message(&target(), &event_id, text("original"))
        .await;

    assert!(edited.is_ok(), "{edited:?}");
    while chat.events().len() < 2 {
        let updated = updates.recv().await;
        assert!(updated.is_ok(), "{updated:?}");
    }
    let read = read_as(&bob, &chat.events()[1]).await;
    assert_eq!(read["content"]["m.new_content"]["body"], "original");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_keeps_the_type_of_a_message_sync_brought_and_only_messages_are_edited() {
    let chat = Chat::in_room("send-edit-type", false).await;
    let mut updates = chat.session.send.subscribe();
    let of_alice = |event_id, event_type, content| {
        let mut event = from_bob(event_id, 1, content);
        event["sender"] = json!(ALICE);
        event["type"] = json!(event_type);
        event
    };
    let notice = json!({ "msgtype": "m.notice", "body": "notice" });
    let sticker = json!({ "body": "wave", "url": "mxc://localhost/wave", "info": {} });
    let timeline = json!([
        of_alice("$notice", "m.room.message", notice),
        of_alice("$sticker", "m.sticker", sticker),
    ]);
    chat.app
        .sync_rooms(json!({ ROOM: { "timeline": timeline } }))
        .await;

    let in_room = target();
    let refused = chat
        .messages
        .edit_message(&in_room, event_id!("$sticker"), text("words"))
        .await;
    let edited = chat
        .messages
        .edit_message(&in_room, event_id!("$notice"), text("edited"))
        .await;

    assert_eq!(
        refused.err().map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
    assert!(edited.is_ok(), "{edited:?}");
    until_events(&chat, &mut updates, 1).await;
    let content = chat.events()[0].content.clone();
    assert_eq!(content["m.new_content"]["msgtype"], "m.notice");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_ones_own_messages_can_be_edited() {
    let chat = Chat::in_room("send-edit-foreign", false).await;
    let foreign = crate::runtime::testing::state_event("m.room.message", "", json!({}));
    let foreign_id = foreign["event_id"].as_str().unwrap_or_default().to_owned();
    let mut message = foreign;
    message["sender"] = json!(BOB);
    message["content"] = json!({ "msgtype": "m.text", "body": "bob's" });
    if let Some(event) = message.as_object_mut() {
        event.remove("state_key");
    }
    let update = json!({ "required_state": [], "timeline": [message] });
    chat.app.sync_rooms(json!({ ROOM: update })).await;
    let Ok(event_id) = EventId::parse(&foreign_id) else {
        panic!("{foreign_id}");
    };

    let edited = chat
        .messages
        .edit_message(&target(), &event_id, text("mine now"))
        .await;

    assert!(edited.is_err());
    assert!(chat.events().is_empty());
}

/// Waits for the server to have `count` events.
async fn until_events(chat: &Chat, updates: &mut Receiver<SendUpdate>, count: usize) {
    while chat.events().len() < count {
        let updated = updates.recv().await;
        assert!(updated.is_ok(), "{updated:?}");
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_poll_goes_out_and_takes_votes_and_its_end() {
    let chat = Chat::in_room("send-poll", false).await;
    let mut updates = chat.session.send.subscribe();
    let draft = PollDraft {
        question: "Tea?".to_owned(),
        answers: vec!["Yes".to_owned(), "No".to_owned()],
        hide_results_until_closed: false,
        max_selections: 1,
    };

    let polled = chat.messages.send_poll(&target(), draft).await;
    assert!(polled.is_ok(), "{polled:?}");
    until_events(&chat, &mut updates, 1).await;
    let poll = chat.events()[0].clone();
    assert_eq!(poll.event_type, "org.matrix.msc3381.poll.start");
    let Ok(poll_id) = EventId::parse(&poll.event_id) else {
        panic!("{poll:?}");
    };
    let answers = poll.content["org.matrix.msc3381.poll.start"]["answers"].clone();
    let first_answer = answers[0]["id"].as_str().unwrap_or_default().to_owned();

    let voted = chat
        .messages
        .toggle_poll_answer(&target(), &poll_id, first_answer.clone())
        .await;
    assert!(matches!(voted, Ok(Some(_))), "{voted:?}");
    let ended = chat.messages.end_poll(&target(), &poll_id).await;
    assert!(ended.is_ok(), "{ended:?}");
    until_events(&chat, &mut updates, 3).await;

    let events = chat.events();
    let of_type = |event_type: &str| events.iter().find(|e| e.event_type == event_type);
    let vote = of_type("org.matrix.msc3381.poll.response").map(|e| e.content.clone());
    let vote = vote.unwrap_or_default();
    assert_eq!(vote["m.relates_to"]["event_id"], poll.event_id);
    assert_eq!(
        vote["org.matrix.msc3381.poll.response"]["answers"],
        json!([first_answer])
    );
    let end = of_type("org.matrix.msc3381.poll.end").map(|e| e.content.clone());
    assert_eq!(
        end.unwrap_or_default()["m.relates_to"]["event_id"],
        poll.event_id
    );
}

const POLL_RESPONSE: &str = "org.matrix.msc3381.poll.response";

/// A poll of Alice's that takes up to `max_selections` of the answers "a",
/// "b" and "c", already in the room.
async fn poll_in_room(chat: &Chat, max_selections: u64) -> OwnedEventId {
    let poll = json!({
        "type": "org.matrix.msc3381.poll.start",
        "event_id": "$poll",
        "sender": chat.session.send.own_user_id().as_str(),
        "origin_server_ts": 1,
        "content": {
            "org.matrix.msc1767.text": "Fruit?",
            "org.matrix.msc3381.poll.start": {
                "question": { "org.matrix.msc1767.text": "Fruit?" },
                "kind": "org.matrix.msc3381.poll.disclosed",
                "max_selections": max_selections,
                "answers": [
                    { "id": "a", "org.matrix.msc1767.text": "Apple" },
                    { "id": "b", "org.matrix.msc1767.text": "Banana" },
                    { "id": "c", "org.matrix.msc1767.text": "Cherry" },
                ],
            },
        },
    });
    let update = json!({ "required_state": [], "timeline": [poll] });
    chat.app.sync_rooms(json!({ ROOM: update })).await;
    owned_event_id!("$poll")
}

async fn tap(chat: &Chat, poll: &EventId, answer: &str) -> OwnedTransactionId {
    let tapped = chat
        .messages
        .toggle_poll_answer(&target(), poll, answer.to_owned())
        .await;
    let Ok(Some(txn_id)) = tapped else {
        panic!("{tapped:?}");
    };
    txn_id
}

/// The answers of each vote the server took, oldest first.
fn votes_taken(chat: &Chat) -> Vec<Value> {
    let events = chat.events().into_iter();
    let votes = events.filter(|event| event.event_type == POLL_RESPONSE);
    votes
        .map(|event| event.content[POLL_RESPONSE]["answers"].clone())
        .collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn each_tap_on_a_poll_builds_on_the_vote_before_whether_it_went_out_or_not() {
    let chat = Chat::in_room("send-poll-taps", false).await;
    let poll = poll_in_room(&chat, 2).await;
    let mut updates = chat.session.send.subscribe();

    tap(&chat, &poll, "a").await;
    tap(&chat, &poll, "c").await;
    tap(&chat, &poll, "a").await;
    let last = tap(&chat, &poll, "b").await;
    let full = chat
        .messages
        .toggle_poll_answer(&target(), &poll, "a".to_owned())
        .await;
    assert!(matches!(full, Ok(None)), "{full:?}");
    let outcome = chat.session.send.outcome(&mut updates, &last).await;
    assert!(matches!(outcome, Ok(SendOutcome::Sent(_))), "{outcome:?}");

    assert_eq!(
        votes_taken(&chat),
        [
            json!(["a"]),
            json!(["a", "c"]),
            json!(["c"]),
            json!(["b", "c"])
        ]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_tap_on_a_single_choice_poll_takes_the_answer_instead() {
    let chat = Chat::in_room("send-poll-single", false).await;
    let poll = poll_in_room(&chat, 1).await;
    let mut updates = chat.session.send.subscribe();

    tap(&chat, &poll, "a").await;
    let last = tap(&chat, &poll, "b").await;
    let outcome = chat.session.send.outcome(&mut updates, &last).await;
    assert!(matches!(outcome, Ok(SendOutcome::Sent(_))), "{outcome:?}");

    assert_eq!(votes_taken(&chat), [json!(["a"]), json!(["b"])]);
}

/// Votes the server refuses, of the poll [`poll_in_room`] makes.
async fn refused_vote(chat: &Chat, poll: &EventId, answer: &str) -> OwnedTransactionId {
    let mut updates = chat.session.send.subscribe();
    let send = "/send/org.matrix.msc3381.poll.response";
    chat.app.server.state().failures.push((send, forbidden()));
    let refused = tap(chat, poll, answer).await;
    let outcome = chat.session.send.outcome(&mut updates, &refused).await;
    assert!(matches!(outcome, Ok(SendOutcome::Failed(_))), "{outcome:?}");
    refused
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_vote_takes_the_place_of_a_failed_one_and_does_not_build_on_it() {
    let chat = Chat::in_room("send-poll-failed-vote", false).await;
    let poll = poll_in_room(&chat, 3).await;
    let refused = refused_vote(&chat, &poll, "a").await;
    let mut updates = chat.session.send.subscribe();

    let next = tap(&chat, &poll, "b").await;
    let gone = chat.session.send.outcome(&mut updates, &refused).await;
    assert!(matches!(gone, Ok(SendOutcome::Gone)), "{gone:?}");
    let outcome = chat.session.send.outcome(&mut updates, &next).await;
    assert!(matches!(outcome, Ok(SendOutcome::Sent(_))), "{outcome:?}");

    assert!(!chat.session.send.is_queued(&refused).await.unwrap_or(true));
    assert_eq!(votes_taken(&chat), [json!(["b"])]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn ending_a_poll_drops_a_failed_vote_of_it() {
    let chat = Chat::in_room("send-poll-failed-end", false).await;
    let poll = poll_in_room(&chat, 3).await;
    let refused = refused_vote(&chat, &poll, "a").await;
    let mut updates = chat.session.send.subscribe();

    let ended = chat.messages.end_poll(&target(), &poll).await;
    assert!(ended.is_ok(), "{ended:?}");
    let gone = chat.session.send.outcome(&mut updates, &refused).await;
    assert!(matches!(gone, Ok(SendOutcome::Gone)), "{gone:?}");
    until_events(&chat, &mut updates, 1).await;

    let types: Vec<_> = chat.events().into_iter().map(|e| e.event_type).collect();
    assert_eq!(types, ["org.matrix.msc3381.poll.end"]);
}

/// Events of someone else, for what a forward takes them to.
fn from_bob(event_id: &str, timestamp: u64, content: Value) -> Value {
    json!({
        "type": "m.room.message",
        "event_id": event_id,
        "sender": BOB,
        "origin_server_ts": timestamp,
        "content": content,
    })
}

async fn forwarded_bodies(chat: &Chat, ids: &[&str], count: usize) -> Vec<Value> {
    let mut updates = chat.session.send.subscribe();
    let ids: Vec<String> = ids.iter().map(ToString::to_string).collect();
    let forwarded = chat
        .messages
        .forward_messages(room(), &ids, &[ROOM.to_owned()])
        .await;
    assert!(forwarded.is_ok());
    until_events(chat, &mut updates, count).await;
    let events = chat.events();
    events.into_iter().map(|event| event.content).collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn forwarded_messages_go_in_the_order_they_were_written() {
    let chat = Chat::in_room("send-forward-order", false).await;
    let timeline = json!([
        from_bob("$old", 1, json!({ "msgtype": "m.text", "body": "old" })),
        from_bob("$new", 2, json!({ "msgtype": "m.text", "body": "new" })),
    ]);
    chat.app
        .sync_rooms(json!({ ROOM: { "timeline": timeline } }))
        .await;

    let contents = forwarded_bodies(&chat, &["$new", "$old"], 2).await;

    assert_eq!(contents[0]["body"], "old");
    assert_eq!(contents[1]["body"], "new");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn forwarded_media_keeps_its_source_and_its_spoiler() {
    let chat = Chat::in_room("send-forward-media", false).await;
    let image = json!({
        "msgtype": "m.image",
        "body": "cat.png",
        "url": "mxc://localhost/cat",
        MSC4193_SPOILER_KEY: true,
        MSC4193_SPOILER_REASON_KEY: "cats",
    });
    let timeline = json!([from_bob("$image", 1, image)]);
    chat.app
        .sync_rooms(json!({ ROOM: { "timeline": timeline } }))
        .await;

    let contents = forwarded_bodies(&chat, &["$image"], 1).await;

    assert_eq!(contents[0]["url"], "mxc://localhost/cat");
    assert_eq!(contents[0][MSC4193_SPOILER_KEY], true);
    assert_eq!(contents[0][MSC4193_SPOILER_REASON_KEY], "cats");
    assert!(!chat.app.server.requests.has("/media/v3/upload"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_verification_request_is_not_forwarded() {
    let chat = Chat::in_room("send-forward-verification", false).await;
    let request = json!({
        "msgtype": "m.key.verification.request",
        "body": "wants to verify",
        "to": ALICE,
        "from_device": "BOBDEVICE",
        "methods": ["m.sas.v1"],
    });
    let timeline = json!([from_bob("$request", 1, request)]);
    chat.app
        .sync_rooms(json!({ ROOM: { "timeline": timeline } }))
        .await;

    let forwarded = chat
        .messages
        .forward_messages(room(), &["$request".to_owned()], &[ROOM.to_owned()])
        .await;

    assert_eq!(
        forwarded.err().map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
    assert!(chat.events().is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_refused_as_forbidden_asks_the_server_whether_the_room_was_left() {
    let chat = Chat::signed_in("send-forbidden-left").await;
    let after_the_first_sync = HeldAnswers::default();
    let after_the_refusal = HeldAnswers::default();
    let still_joined = json!({ "joined_rooms": [ROOM] });
    {
        let mut state = chat.app.server.state();
        state.listed_rooms = 2;
        for held in [&after_the_first_sync, &after_the_refusal] {
            let answer = Route::ok(still_joined.clone()).held_by(held);
            state.failures.push(("/joined_rooms", answer));
        }
    }
    chat.enter_room(false).await;
    after_the_first_sync.until_arrived().await;
    chat.app
        .server
        .state()
        .failures
        .push(("/send/m.room.message", forbidden()));

    let sent = chat.send("refused").await;

    assert!(matches!(sent, SendOutcome::Failed(_)), "{sent:?}");
    after_the_first_sync.release();
    after_the_refusal.until_arrived().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sticker_goes_out_with_what_the_pack_says() {
    let chat = Chat::in_room("send-sticker", false).await;
    let mut updates = chat.session.send.subscribe();
    let image = ImagePackImageData {
        shortcode: "wave".to_owned(),
        url: "mxc://localhost/wave".to_owned(),
        body: None,
        width: Some(64),
        height: None,
        mime_type: Some("image/png".to_owned()),
        size: None,
        is_sticker: true,
        is_emoticon: false,
    };

    let sent = chat.messages.send_sticker(&target(), &image, None).await;

    assert!(sent.is_ok(), "{sent:?}");
    until_events(&chat, &mut updates, 1).await;
    let event = chat.events()[0].clone();
    assert_eq!(event.event_type, "m.sticker");
    assert_eq!(event.content["body"], "wave");
    assert_eq!(event.content["url"], "mxc://localhost/wave");
    assert_eq!(event.content["info"]["mimetype"], "image/png");
}

fn undescribed_sticker() -> ImagePackImageData {
    ImagePackImageData {
        shortcode: "wave".to_owned(),
        url: "mxc://localhost/wave".to_owned(),
        body: None,
        width: None,
        height: None,
        mime_type: None,
        size: None,
        is_sticker: true,
        is_emoticon: false,
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sticker_of_an_unknown_type_goes_out_at_once_without_one() {
    let chat = Chat::in_room("send-sticker-unknown", false).await;
    let mut updates = chat.session.send.subscribe();

    let sent = chat
        .messages
        .send_sticker(&target(), &undescribed_sticker(), None)
        .await;

    assert!(sent.is_ok(), "{sent:?}");
    until_events(&chat, &mut updates, 1).await;
    assert_eq!(chat.events()[0].content["info"].get("mimetype"), None);
    assert!(!chat.app.server.requests.has("/media/"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sticker_reply_stays_a_plain_reply_outside_threads_and_in_the_thread_inside() {
    let chat = Chat::in_room("send-sticker-reply", false).await;
    let mut updates = chat.session.send.subscribe();
    let root = chat.sent("root").await;
    let thread = SendTarget {
        room_id: room().to_owned(),
        thread_root: Some(root.clone()),
    };
    let image = undescribed_sticker();

    let in_room = target();
    let plain = chat.messages.send_sticker(&in_room, &image, Some(&root));
    assert!(plain.await.is_ok());
    let threaded = chat.messages.send_sticker(&thread, &image, Some(&root));
    assert!(threaded.await.is_ok());

    until_events(&chat, &mut updates, 3).await;
    let events = chat.events();
    let reply = &events[1].content["m.relates_to"];
    assert_eq!(*reply, json!({ "m.in_reply_to": { "event_id": root } }));
    let in_thread = &events[2].content["m.relates_to"];
    assert_eq!(in_thread["rel_type"], "m.thread");
    assert_eq!(in_thread["event_id"], root.as_str());
    assert_eq!(in_thread["is_falling_back"], false);
    assert_eq!(in_thread["m.in_reply_to"]["event_id"], root.as_str());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_forward_is_a_new_message_that_pings_nobody() {
    let chat = Chat::in_room("send-forward", false).await;
    let mut updates = chat.session.send.subscribe();
    let question = chat.sent("question").await;
    let mentioning = OutgoingText {
        mentions: OutgoingMentions {
            user_ids: vec![BOB.to_owned()],
            room: false,
        },
        ..text("answer for bob")
    };
    let reply = chat
        .messages
        .send_text_and_wait(&target(), mentioning, Some(&question))
        .await;
    let Ok(SendOutcome::Sent(reply)) = reply else {
        panic!("{reply:?}");
    };

    let forwarded = chat
        .messages
        .forward_messages(
            room(),
            &[reply.to_string(), "$unknown".to_owned()],
            &[ROOM.to_owned()],
        )
        .await;

    let forwarded = match forwarded {
        Ok(forwarded) => forwarded,
        Err(error) => panic!("{error:?}"),
    };
    assert_eq!(forwarded.skipped_event_ids, ["$unknown"]);
    assert_eq!(forwarded.targets[0].forwarded_count, 1);
    until_events(&chat, &mut updates, 3).await;
    let copy = chat.events()[2].content.clone();
    assert_eq!(copy["body"], chat.event(&reply).content["body"]);
    assert!(copy.get("m.relates_to").is_none(), "{copy}");
    assert_eq!(copy["m.mentions"], json!({}));
}
