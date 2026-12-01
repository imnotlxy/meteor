//! Rooms fed through real sliding sync connections: every response in these
//! tests goes through a tape, so it is parsed, scoped and committed as the
//! real thing.

mod accepted;
mod agreement;
mod backfill;
mod cost;
mod golden;
mod incremental;
mod interleaved;
mod left_elsewhere;
mod list;
mod media_previews;
mod preview;
mod publish;
mod reaction_preview;
mod redacted_copies;
mod repeated_keys;
mod state;
mod sticky;
mod tape;
mod unread;

use super::{RoomListChange, RoomRules, RoomsModel};
use crate::testing::scratch_dir;
use meteor_store::{Store, StoreError};
use meteor_sync::{
    SyncBatch,
    tape::{ReplayStep, Tape, TapeConnection, TapeEntry},
};
use ruma::{
    MilliSecondsSinceUnixEpoch, OwnedRoomId, OwnedUserId, RoomId, owned_user_id, serde::Raw, uint,
};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    path::Path,
    sync::{Arc, Mutex},
};

pub(super) type TestResult = Result<(), Box<dyn std::error::Error>>;

pub(super) const ME: &str = "@me:localhost";
pub(super) const BOB: &str = "@bob:localhost";
pub(super) const ROOM: &str = "!room:localhost";

/// Responses in these tests all come in at the same time, as what the time
/// decides would otherwise differ from one run to the next.
pub(super) fn received_at() -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(uint!(9_000))
}

pub(super) fn me() -> OwnedUserId {
    owned_user_id!("@me:localhost")
}

pub(super) fn room_id(room: &str) -> OwnedRoomId {
    match RoomId::parse(room) {
        Ok(room_id) => room_id,
        Err(error) => panic!("{error:?}"),
    }
}

pub(super) fn rules() -> Arc<RoomRules> {
    Arc::new(RoomRules::new(true, |draft| {
        String::from_utf8(draft.to_vec()).ok()
    }))
}

/// One account's rooms, on a tape that grows with each response.
pub(super) struct Fixture {
    dir: Box<dyn AsRef<Path> + Send + Sync>,
    pub(super) store: Arc<Store>,
    pub(super) model: Arc<RoomsModel>,
    tape: Mutex<Tape>,
    pos: Mutex<u32>,
}

impl Fixture {
    pub(super) async fn new(name: &str) -> Result<Self, Box<dyn std::error::Error>> {
        Self::for_user(name, me()).await
    }

    pub(super) async fn for_user(
        name: &str,
        user_id: OwnedUserId,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let dir = Box::new(scratch_dir(name));
        let store = Arc::new(Store::open(dir.join("meteor.sqlite3")).await?);
        let model = Arc::new(RoomsModel::open(store.clone(), user_id.clone(), rules()).await?);
        Ok(Self {
            dir,
            store,
            model,
            tape: Mutex::new(Tape::new(TapeConnection::Rooms { user_id }, None)),
            pos: Mutex::new(0),
        })
    }

    /// The account after a restart: same database, nothing kept in memory.
    pub(super) async fn reopened(self) -> Result<Self, Box<dyn std::error::Error>> {
        self.reopened_with(rules()).await
    }

    /// [`Self::reopened`] with other settings of what shows.
    pub(super) async fn reopened_with(
        self,
        rules: Arc<RoomRules>,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let Self {
            dir,
            store,
            model,
            tape,
            pos,
        } = self;
        drop(model);
        let store = Arc::into_inner(store).ok_or("the store is still in use")?;
        store.close().await?;
        let path = dir.as_ref().as_ref().join("meteor.sqlite3");
        let store = Arc::new(Store::open(path).await?);
        let model = Arc::new(RoomsModel::open(store.clone(), me(), rules).await?);
        Ok(Self {
            dir,
            store,
            model,
            tape,
            pos,
        })
    }

    fn next_batch(&self, mut body: Value) -> Result<SyncBatch, Box<dyn std::error::Error>> {
        let mut pos = self.pos.lock().map_err(|_| "poisoned")?;
        *pos += 1;
        body["pos"] = json!(pos.to_string());
        if body.get("lists").is_none() {
            body["lists"] = json!({ "all_rooms": { "count": 1 } });
        }
        let mut tape = self.tape.lock().map_err(|_| "poisoned")?;
        tape.entries.push(TapeEntry::Request {
            to_device_since: None,
            quiet_for_ms: 0,
            sent: None,
        });
        tape.entries.push(TapeEntry::Response { body });
        tape.entries.push(TapeEntry::Commit);
        let last = tape
            .replay()?
            .into_iter()
            .rev()
            .find_map(|step| match step {
                ReplayStep::Batch(batch) => Some(batch),
                _ => None,
            })
            .ok_or("the tape gave no batch")?;
        Ok(*last)
    }

    /// Takes a response body, without its `pos`.
    pub(super) async fn sync(
        &self,
        body: Value,
    ) -> Result<super::ApplyOutcome, Box<dyn std::error::Error>> {
        self.sync_received_at(body, received_at()).await
    }

    pub(super) async fn sync_received_at(
        &self,
        body: Value,
        received_at: MilliSecondsSinceUnixEpoch,
    ) -> Result<super::ApplyOutcome, Box<dyn std::error::Error>> {
        let batch = self.next_batch(body)?;
        Ok(self.model.apply(Arc::new(batch), received_at).await?)
    }

    pub(super) async fn sync_room(
        &self,
        room: &str,
        entry: Value,
    ) -> Result<super::ApplyOutcome, Box<dyn std::error::Error>> {
        self.sync(json!({ "rooms": { room: entry } })).await
    }

    pub(super) async fn sync_room_held(
        &self,
        room: &str,
        entry: Value,
    ) -> Result<super::RowHolds, Box<dyn std::error::Error>> {
        let batch = self.next_batch(json!({ "rooms": { room: entry } }))?;
        let applied = self
            .model
            .apply_held(Arc::new(batch), received_at())
            .await?;
        Ok(applied.1)
    }

    /// Takes a room with the user in it, then `timeline` as it happens, with
    /// nothing missing before it.
    pub(super) async fn joined(
        &self,
        room: &str,
        timeline: Vec<Value>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        self.sync_room(room, joined_room(Vec::new())).await?;
        self.sync_room(room, update(timeline)).await?;
        Ok(())
    }

    /// The account data event `event_type`, globally.
    pub(super) async fn global_data(
        &self,
        event_type: &str,
        content: Value,
    ) -> Result<(), Box<dyn std::error::Error>> {
        self.sync(json!({ "extensions": { "account_data": {
            "global": [{ "type": event_type, "content": content }],
        } } }))
        .await?;
        Ok(())
    }

    pub(super) async fn room_data(
        &self,
        room: &str,
        event_type: &str,
        content: Value,
    ) -> Result<(), Box<dyn std::error::Error>> {
        self.sync(json!({ "extensions": { "account_data": {
            "rooms": { room: [{ "type": event_type, "content": content }] },
        } } }))
        .await?;
        Ok(())
    }

    pub(super) async fn receipt(
        &self,
        room: &str,
        event_id: &str,
        receipt: Value,
    ) -> Result<(), Box<dyn std::error::Error>> {
        self.sync(json!({ "extensions": { "receipts": { "rooms": { room: {
            "type": "m.receipt",
            "content": { event_id: { "m.read": { ME: receipt } } },
        } } } } }))
        .await?;
        Ok(())
    }

    /// The row as the list shows it, if the list has one.
    pub(super) fn try_row(&self, room: &str) -> Result<Option<Value>, serde_json::Error> {
        self.model
            .snapshot()
            .rows
            .iter()
            .find(|row| row.room_id == room)
            .map(|row| serde_json::from_slice(&row.encoded))
            .transpose()
    }

    pub(super) fn row(&self, room: &str) -> Result<Value, Box<dyn std::error::Error>> {
        Ok(self.try_row(room)?.ok_or("the room has no row")?)
    }

    /// Unread count and mention count, as the list shows them.
    pub(super) fn counts(&self, room: &str) -> Result<(u64, u64), Box<dyn std::error::Error>> {
        let row = self.row(room)?;
        let count = |name: &str| row[name].as_u64().ok_or("no count");
        Ok((count("unreadCount")?, count("unreadMentionsCount")?))
    }

    /// The body of the row's text preview.
    pub(super) fn preview_body(
        &self,
        room: &str,
    ) -> Result<Option<String>, Box<dyn std::error::Error>> {
        Ok(self.row(room)?["lastMessage"]["preview"]["body"]
            .as_str()
            .map(str::to_owned))
    }

    pub(super) fn preview_event(
        &self,
        room: &str,
    ) -> Result<Option<String>, Box<dyn std::error::Error>> {
        Ok(self.row(room)?["lastMessage"]["eventId"]
            .as_str()
            .map(str::to_owned))
    }

    /// Writes what decrypting the event gave and has the room's row take it
    /// in within the same write, as the timeline does.
    pub(super) async fn decrypt(
        &self,
        room: &str,
        event_id: &str,
        event_type: &str,
        content: Value,
    ) -> TestResult {
        let room_id = room_id(room);
        let event_id = ruma::EventId::parse(event_id)?;
        let mut decrypted = json!({
            "type": event_type,
            "content": content,
            "event_id": event_id,
            "sender": BOB,
            "origin_server_ts": 1,
        });
        decrypted["room_id"] = json!(room_id);
        let raw = Raw::new(&decrypted)?.cast_unchecked();
        let written_room = room_id.clone();
        let rows = self.model.row_refresh();
        let touched = self
            .store
            .write_replayable(move |tx| {
                let Some(mut event) = tx.event(&written_room, &event_id)? else {
                    return Err(StoreError::Closed);
                };
                let counted = event.clone();
                event.decrypted = Some(raw);
                event.utd_session_id = None;
                tx.put_event(&event)?;
                rows.run_decrypted(tx, vec![counted])
            })
            .await?;
        assert_eq!(touched, BTreeSet::from([room_id]));
        self.model.publish_refreshed(touched).await?;
        Ok(())
    }
}

pub(super) fn state_event(event_type: &str, state_key: &str, content: Value) -> Value {
    json!({
        "type": event_type,
        "state_key": state_key,
        "content": content,
        "sender": BOB,
        "event_id": format!("$state-{event_type}-{state_key}"),
        "origin_server_ts": 1,
    })
}

pub(super) fn member(user: &str, membership: &str, name: Option<&str>) -> Value {
    let mut content = json!({ "membership": membership });
    if let Some(name) = name {
        content["displayname"] = json!(name);
    }
    state_event("m.room.member", user, content)
}

/// A first answer for a room the user is in.
pub(super) fn joined_room(timeline: Vec<Value>) -> Value {
    json!({
        "initial": true,
        "required_state": [member(ME, "join", Some("Me")), member(BOB, "join", Some("Bob"))],
        "timeline": timeline,
        "joined_count": 2,
        "invited_count": 0,
    })
}

/// A later answer.
pub(super) fn update(timeline: Vec<Value>) -> Value {
    json!({ "timeline": timeline })
}

pub(super) fn event(sender: &str, id: &str, event_type: &str, content: Value) -> Value {
    json!({
        "type": event_type,
        "sender": sender,
        "event_id": id,
        "origin_server_ts": 100,
        "content": content,
    })
}

pub(super) fn text_by(sender: &str, id: &str, body: &str) -> Value {
    event(
        sender,
        id,
        "m.room.message",
        json!({ "msgtype": "m.text", "body": body }),
    )
}

pub(super) fn text(id: &str, body: &str) -> Value {
    text_by(BOB, id, body)
}

pub(super) fn edit_by(sender: &str, id: &str, target: &str, body: &str) -> Value {
    event(
        sender,
        id,
        "m.room.message",
        json!({
            "msgtype": "m.text",
            "body": format!("* {body}"),
            "m.new_content": { "msgtype": "m.text", "body": body },
            "m.relates_to": { "rel_type": "m.replace", "event_id": target },
        }),
    )
}

pub(super) fn reaction_by(sender: &str, id: &str, target: &str, key: &str) -> Value {
    event(
        sender,
        id,
        "m.reaction",
        json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": target, "key": key } }),
    )
}

pub(super) fn in_thread(id: &str, root: &str, body: &str) -> Value {
    event(
        BOB,
        id,
        "m.room.message",
        json!({
            "msgtype": "m.text",
            "body": body,
            "m.relates_to": { "rel_type": "m.thread", "event_id": root },
        }),
    )
}

pub(super) fn redaction(id: &str, target: &str) -> Value {
    let mut redaction = event(BOB, id, "m.room.redaction", json!({ "redacts": target }));
    redaction["redacts"] = json!(target);
    redaction
}

/// What the server gives of an event after a redaction: no content, and no
/// relation to go by.
pub(super) fn redacted_copy(sender: &str, id: &str, event_type: &str) -> Value {
    let mut copy = event(sender, id, event_type, json!({}));
    copy["unsigned"] = json!({ "redacted_because": redaction("$because", id) });
    copy
}

pub(super) fn encrypted(id: &str) -> Value {
    event(
        BOB,
        id,
        "m.room.encrypted",
        json!({
            "algorithm": "m.megolm.v1.aes-sha2",
            "ciphertext": "AwgA",
            "sender_key": "key",
            "device_id": "DEVICE",
            "session_id": "session",
        }),
    )
}

/// An encrypted event whose wire content says what it relates to, as
/// reactions and edits do.
pub(super) fn encrypted_relation(id: &str, rel_type: &str, target: &str) -> Value {
    let mut event = encrypted(id);
    event["content"]["m.relates_to"] = json!({ "rel_type": rel_type, "event_id": target });
    event
}

/// The default rules, with the display name rule some servers still have.
pub(super) fn rules_with_display_name() -> Value {
    let mut ruleset =
        serde_json::to_value(ruma::push::Ruleset::server_default(&me())).unwrap_or_default();
    if let Some(rules) = ruleset["override"].as_array_mut() {
        rules.insert(
            0,
            json!({
                "rule_id": ".m.rule.contains_display_name",
                "default": true,
                "enabled": true,
                "conditions": [{ "kind": "contains_display_name" }],
                "actions": ["notify", { "set_tweak": "highlight" }],
            }),
        );
    }
    json!({ "global": ruleset })
}

pub(super) async fn next_change(
    changes: &mut tokio::sync::broadcast::Receiver<RoomListChange>,
) -> Result<RoomListChange, Box<dyn std::error::Error>> {
    Ok(changes.try_recv()?)
}
