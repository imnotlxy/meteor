//! A running account against the test server, with room requests answered by
//! each test. A test waits on what the timeline publishes, never on time.

mod cost;
mod decryption;
mod dependencies;
mod edit_history;
mod event_source;
mod facts;
mod gaps;
mod global_search;
mod ignoring;
mod lookups;
mod media_page;
mod names;
mod paging;
mod reading;
mod search;
mod search_index;
mod sending;
mod settling_previews;
mod typing;
mod unread_rows;
mod views;
mod window_search;

use super::{Commit, TimelineTarget};
use crate::accounts::Account;
use crate::crypto::test_server::{ALICE, BOB, TestDevice};
use crate::runtime::Session;
use crate::runtime::testing::{App, member, new_room};
use matrix_sdk_crypto::EncryptionSettings;
use meteor_net::testing::Route;
use ruma::{RoomId, events::room::message::RoomMessageEventContent, room_id, serde::Raw};
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};
use tokio::sync::oneshot;

pub(super) const ROOM: &str = "!room:localhost";

pub(super) fn room() -> &'static RoomId {
    room_id!("!room:localhost")
}

pub(super) fn event(id: &str, sender: &str, ts: u64, content: Value) -> Value {
    json!({
        "type": "m.room.message",
        "event_id": id,
        "sender": sender,
        "origin_server_ts": ts,
        "room_id": ROOM,
        "content": content,
    })
}

pub(super) fn text(id: &str, body: &str, ts: u64) -> Value {
    event(id, BOB, ts, json!({ "msgtype": "m.text", "body": body }))
}

pub(super) fn thread_of(root: &str) -> TimelineTarget {
    must(TimelineTarget::parse(ROOM, Some(root), None))
}

pub(super) fn focused_on(event: &str) -> TimelineTarget {
    must(TimelineTarget::parse(ROOM, None, Some(event)))
}

/// The opening of a chat: what the test reads and waits on.
pub(super) struct Chat {
    pub(super) app: App,
    pub(super) account: Arc<Account>,
    pub(super) session: Arc<Session>,
}

impl Chat {
    /// Alice with Bob in a room nothing was said in yet.
    pub(super) async fn start(name: &str, encrypted: bool) -> Self {
        Self::on(App::start(name).await, encrypted).await
    }

    pub(super) async fn on(app: App, encrypted: bool) -> Self {
        let account = app.login("alice").await;
        let Some(session) = account.session() else {
            panic!("the account has no session");
        };
        let members = vec![
            member(ALICE, "join", None),
            member(BOB, "join", Some("Bob")),
        ];
        app.sync_rooms(json!({ ROOM: new_room(members, encrypted) }))
            .await;
        Self {
            app,
            account,
            session,
        }
    }

    pub(super) fn answer(
        &self,
        answer: impl FnMut(&str, &Value) -> Option<Route> + Send + 'static,
    ) {
        self.app.server.state().rooms_api = Some(Box::new(answer));
    }

    pub(super) async fn deliver(&self, room: Value) {
        self.app.sync_rooms(json!({ ROOM: room })).await;
    }

    /// Delivers the events along with the room's receipts, given by event,
    /// and account data.
    pub(super) async fn say_with(
        &self,
        events: Vec<Value>,
        receipts: Value,
        account_data: Vec<Value>,
    ) {
        let extensions = json!({
            "receipts": { "rooms": { ROOM: { "type": "m.receipt", "content": receipts } } },
            "account_data": { "rooms": { ROOM: account_data } },
        });
        let rooms = json!({ ROOM: { "timeline": events } });
        self.app.sync_response(rooms, extensions).await;
    }

    /// Delivers the events as what is newest in the room, without a gap.
    pub(super) async fn say(&self, events: Vec<Value>) {
        self.deliver(json!({ "timeline": events })).await;
    }

    pub(super) async fn open(&self) -> TimelineTarget {
        let target = TimelineTarget::room(room());
        self.open_target(&target).await;
        target
    }

    pub(super) async fn open_target(&self, target: &TimelineTarget) {
        let opened = self.session.timelines.open(target).await;
        assert!(opened.is_ok(), "{opened:?}");
    }

    /// What Dart would read now, oldest first.
    pub(super) fn shown(&self, target: &TimelineTarget) -> Vec<Value> {
        let Some(snapshot) = self.account.timelines().current(&target.key()) else {
            return Vec::new();
        };
        let items = snapshot.items.iter();
        items
            .map(|item| match serde_json::from_slice(&item.encoded) {
                Ok(message) => message,
                Err(error) => panic!("an unreadable item: {error}"),
            })
            .collect()
    }

    pub(super) fn bodies(&self, target: &TimelineTarget) -> Vec<String> {
        let shown = self.shown(target);
        let bodies = shown.iter().map(|message| message["body"].as_str());
        bodies
            .map(|body| body.unwrap_or_default().to_owned())
            .collect()
    }

    pub(super) async fn until_shown(
        &self,
        target: &TimelineTarget,
        condition: impl Fn(&[Value]) -> bool,
    ) {
        self.app
            .heard
            .until(|_| condition(&self.shown(target)))
            .await;
    }

    /// The message the read marker stands before.
    pub(super) fn marked(&self, target: &TimelineTarget) -> Option<Value> {
        let snapshot = self.account.timelines().current(&target.key())?;
        let index = snapshot.read_marker_index?;
        self.shown(target).get(index).cloned()
    }

    pub(super) async fn until_bodies(&self, target: &TimelineTarget, wanted: &[&str]) {
        self.app
            .heard
            .until(|_| self.bodies(target) == wanted)
            .await;
    }

    /// Returns once all that was delivered before has reached the timeline,
    /// as commits are taken in order. Leaves a message in it.
    pub(super) async fn settled(&self, target: &TimelineTarget) {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let number = NEXT.fetch_add(1, Ordering::Relaxed);
        let (id, body) = (format!("$settled{number}"), format!("settled {number}"));
        self.say(vec![text(&id, &body, 1_000_000 + number)]).await;
        self.until_shown(target, |shown| {
            shown.iter().any(|message| message["body"] == *body)
        })
        .await;
        self.all_taken().await;
    }

    /// Returns once all commits handed over so far are dealt with.
    pub(super) async fn all_taken(&self) {
        let (taken, all_taken) = oneshot::channel();
        self.session.timelines.committed(Commit {
            taken: Some(taken),
            ..Commit::default()
        });
        must(all_taken.await);
    }

    pub(super) fn requests_with(&self, text: &str) -> Vec<(String, Value)> {
        let state = self.app.server.state();
        let requests = state.requests.iter();
        requests
            .filter(|(line, _)| line.contains(text))
            .cloned()
            .collect()
    }
}

/// Bob, who writes encrypted messages from a device of his own.
pub(super) struct Writer {
    pub(super) device: TestDevice,
}

impl Writer {
    pub(super) async fn new(chat: &Chat) -> Self {
        Self {
            device: TestDevice::new(&chat.app.server, BOB, "BOBDEVICE").await,
        }
    }

    /// Starts a session, for the first message under it to be read by those
    /// sent its key after.
    pub(super) async fn new_session(&self) {
        let guard = must(self.device.driver.guard().await);
        must(guard.discard_room_key(room()).await);
        must(
            guard
                .share_room_key(room(), std::iter::empty(), EncryptionSettings::default())
                .await,
        );
    }

    /// Returns the event and the session it is in.
    pub(super) async fn encrypted(&self, id: &str, content: Value, ts: u64) -> (Value, String) {
        let content: RoomMessageEventContent = must(serde_json::from_value(content));
        let content = must(serde_json::to_value(content));
        self.encrypted_as(id, "m.room.message", content, ts).await
    }

    /// [`Self::encrypted`] for an event of `event_type`.
    pub(super) async fn encrypted_as(
        &self,
        id: &str,
        event_type: &str,
        content: Value,
        ts: u64,
    ) -> (Value, String) {
        let guard = must(self.device.driver.guard().await);
        let content = must(Raw::new(&content)).cast_unchecked();
        let encrypted = must(
            guard
                .encrypt_room_event_raw(room(), event_type, &content)
                .await,
        );
        let content: Value = must(serde_json::from_str(encrypted.content.json().get()));
        let session = content["session_id"]
            .as_str()
            .unwrap_or_default()
            .to_owned();
        let mut event = event(id, BOB, ts, content);
        event["type"] = json!("m.room.encrypted");
        (event, session)
    }
}

pub(super) fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}
