mod calls;
mod context;
mod inbox;
mod live;
mod settings;
mod waiting;
mod wanted_keys;

use super::{
    ActionOutcome, Mark, NotificationScope, Resolving, Silence, fetch, mark_told, perform_action,
    watch_ring,
};
use crate::accounts::{Account, layout::AccountDir};
use crate::crypto::{
    CryptoDriver, Holder, pause, take_in_for_test,
    test_server::{ALICE, BOB, TestDevice, TestServer, lease_as_another_process, owned_user},
};
use crate::runtime::{
    MatrixRuntime, STATE_DATABASE,
    testing::{
        App, SessionEnder, expired, member, new_room, oauth_metadata, sign_in_with_oauth,
        state_event,
    },
};
use matrix_sdk_crypto::EncryptionSettings;
use meteor_dto::{MessagePreviewData, PushNotificationData, PushNotificationStatus};
use meteor_net::testing::{HeldAnswers, Route};
use meteor_store::Store;
use ruma::{
    OwnedDeviceId,
    events::{
        key::verification::VerificationMethod,
        room::message::{KeyVerificationRequestEventContent, MessageType, RoomMessageEventContent},
    },
    owned_device_id, owned_room_id,
};
use serde_json::{Value, json};
use std::{path::Path, sync::Arc};
use tokio_util::sync::CancellationToken;

const ROOM: &str = "!room:localhost";
const EVENT: &str = "$pushed";
const VIEW_DATABASE: &str = "push-room-view.sqlite3";

fn message(id: &str, sender: &str, body: &str) -> Value {
    json!({
        "type": "m.room.message",
        "sender": sender,
        "event_id": id,
        "origin_server_ts": 10,
        "content": { "msgtype": "m.text", "body": body },
    })
}

fn room_with(timeline: Vec<Value>) -> Value {
    let members = vec![
        member(ALICE, "join", Some("Alice")),
        member(BOB, "join", Some("Bob")),
        state_event("m.room.name", "", json!({ "name": "The room" })),
    ];
    let mut room = new_room(members, false);
    room["timeline"] = json!(timeline);
    room
}

fn push_response(room: Value) -> Value {
    json!({ "rooms": { ROOM: room } })
}

/// An app that signed in and went away again, for what comes after that.
struct Stopped {
    server: TestServer,
    dir: crate::testing::ScratchDir,
    account: AccountDir,
}

async fn signed_in_and_gone(test: &str) -> Stopped {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let dir = account.dir().clone();
    drop(account);
    let (server, app_dir) = app.stop().await;
    Stopped {
        server,
        dir: app_dir,
        account: dir,
    }
}

impl Stopped {
    fn scope(&self) -> NotificationScope {
        scope_of(&self.dir, &self.account)
    }

    async fn fetch(&self) -> PushNotificationData {
        fetch(self.scope(), ROOM, EVENT, Resolving::default(), &|_| None).await
    }

    fn state_database(&self) -> std::path::PathBuf {
        self.account.native().join(STATE_DATABASE)
    }

    fn remove_state_database(&self) {
        let removed = meteor_store::remove_database(&self.state_database());
        assert!(removed.is_ok(), "{removed:?}");
    }
}

fn scope_of(app_dir: &Path, account: &AccountDir) -> NotificationScope {
    NotificationScope {
        app_dir: app_dir.to_path_buf(),
        account_id: account.id().map(str::to_owned),
    }
}

fn body_of(data: &PushNotificationData) -> Option<&str> {
    match data.preview.as_ref()? {
        MessagePreviewData::Text { body, .. } => Some(body),
        _ => None,
    }
}

fn assert_status(data: &PushNotificationData, status: PushNotificationStatus) {
    let found = serde_json::to_value(data);
    assert!(data.status == status, "{found:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_process_of_its_own_resolves_the_push_with_one_sync() {
    let gone = signed_in_and_gone("notify-plain").await;
    let room = room_with(vec![message(EVENT, BOB, "hello")]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::Event);
    assert_eq!(body_of(&data), Some("hello"));
    assert_eq!(data.room_name.as_deref(), Some("The room"));
    assert_eq!(data.sender_id.as_deref(), Some(BOB));
    assert_eq!(data.sender_name.as_deref(), Some("Bob"));
    assert_eq!(data.timestamp_millis, Some(10));
    assert!(!data.is_mention);
    assert!(!gone.account.path().join(VIEW_DATABASE).exists());
    assert_eq!(gone.account.card().unread.unread_count, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_same_push_again_counts_once_and_is_told_of_once() {
    let gone = signed_in_and_gone("notify-again").await;
    for _ in 0..2 {
        let room = room_with(vec![message(EVENT, BOB, "hello")]);
        gone.server
            .state()
            .push_room_responses
            .push_back(push_response(room));
    }

    let first = gone.fetch().await;
    let again = gone.fetch().await;

    assert_status(&first, PushNotificationStatus::Event);
    assert_status(&again, PushNotificationStatus::Event);
    assert_eq!(gone.account.card().unread.unread_count, 1);
    let told = [
        mark_told(&gone.scope(), ROOM, EVENT).ok(),
        mark_told(&gone.scope(), ROOM, EVENT).ok(),
    ];
    assert_eq!(told, [Some(Some(Mark::First)), Some(Some(Mark::Again))]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_push_that_cannot_be_marked_counts_still() {
    let gone = signed_in_and_gone("notify-count-unmarked").await;
    let blocked = std::fs::write(gone.account.path().join(super::COUNTED_DIR), "");
    assert!(blocked.is_ok(), "{blocked:?}");
    let room = room_with(vec![message(EVENT, BOB, "hello")]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::Event);
    assert_eq!(gone.account.card().unread.unread_count, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_that_signed_out_marks_nothing() {
    let gone = signed_in_and_gone("notify-told-signed-out").await;
    let scope = NotificationScope {
        app_dir: gone.dir.to_path_buf(),
        account_id: Some("@someone:else".to_owned()),
    };

    let told = mark_told(&scope, ROOM, EVENT);

    assert!(matches!(told, Ok(None)), "{told:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_push_needs_no_state_database_and_leaves_none_behind() {
    let gone = signed_in_and_gone("notify-no-state").await;
    gone.remove_state_database();
    let room = room_with(vec![message(EVENT, BOB, "before the first start")]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));

    let data = gone.fetch().await;

    assert_eq!(body_of(&data), Some("before the first start"));
    assert!(!gone.state_database().exists());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_older_than_the_sync_comes_from_the_server_with_its_sender() {
    let gone = signed_in_and_gone("notify-old-event").await;
    let members = vec![member(ALICE, "join", Some("Alice"))];
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(new_room(members, false)));
    gone.server.state().rooms_api = Some(Box::new(|line, _| {
        if line.contains("/event/") {
            return Some(Route::ok(message(EVENT, BOB, "from long ago")));
        }
        line.contains("/state/m.room.member/")
            .then(|| Route::ok(json!({ "membership": "join", "displayname": "Old Bob" })))
    }));

    let data = gone.fetch().await;

    assert_eq!(body_of(&data), Some("from long ago"));
    assert_eq!(data.sender_name.as_deref(), Some("Old Bob"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_the_server_does_not_have_is_not_found() {
    let gone = signed_in_and_gone("notify-gone-event").await;
    gone.server.state().rooms_api = Some(Box::new(|line, _| {
        line.contains("/event/").then(|| {
            Route::with_status(
                "404 Not Found",
                json!({ "errcode": "M_NOT_FOUND", "error": "no such event" }),
            )
        })
    }));

    assert_status(&gone.fetch().await, PushNotificationStatus::NotFound);
    assert_eq!(gone.account.card().unread.unread_count, 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_shows_who_invited() {
    let gone = signed_in_and_gone("notify-invite").await;
    let invite = json!({
        "invite_state": [
            { "type": "m.room.name", "state_key": "", "sender": BOB,
              "content": { "name": "Come in" } },
            { "type": "m.room.member", "state_key": BOB, "sender": BOB,
              "content": { "membership": "join", "displayname": "Bob" } },
            { "type": "m.room.member", "state_key": ALICE, "sender": BOB,
              "content": { "membership": "invite" } },
        ],
    });
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(invite));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::Event);
    assert!(matches!(data.preview, Some(MessagePreviewData::Invitation)));
    assert_eq!(data.sender_id.as_deref(), Some(BOB));
    assert!(data.is_noisy);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_event_shows_nothing() {
    let gone = signed_in_and_gone("notify-redacted").await;
    let mut event = message(EVENT, BOB, "gone");
    event["unsigned"] = json!({ "redacted_because": { "type": "m.room.redaction" } });
    let room = room_with(vec![event]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));

    assert_status(&gone.fetch().await, PushNotificationStatus::Redacted);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_of_an_ignored_user_shows_nothing() {
    let gone = signed_in_and_gone("notify-ignored").await;
    let mut response = push_response(room_with(vec![message(EVENT, BOB, "psst")]));
    response["extensions"] = json!({ "account_data": { "global": [{
        "type": "m.ignored_user_list",
        "content": { "ignored_users": { BOB: {} } },
    }] } });
    gone.server.state().push_room_responses.push_back(response);

    assert_status(&gone.fetch().await, PushNotificationStatus::FilteredOut);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_rules_of_the_account_decide_what_notifies_and_how() {
    let gone = signed_in_and_gone("notify-rules").await;
    let mention = message(EVENT, BOB, "hi");
    let mut mention = mention;
    mention["content"]["m.mentions"] = json!({ "user_ids": [ALICE] });
    let response = push_response(room_with(vec![mention]));
    gone.server.state().push_room_responses.push_back(response);

    let data = gone.fetch().await;

    assert!(data.is_mention);
    assert!(data.is_noisy);
    assert_eq!(gone.account.card().unread.unread_mentions_count, 1);

    let mut muted = push_response(room_with(vec![message(EVENT, BOB, "hi")]));
    muted["extensions"] = json!({ "account_data": { "global": [{
        "type": "m.push_rules",
        "content": { "global": { "room": [{
            "rule_id": ROOM, "default": false, "enabled": true, "actions": [],
        }] } },
    }] } });
    gone.server.state().push_room_responses.push_back(muted);

    assert_status(&gone.fetch().await, PushNotificationStatus::FilteredOut);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_type_the_settings_hide_shows_nothing() {
    let gone = signed_in_and_gone("notify-hidden").await;
    let written = std::fs::write(
        gone.dir.join("settings.json"),
        r#"{"hideUnknownEvents":true}"#,
    );
    assert!(written.is_ok(), "{written:?}");
    let mut event = message(EVENT, BOB, "strange");
    event["content"]["msgtype"] = json!("org.example.custom");
    let room = room_with(vec![event]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));

    assert_status(&gone.fetch().await, PushNotificationStatus::FilteredOut);
}

/// The timeline and the room list show nothing of a verification request:
/// the request itself is what the app tells of. Its body only says that the
/// client can't verify, for clients that can't.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_verification_request_shows_nothing() {
    let gone = signed_in_and_gone("notify-verification").await;
    let mut event = message(
        EVENT,
        BOB,
        "Bob wants to verify, which your client can't do.",
    );
    event["content"]["msgtype"] = json!("m.key.verification.request");
    event["content"]["from_device"] = json!("BOBDEVICE");
    event["content"]["methods"] = json!(["m.sas.v1"]);
    event["content"]["to"] = json!(ALICE);
    let room = room_with(vec![event]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));

    assert_status(&gone.fetch().await, PushNotificationStatus::FilteredOut);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_shows_without_the_quote_it_starts_with() {
    let gone = signed_in_and_gone("notify-reply").await;
    let mut event = message(EVENT, BOB, "> <@alice:localhost> earlier\n\nlater");
    event["content"]["m.relates_to"] = json!({ "m.in_reply_to": { "event_id": "$earlier" } });
    let room = room_with(vec![event]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::Event);
    assert_eq!(body_of(&data), Some("later"));
}

/// A reply need not start with the quote older clients put there.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_keeps_a_first_line_that_quotes_no_user() {
    let gone = signed_in_and_gone("notify-reply-own-quote").await;
    let mut event = message(EVENT, BOB, "> <button> is the tag I mean\nkeep this line");
    event["content"]["m.relates_to"] = json!({ "m.in_reply_to": { "event_id": "$q" } });
    let room = room_with(vec![event]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::Event);
    assert_eq!(
        body_of(&data),
        Some("> <button> is the tag I mean keep this line")
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failing_sync_fails_the_push() {
    let gone = signed_in_and_gone("notify-failed").await;
    let answer = Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" }));
    gone.server.state().failures.push(("/sync", answer));

    assert_status(&gone.fetch().await, PushNotificationStatus::Failed);
    assert!(!gone.account.path().join(VIEW_DATABASE).exists());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_push_for_an_account_whose_session_ended_shows_nothing_and_asks_nobody() {
    let gone = signed_in_and_gone("notify-session-ended").await;
    let marked = gone.account.set_session_ended();
    assert!(marked.is_ok(), "{marked:?}");
    let room = room_with(vec![message(EVENT, BOB, "hello")]);
    gone.server
        .state()
        .push_room_responses
        .push_back(push_response(room));
    let asked_before = gone.server.requests.lines();
    let unnamed = NotificationScope {
        app_dir: gone.dir.to_path_buf(),
        account_id: None,
    };

    let named = gone.fetch().await;
    let by_the_only_account = fetch(unnamed, ROOM, EVENT, Resolving::default(), &|_| None).await;

    assert_status(&named, PushNotificationStatus::FilteredOut);
    assert_status(&by_the_only_account, PushNotificationStatus::FilteredOut);
    assert_eq!(gone.server.requests.lines(), asked_before);
    assert_eq!(gone.account.card().unread.unread_count, 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_push_for_an_account_that_is_gone_shows_nothing() {
    let gone = signed_in_and_gone("notify-other-account").await;
    let scope = NotificationScope {
        app_dir: gone.dir.to_path_buf(),
        account_id: Some("not-here".to_owned()),
    };

    let data = fetch(scope, ROOM, EVENT, Resolving::default(), &|_| None).await;

    assert_status(&data, PushNotificationStatus::FilteredOut);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn malformed_ids_fail_the_push() {
    let gone = signed_in_and_gone("notify-malformed").await;

    let data = fetch(
        gone.scope(),
        "not a room",
        EVENT,
        Resolving::default(),
        &|_| None,
    )
    .await;

    assert_status(&data, PushNotificationStatus::Failed);
}

/// Who sends encrypted messages to the account of a [`Stopped`].
struct Sender {
    device: TestDevice,
}

impl Sender {
    async fn of(gone: &Stopped) -> Self {
        let device = TestDevice::new(&gone.server, BOB, "BOB").await;
        let sent = device.outgoing.send_pending().await;
        assert!(sent.is_ok(), "{sent:?}");
        Self { device }
    }

    async fn share_key(&self) {
        self.device.send_room_key(ALICE, &room_id()).await;
    }

    /// Starts a session whose key the account never gets.
    async fn share_key_with_nobody(&self) {
        let guard = self.device.driver.guard().await;
        let shared = match &guard {
            Ok(guard) => {
                guard
                    .share_room_key(
                        &room_id(),
                        std::iter::empty(),
                        EncryptionSettings::default(),
                    )
                    .await
            }
            Err(error) => panic!("{error}"),
        };
        assert!(shared.is_ok(), "{shared:?}");
    }

    /// The event of `body`, as a sync brings it.
    async fn encrypted(&self, body: &str) -> Value {
        self.encrypted_message(RoomMessageEventContent::text_plain(body))
            .await
    }

    /// `event` as a sync brings it encrypted: of its type, with its content.
    async fn encrypted_as(&self, event: &Value) -> Value {
        let guard = match self.device.driver.guard().await {
            Ok(guard) => guard,
            Err(error) => panic!("{error}"),
        };
        let event_type = event["type"].as_str().unwrap_or_default();
        let content = match ruma::serde::Raw::new(&event["content"]) {
            Ok(content) => content.cast_unchecked(),
            Err(error) => panic!("{error}"),
        };
        let encrypted = guard
            .encrypt_room_event_raw(&room_id(), event_type, &content)
            .await;
        let encrypted = match encrypted {
            Ok(encrypted) => encrypted,
            Err(error) => panic!("{error}"),
        };
        let content: Result<Value, _> = serde_json::from_str(encrypted.content.json().get());
        match content {
            Ok(content) => json!({
                "type": "m.room.encrypted",
                "sender": BOB,
                "event_id": EVENT,
                "origin_server_ts": event["origin_server_ts"],
                "content": content,
            }),
            Err(error) => panic!("{error}"),
        }
    }

    async fn encrypted_message(&self, content: RoomMessageEventContent) -> Value {
        let guard = match self.device.driver.guard().await {
            Ok(guard) => guard,
            Err(error) => panic!("{error}"),
        };
        let encrypted = guard.encrypt_room_event(&room_id(), content).await;
        let encrypted = match encrypted {
            Ok(encrypted) => encrypted,
            Err(error) => panic!("{error}"),
        };
        let content: Result<Value, _> = serde_json::from_str(encrypted.content.json().get());
        match content {
            Ok(content) => json!({
                "type": "m.room.encrypted",
                "sender": BOB,
                "event_id": EVENT,
                "origin_server_ts": 10,
                "content": content,
            }),
            Err(error) => panic!("{error}"),
        }
    }
}

fn room_id() -> ruma::OwnedRoomId {
    owned_room_id!("!room:localhost")
}

fn encrypted_room(timeline: Vec<Value>) -> Value {
    let members = vec![
        member(ALICE, "join", Some("Alice")),
        member(BOB, "join", Some("Bob")),
    ];
    let mut room = new_room(members, true);
    room["timeline"] = json!(timeline);
    room
}

/// Signed in far enough for others to encrypt to the device.
async fn device_up_and_gone(test: &str) -> (Stopped, OwnedDeviceId) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let device = own_device(&account);
    if let Some(session) = account.session() {
        session.sync.encryption_set_up_tried().await;
    }
    let dir = account.dir().clone();
    drop(account);
    let (server, app_dir) = app.stop().await;
    let gone = Stopped {
        server,
        dir: app_dir,
        account: dir,
    };
    (gone, device)
}

fn own_device(account: &Account) -> OwnedDeviceId {
    match account.session() {
        Some(session) => session.crypto.machine().device_id().to_owned(),
        None => panic!("the account has no session"),
    }
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_key_waiting_on_the_server_is_taken_in_for_the_push() {
    let (gone, device) = device_up_and_gone("notify-key").await;
    let sender = Sender::of(&gone).await;
    sender.share_key().await;
    let event = sender.encrypted("secret").await;
    let response = push_response(encrypted_room(vec![event]));
    gone.server.state().push_room_responses.push_back(response);
    assert_eq!(gone.server.state().inbox(ALICE, device.as_str()).len(), 1);

    let data = gone.fetch().await;

    assert_eq!(body_of(&data), Some("secret"));
    let connections = gone.server.state().connections.clone();
    assert!(
        connections.iter().any(|name| name == "meteor-nse"),
        "{connections:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_message_whose_key_never_comes_still_notifies() {
    let (gone, _) = device_up_and_gone("notify-no-key").await;
    let sender = Sender::of(&gone).await;
    sender.share_key_with_nobody().await;
    let event = sender.encrypted("unreadable").await;
    let response = push_response(encrypted_room(vec![event]));
    gone.server.state().push_room_responses.push_back(response);

    let data = gone.fetch().await;

    assert_status(&data, PushNotificationStatus::Event);
    assert!(matches!(data.preview, Some(MessagePreviewData::Encrypted)));
    assert!(data.awaiting_key);
}

/// What Android goes through for a request whose key comes after it: the
/// first look can only tell of something encrypted, which the second one,
/// with the key, has to say shows nothing after all.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_verification_request_whose_key_comes_later_shows_nothing_once_read() {
    let (gone, _) = device_up_and_gone("notify-late-verification").await;
    let sender = Sender::of(&gone).await;
    sender.share_key().await;
    let request = KeyVerificationRequestEventContent::new(
        "Bob wants to verify, which your client can't do.".to_owned(),
        vec![VerificationMethod::SasV1],
        owned_device_id!("BOB"),
        owned_user(ALICE),
    );
    let content = RoomMessageEventContent::new(MessageType::VerificationRequest(request));
    let event = sender.encrypted_message(content).await;
    let response = push_response(encrypted_room(vec![event]));
    for _ in 0..2 {
        let response = response.clone();
        gone.server.state().push_room_responses.push_back(response);
    }

    gone.server.state().to_device_limit = Some(0);
    let before_the_key = gone.fetch().await;
    assert_status(&before_the_key, PushNotificationStatus::Event);
    assert!(matches!(
        before_the_key.preview,
        Some(MessagePreviewData::Encrypted)
    ));
    assert!(before_the_key.awaiting_key);

    gone.server.state().to_device_limit = None;
    let waiting = Resolving {
        waits_for_key: true,
        ..Resolving::default()
    };
    let with_the_key = fetch(gone.scope(), ROOM, EVENT, waiting, &|_| None).await;
    assert_status(&with_the_key, PushNotificationStatus::FilteredOut);
    assert!(!with_the_key.awaiting_key);
}

/// The store's other user, standing for a main app in another process: it
/// holds the lease round after round, and the key it gets is the one a push
/// looks for.
#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_key_the_main_app_saves_under_its_lease_reaches_the_push() {
    let (gone, device) = device_up_and_gone("notify-main-holds").await;
    let sender = Sender::of(&gone).await;
    sender.share_key().await;
    let event = sender.encrypted("through the store").await;
    let response = push_response(encrypted_room(vec![event]));
    for _ in 0..2 {
        let response = response.clone();
        gone.server.state().push_room_responses.push_back(response);
    }
    let user = owned_user(ALICE);
    let main = CryptoDriver::open(&gone.account.store(), user, device, Holder::MainApp).await;
    let main = match main {
        Ok(main) => main,
        Err(error) => panic!("{error}"),
    };
    let held = main.guard().await;
    assert!(held.is_ok());

    let scope = gone.scope();
    let synced = gone.server.requests.hold("/sync");
    let waiting = Resolving {
        waits_for_key: true,
        ..Resolving::default()
    };
    let fetching = tokio::spawn(async move { fetch(scope, ROOM, EVENT, waiting, &|_| None).await });
    synced.until_arrived().await;
    synced.release();
    let inbox = {
        let state = gone.server.state();
        let net_device = main.machine().device_id().to_owned();
        state.inbox(ALICE, net_device.as_str())
    };
    let to_device: Vec<_> = inbox
        .into_iter()
        .filter_map(|event| serde_json::from_value(event).ok())
        .collect();
    take_in_for_test(&main, to_device).await;

    let data = match fetching.await {
        Ok(data) => data,
        Err(error) => panic!("{error}"),
    };
    assert_eq!(body_of(&data), Some("through the store"));
    let connections = gone.server.state().connections.clone();
    assert!(
        !connections.iter().any(|name| name == "meteor-nse"),
        "{connections:?}"
    );
    drop(held);
    main.close().await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn pushes_of_one_account_at_the_same_time_take_turns() {
    let gone = signed_in_and_gone("notify-turns").await;
    for _ in 0..2 {
        let room = room_with(vec![message(EVENT, BOB, "at once")]);
        gone.server
            .state()
            .push_room_responses
            .push_back(push_response(room));
    }

    let (first, second) = tokio::join!(gone.fetch(), gone.fetch());

    assert_eq!(body_of(&first), Some("at once"));
    assert_eq!(body_of(&second), Some("at once"));
}

async fn app_in_room(test: &str, timeline: Vec<Value>) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let mut room = room_with(Vec::new());
    room["timeline"] = json!(timeline);
    app.sync_rooms(json!({ ROOM: room })).await;
    (app, account)
}

fn scope_of_app(app: &App, account: &Account) -> NotificationScope {
    scope_of(&app.dir, account.dir())
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_running_session_resolves_its_own_pushes() {
    let (app, account) = app_in_room("notify-session", vec![message(EVENT, BOB, "known")]).await;
    let running = account.clone();

    let data = fetch(
        scope_of_app(&app, &account),
        ROOM,
        EVENT,
        Resolving::default(),
        &|_| Some(running.clone()),
    )
    .await;

    assert_eq!(body_of(&data), Some("known"));
    assert_eq!(data.sender_name.as_deref(), Some("Bob"));
    assert!(
        !app.server
            .state()
            .connections
            .iter()
            .any(|name| name == "meteor-nse")
    );
    assert_eq!(app.server.requests.count("/event/"), 0);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_session_asks_the_server_for_an_event_sync_has_not_brought() {
    let (app, account) = app_in_room("notify-session-fetch", Vec::new()).await;
    app.server.state().rooms_api = Some(Box::new(|line, _| {
        line.contains("/event/")
            .then(|| Route::ok(message(EVENT, BOB, "just sent")))
    }));
    let running = account.clone();

    let data = fetch(
        scope_of_app(&app, &account),
        ROOM,
        EVENT,
        Resolving::default(),
        &|_| Some(running.clone()),
    )
    .await;

    assert_eq!(body_of(&data), Some("just sent"));
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_room_the_session_does_not_know_is_not_found() {
    let (app, account) = app_in_room("notify-session-unknown", Vec::new()).await;
    let running = account.clone();
    let scope = scope_of_app(&app, &account);

    let data = fetch(
        scope,
        "!other:localhost",
        EVENT,
        Resolving::default(),
        &|_| Some(running.clone()),
    )
    .await;

    assert_status(&data, PushNotificationStatus::NotFound);
}

fn read_marker_requests(server: &TestServer) -> Vec<Value> {
    let state = server.state();
    let requests = state.requests.iter();
    requests
        .filter(|(line, _)| line.contains("/read_markers"))
        .map(|(_, body)| body.clone())
        .collect()
}

async fn reply_in_running_app(app: &App, account: &Arc<Account>) -> ActionOutcome {
    let running = account.clone();
    perform_action(
        scope_of_app(app, account),
        ROOM,
        Some(EVENT),
        Some("on my way".to_owned()),
        CancellationToken::new(),
        &|_| Some(running.clone()),
    )
    .await
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_reply_goes_through_the_running_session_and_reads_the_room() {
    let (app, account) = app_in_room("notify-reply", vec![message(EVENT, BOB, "there?")]).await;

    let outcome = reply_in_running_app(&app, &account).await;

    assert_eq!(outcome, ActionOutcome::Done);
    let sent = app.server.state().room_events.clone();
    assert!(
        sent.iter()
            .any(|event| event.content["body"] == "on my way"),
        "{sent:?}"
    );
    let marks = read_marker_requests(&app.server);
    assert_eq!(
        marks,
        vec![json!({ "m.fully_read": EVENT, "m.read": EVENT })]
    );
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_private_receipt_setting_keeps_the_receipt_private() {
    let (app, account) = app_in_room("notify-private", vec![message(EVENT, BOB, "psst")]).await;
    account.settings().set_send_read_receipts(false);
    let running = account.clone();

    let outcome = perform_action(
        scope_of_app(&app, &account),
        ROOM,
        Some(EVENT),
        None,
        CancellationToken::new(),
        &|_| Some(running.clone()),
    )
    .await;

    assert_eq!(outcome, ActionOutcome::Done);
    let marks = read_marker_requests(&app.server);
    assert_eq!(
        marks,
        vec![json!({ "m.fully_read": EVENT, "m.read.private": EVENT })]
    );
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn an_action_for_an_account_that_is_gone_gives_up_on_the_reply() {
    let gone = signed_in_and_gone("notify-action-gone").await;
    let scope = NotificationScope {
        app_dir: gone.dir.to_path_buf(),
        account_id: Some("not-here".to_owned()),
    };

    let outcome = perform_action(
        scope,
        ROOM,
        None,
        Some("hello?".to_owned()),
        CancellationToken::new(),
        &|_| None,
    )
    .await;

    assert_eq!(outcome, ActionOutcome::ReplyNotSent);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_malformed_room_id_gives_up_on_the_reply() {
    let gone = signed_in_and_gone("notify-action-malformed").await;

    let replied = perform_action(
        gone.scope(),
        "nope",
        None,
        Some("?".to_owned()),
        CancellationToken::new(),
        &|_| None,
    )
    .await;
    let read = perform_action(
        gone.scope(),
        "nope",
        Some(EVENT),
        None,
        CancellationToken::new(),
        &|_| None,
    )
    .await;

    assert_eq!(replied, ActionOutcome::ReplyNotSent);
    assert_eq!(read, ActionOutcome::Done);
}

async fn stopped_in_room(test: &str) -> Stopped {
    let (app, account) = app_in_room(test, vec![message(EVENT, BOB, "there?")]).await;
    let dir = account.dir().clone();
    drop(account);
    let (server, app_dir) = app.stop().await;
    Stopped {
        server,
        dir: app_dir,
        account: dir,
    }
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_process_of_its_own_sends_the_reply_through_the_queue() {
    let gone = stopped_in_room("notify-standalone-reply").await;

    let outcome = perform_action(
        gone.scope(),
        ROOM,
        Some(EVENT),
        Some("from the shade".to_owned()),
        CancellationToken::new(),
        &|_| None,
    )
    .await;

    assert_eq!(outcome, ActionOutcome::Done);
    let sent = gone.server.state().room_events.clone();
    assert!(
        sent.iter()
            .any(|event| event.content["body"] == "from the shade"),
        "{sent:?}"
    );
    assert_eq!(read_marker_requests(&gone.server).len(), 1);
}

async fn pending_read_of(gone: &Stopped) -> Option<meteor_store::PendingReadRow> {
    let store = Store::open(gone.state_database()).await;
    let store = match store {
        Ok(store) => store,
        Err(error) => panic!("{error}"),
    };
    let room = room_id();
    let read = store.read(move |tx| tx.pending_read(&room)).await;
    let closed = store.close().await;
    assert!(closed.is_ok(), "{closed:?}");
    match read {
        Ok(read) => read,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_read_the_server_refused_stays_stored_for_the_app() {
    let gone = stopped_in_room("notify-durable-read").await;
    let refusal = Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" }));
    gone.server
        .state()
        .failures
        .push(("/read_markers", refusal));

    let outcome = perform_action(
        gone.scope(),
        ROOM,
        Some(EVENT),
        None,
        CancellationToken::new(),
        &|_| None,
    )
    .await;

    assert_eq!(outcome, ActionOutcome::Done);
    let read = pending_read_of(&gone).await;
    assert!(
        read.as_ref().is_some_and(|read| read.sets_fully_read),
        "{read:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_app_starting_up_takes_over_from_an_action_and_sends_its_reply() {
    let gone = stopped_in_room("notify-call-off").await;
    let sending = gone.server.requests.hold("/send/");
    let scope = gone.scope();
    let action = tokio::spawn(async move {
        let reply = Some("in a moment".to_owned());
        perform_action(scope, ROOM, None, reply, CancellationToken::new(), &|_| {
            None
        })
        .await
    });
    sending.until_arrived().await;

    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(gone.server, gone.dir, runtime, ender).await;

    let outcome = action.await;
    assert!(
        matches!(outcome, Ok(ActionOutcome::Deferred)),
        "{outcome:?}"
    );
    let running = app.foreground();
    assert!(running.session().is_some());
    sending.release();
    while !app
        .server
        .state()
        .room_events
        .iter()
        .any(|event| event.content["body"] == "in a moment")
    {
        tokio::task::yield_now().await;
    }
    drop(running);
    app.stop().await;
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn the_app_starting_up_takes_over_from_an_action_waiting_for_the_crypto_lease() {
    let gone = stopped_in_room("notify-call-off-lease").await;
    lease_as_another_process(&gone.account.store(), 600_000).await;
    let refused = pause::arm("crypto.lease.refused");
    let scope = gone.scope();
    let action = tokio::spawn(async move {
        let reply = Some("in a moment".to_owned());
        perform_action(scope, ROOM, None, reply, CancellationToken::new(), &|_| {
            None
        })
        .await
    });
    refused.until_arrived().await;

    let store = gone.account.store();
    let starting = tokio::spawn(async move {
        let ender = SessionEnder::default();
        let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
        App::on(gone.server, gone.dir, runtime, ender).await
    });
    let outcome = action.await;

    assert!(
        matches!(outcome, Ok(ActionOutcome::Deferred)),
        "{outcome:?}"
    );
    // The app waits for the lease in turn, until the other process lets it lapse.
    lease_as_another_process(&store, 1).await;
    match starting.await {
        Ok(app) => drop(app.stop().await),
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn a_key_the_session_gets_while_the_push_waits_decrypts_it() {
    let (app, account) = app_in_room("notify-session-key", Vec::new()).await;
    if let Some(session) = account.session() {
        session.sync.encryption_set_up_tried().await;
    }
    let sender = TestDevice::new(&app.server, BOB, "BOB").await;
    let sent = sender.outgoing.send_pending().await;
    assert!(sent.is_ok(), "{sent:?}");
    let sender = Sender { device: sender };
    app.server.state().to_device_limit = Some(0);
    sender.share_key().await;
    let event = sender.encrypted("just in time").await;
    app.server.state().rooms_api = Some(Box::new(move |line, _| {
        line.contains("/event/").then(|| Route::ok(event.clone()))
    }));
    let fetched = app.server.requests.hold("/event/");
    let running = account.clone();
    let scope = scope_of_app(&app, &account);
    let waiting = Resolving {
        waits_for_key: true,
        ..Resolving::default()
    };
    let fetching = tokio::spawn(async move {
        fetch(scope, ROOM, EVENT, waiting, &|_| Some(running.clone())).await
    });
    fetched.until_arrived().await;
    fetched.release();

    app.server.state().to_device_limit = None;

    let data = match fetching.await {
        Ok(data) => data,
        Err(error) => panic!("{error}"),
    };
    assert_eq!(body_of(&data), Some("just in time"));
}

/// The extension's time running out calls the look off, and the process
/// may end right after: an answer that is still to come is lost, and servers
/// that take a refresh token only once, like continuwuity, turn down the one
/// that went out when the next process tries it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_push_called_off_waits_for_the_answer_to_a_token_that_went_out() {
    let gone = signed_in_and_gone("notify-refresh").await;
    let session_file = gone.account.path().join("meteor_session.json");
    let access_token = sign_in_with_oauth(&session_file);
    let held = HeldAnswers::default();
    {
        let (holding, base) = (held.clone(), gone.server.url.clone());
        let mut state = gone.server.state();
        state.failures.push(("/sync", expired()));
        state.rooms_api = Some(Box::new(move |line, _| {
            if line.contains("auth_metadata") {
                return Some(Route::ok(oauth_metadata(&base)));
            }
            line.contains("/oauth2/token").then(|| {
                Route::ok(json!({
                    "access_token": access_token,
                    "token_type": "Bearer",
                    "refresh_token": "the next one",
                    "expires_in": 60,
                }))
                .held_by(&holding)
            })
        }));
    }
    let resolving = Resolving::default();
    let calling_off = resolving.cancel.clone();
    let fetching = fetch(gone.scope(), ROOM, EVENT, resolving, &|_| None);
    let called_off = async {
        held.until_arrived().await;
        let opened = crate::testing::scope::part::<super::standalone::OpenedTasks>().last();
        let Some(ending) = opened else {
            panic!("the push opened no account");
        };
        calling_off.cancel();
        // Too late for a refresh that the end drops.
        ending.cancelled().await;
        held.release();
    };

    let (data, ()) = tokio::join!(fetching, called_off);

    let session = std::fs::read_to_string(&session_file);
    assert!(session.is_ok_and(|session| session.contains("the next one")));
    assert_status(&data, PushNotificationStatus::Failed);
}
