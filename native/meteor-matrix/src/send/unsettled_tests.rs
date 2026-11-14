//! What goes out while sync has yet to tell what a change did to the room:
//! nobody gets to read in the clear, and the keys go to who is in it now.

use super::{
    SendFailure, SendOutcome,
    send_tests::{Chat, ROOM, decrypts, encryption, read_as},
};
use crate::{
    crypto::test_server::{ALICE, BOB, TestDevice},
    ops::{
        accept_room_invite, ban_room_member, invite_user_to_room, join_discovered_room,
        kick_room_member, room_security_settings, upgrade_room,
    },
    runtime::{
        reload_members,
        testing::{member, new_room, state_event},
    },
};
use meteor_net::{SendOptions, testing::Route};
use ruma::room_id;
use serde_json::{Value, json};

const CAROL: &str = "@carol:localhost";
const OLD_ROOM: &str = "!old:localhost";

fn forbidden() -> Route {
    let body = json!({ "errcode": "M_FORBIDDEN", "error": "no" });
    Route::with_status("403 Forbidden", body)
}

fn levels() -> Value {
    let content = json!({ "users": { ALICE: 100 }, "users_default": 0, "state_default": 50 });
    state_event("m.room.power_levels", "", content)
}

impl Chat {
    fn answer(&self, text: &'static str, route: Route) {
        self.app.server.state().failures.push((text, route));
    }

    fn encrypted_on_server(&self) {
        let key = (
            ROOM.to_owned(),
            "m.room.encryption".to_owned(),
            String::new(),
        );
        self.app.server.state().room_state.insert(key, encryption());
    }

    fn asked_for_encryption(&self) -> usize {
        let state = self.app.server.state();
        let asked = state.requests.iter();
        asked
            .filter(|(line, _)| line.starts_with("GET") && line.contains("/m.room.encryption"))
            .count()
    }

    fn members_on_server(&self, others: &[(&str, &str)]) {
        let mut members = vec![member(ALICE, "join", None)];
        members.extend(
            others
                .iter()
                .map(|(user, membership)| member(user, membership, None)),
        );
        self.server_members(members);
    }

    /// A room Alice got into with nothing from sync yet. Sync stays silent.
    async fn invited(name: &str) -> Self {
        let chat = Self::signed_in(name).await;
        chat.members_on_server(&[(BOB, "join")]);
        let invite_state = json!({ "invite_state": [{
            "type": "m.room.member",
            "state_key": ALICE,
            "sender": BOB,
            "content": { "membership": "invite" },
        }] });
        chat.app.sync_rooms(json!({ ROOM: invite_state })).await;
        chat
    }

    async fn accepted_invite(name: &str) -> Self {
        let chat = Self::invited(name).await;
        let accepted = accept_room_invite(&chat.app.foreground(), ROOM).await;
        assert_eq!(accepted, Ok(()));
        chat
    }

    /// Bob and Alice in an encrypted room Alice may moderate, with the key of
    /// the first message shared.
    async fn moderated(name: &str) -> (Self, TestDevice, String) {
        let chat = Self::in_room(name, true).await;
        chat.sync_state(vec![levels()]).await;
        let bob = chat.bob().await;
        let first = chat.sent("before").await;
        let session = chat.session_of(&first);
        (chat, bob, session)
    }
}

async fn assert_reads_as_ciphertext_for(chat: &Chat, bob: &TestDevice) {
    let event_id = chat.sent("secret").await;
    let event = chat.event(&event_id);
    assert_eq!(event.event_type, "m.room.encrypted");
    assert_eq!(read_as(bob, &event).await["content"]["body"], "secret");
}

async fn assert_reads_as_ciphertext(chat: &Chat) {
    assert_reads_as_ciphertext_for(chat, &chat.bob().await).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn right_after_accepting_an_invite_nothing_leaves_in_the_clear() {
    let chat = Chat::accepted_invite("unsettled-accept").await;
    chat.encrypted_on_server();

    assert_reads_as_ciphertext(&chat).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn right_after_joining_nothing_leaves_in_the_clear() {
    let chat = Chat::signed_in("unsettled-join").await;
    chat.members_on_server(&[(BOB, "join")]);
    chat.encrypted_on_server();
    chat.answer("/join/", Route::ok(json!({ "room_id": ROOM })));

    let joined = join_discovered_room(&chat.app.foreground(), ROOM, &[]).await;

    assert_eq!(joined.as_deref(), Ok(ROOM));
    assert_reads_as_ciphertext(&chat).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn right_after_an_upgrade_nothing_leaves_in_the_clear() {
    let chat = Chat::signed_in("unsettled-upgrade").await;
    chat.members_on_server(&[(BOB, "join")]);
    chat.encrypted_on_server();
    let create = json!({ "creator": ALICE, "room_version": "9" });
    let state = vec![
        member(ALICE, "join", None),
        levels(),
        state_event("m.room.create", "", create),
    ];
    chat.app
        .sync_rooms(json!({ OLD_ROOM: new_room(state, true) }))
        .await;
    let versions = json!({ "default": "11", "available": { "9": "stable", "11": "stable" } });
    let capabilities = json!({ "capabilities": { "m.room_versions": versions } });
    chat.answer("/capabilities", Route::ok(capabilities));
    chat.answer("/upgrade", Route::ok(json!({ "replacement_room": ROOM })));

    let upgraded = upgrade_room(&chat.app.foreground(), OLD_ROOM).await;

    assert_eq!(upgraded.as_deref(), Ok(ROOM));
    assert_reads_as_ciphertext(&chat).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_left_unencrypted_may_be_encrypted_on_coming_back() {
    let chat = Chat::in_room("unsettled-back", false).await;
    let left = json!({ "required_state": [member(ALICE, "leave", None)], "timeline": [] });
    chat.app.sync_rooms(json!({ ROOM: left })).await;
    chat.encrypted_on_server();
    chat.answer("/join/", Route::ok(json!({ "room_id": ROOM })));

    let joined = join_discovered_room(&chat.app.foreground(), ROOM, &[]).await;

    assert_eq!(joined.as_deref(), Ok(ROOM));
    assert_reads_as_ciphertext(&chat).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_sync_brings_back_is_not_taken_for_what_it_was() {
    let chat = Chat::in_room("unsettled-back-by-sync", false).await;
    let left = json!({ "required_state": [member(ALICE, "leave", None)], "timeline": [] });
    chat.app.sync_rooms(json!({ ROOM: left })).await;
    chat.encrypted_on_server();

    let back = json!({ "required_state": [member(ALICE, "join", None)], "timeline": [] });
    chat.app.sync_rooms(json!({ ROOM: back })).await;

    assert_reads_as_ciphertext(&chat).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn proof_of_no_encryption_lets_messages_out_and_is_asked_for_once() {
    let chat = Chat::accepted_invite("unsettled-proof").await;

    let first = chat.sent("one").await;
    let second = chat.sent("two").await;

    assert_eq!(chat.event(&first).event_type, "m.room.message");
    assert_eq!(chat.event(&second).event_type, "m.room.message");
    assert_eq!(chat.asked_for_encryption(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_refused_question_is_no_proof_of_anything() {
    let chat = Chat::accepted_invite("unsettled-refused").await;
    chat.answer("/m.room.encryption", forbidden());

    let outcome = chat.send("secret").await;

    assert!(
        matches!(outcome, SendOutcome::Failed(SendFailure::Forbidden)),
        "{outcome:?}"
    );
    assert!(chat.events().is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_failing_to_answer_is_asked_again_before_anything_goes_out() {
    let chat = Chat::accepted_invite("unsettled-failing").await;
    chat.encrypted_on_server();
    let body = json!({ "errcode": "M_UNKNOWN", "error": "broken" });
    chat.answer(
        "/m.room.encryption",
        Route::with_status("500 Internal Server Error", body),
    );

    assert_reads_as_ciphertext(&chat).await;
    assert!(chat.asked_for_encryption() >= 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sync_settles_a_room_without_anybody_asking() {
    let chat = Chat::in_room("unsettled-sync", false).await;

    chat.sent("hello").await;

    assert_eq!(chat.asked_for_encryption(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_answer_of_sync_takes_no_encryption_back() {
    let chat = Chat::accepted_invite("unsettled-downgrade").await;
    chat.encrypted_on_server();
    let bob = chat.bob().await;
    assert_reads_as_ciphertext_for(&chat, &bob).await;

    let synced = vec![member(ALICE, "join", None)];
    chat.app
        .sync_rooms(json!({ ROOM: new_room(synced, false) }))
        .await;

    assert_reads_as_ciphertext_for(&chat, &bob).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sync_finding_encryption_outruns_an_answer_that_says_none() {
    let chat = Chat::accepted_invite("unsettled-outrun").await;
    chat.encrypted_on_server();
    let bob = chat.bob().await;
    assert_reads_as_ciphertext_for(&chat, &bob).await;

    let room = room_id!("!room:localhost");
    let settled = chat.session.rooms.settle_encryption(room, false).await;
    assert!(settled.is_ok(), "{settled:?}");

    assert_reads_as_ciphertext_for(&chat, &bob).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn members_loaded_before_the_room_proved_encrypted_are_loaded_again() {
    let chat = Chat::accepted_invite("unsettled-members").await;
    let room = room_id!("!room:localhost");
    let loaded = reload_members(&chat.session, room, SendOptions::default()).await;
    assert!(loaded.is_ok(), "{loaded:?}");
    let before = chat.app.server.requests.count("/members");
    chat.encrypted_on_server();

    assert_reads_as_ciphertext(&chat).await;

    assert_eq!(chat.app.server.requests.count("/members"), before + 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_security_page_keeps_what_it_found_out() {
    let chat = Chat::accepted_invite("unsettled-security").await;
    chat.encrypted_on_server();
    let account = chat.app.foreground();

    let first = room_security_settings(&account, ROOM).await;
    let second = room_security_settings(&account, ROOM).await;

    assert_eq!(first.map(|page| page.is_encrypted), Ok(Some(true)));
    assert_eq!(second.map(|page| page.is_encrypted), Ok(Some(true)));
    assert_eq!(chat.asked_for_encryption(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sending_goes_by_what_the_security_page_found_out() {
    let chat = Chat::accepted_invite("unsettled-security-send").await;

    let page = room_security_settings(&chat.app.foreground(), ROOM).await;
    assert_eq!(page.map(|page| page.is_encrypted), Ok(Some(false)));

    chat.sent("hello").await;
    assert_eq!(chat.asked_for_encryption(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn who_was_kicked_gets_no_key_though_the_list_could_not_be_refreshed() {
    let (chat, bob, first_session) = Chat::moderated("unsettled-kick").await;
    chat.members_on_server(&[(BOB, "leave")]);
    chat.answer("/members", forbidden());

    let kicked = kick_room_member(&chat.app.foreground(), ROOM, BOB, None).await;
    assert_eq!(kicked, Ok(()));

    let event_id = chat.sent("after").await;
    assert_ne!(chat.session_of(&event_id), first_session);
    assert!(!decrypts(&bob, &chat.event(&event_id)).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_key_is_gone_before_the_list_is_fetched_again() {
    let (chat, _bob, _first_session) = Chat::moderated("unsettled-key-gone").await;
    let held = chat.app.server.requests.hold("/members");
    let account = chat.app.foreground();
    let kicking = tokio::spawn(async move { kick_room_member(&account, ROOM, BOB, None).await });

    held.until_arrived().await;

    let room = room_id!("!room:localhost");
    let machine = chat.session.crypto.machine();
    let key = machine.store().get_outbound_group_session(room).await;
    assert!(
        matches!(&key, Ok(Some(key)) if key.invalidated()),
        "{key:?}"
    );
    held.release();
    assert!(matches!(kicking.await, Ok(Ok(()))));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn who_was_banned_gets_no_key_though_the_list_could_not_be_refreshed() {
    let (chat, bob, first_session) = Chat::moderated("unsettled-ban").await;
    chat.members_on_server(&[(BOB, "ban")]);
    chat.answer("/members", forbidden());

    let banned = ban_room_member(&chat.app.foreground(), ROOM, BOB, None).await;
    assert_eq!(banned, Ok(()));

    let event_id = chat.sent("after").await;
    assert_ne!(chat.session_of(&event_id), first_session);
    assert!(!decrypts(&bob, &chat.event(&event_id)).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn who_was_just_invited_reads_the_next_message() {
    let chat = Chat::in_room("unsettled-invite", true).await;
    chat.sent("before").await;
    let carol = TestDevice::new(&chat.app.server, CAROL, "CAROL").await;
    let sent = carol.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    chat.members_on_server(&[(BOB, "join"), (CAROL, "invite")]);

    let invited = invite_user_to_room(&chat.app.foreground(), ROOM, CAROL).await;
    assert_eq!(invited, Ok(()));

    let event_id = chat.sent("welcome").await;
    let event = chat.event(&event_id);
    assert_eq!(read_as(&carol, &event).await["content"]["body"], "welcome");
}
