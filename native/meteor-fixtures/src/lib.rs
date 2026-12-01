//! Users, rooms and event JSON for the tests of the other crates, which take
//! this crate as a dev-dependency only. A builder takes everything a test
//! may be about; a test file whose events all share a sender or a time keeps
//! a one-line helper of its own over these.

use ruma::{
    OwnedEventId, OwnedRoomId, RoomId, UserId,
    events::room::power_levels::{
        RoomPowerLevels, RoomPowerLevelsEventContent, RoomPowerLevelsSource,
    },
    room_version_rules::AuthorizationRules,
};
use serde_json::{Value, json};
use std::collections::BTreeSet;

pub const ME: &str = "@me:localhost";
pub const ALICE: &str = "@alice:localhost";
pub const BOB: &str = "@bob:localhost";
pub const CAROL: &str = "@carol:localhost";
pub const MODERATOR: &str = "@moderator:localhost";
pub const MALLORY: &str = "@mallory:localhost";

pub const ROOM: &str = "!room:localhost";

/// [`ROOM`] as an id.
pub fn room() -> &'static RoomId {
    ruma::room_id!("!room:localhost")
}

pub fn user(id: &str) -> &UserId {
    match <&UserId>::try_from(id) {
        Ok(user) => user,
        Err(error) => panic!("{id} is a user id: {error}"),
    }
}

pub fn room_id(id: &str) -> OwnedRoomId {
    match OwnedRoomId::try_from(id) {
        Ok(room_id) => room_id,
        Err(error) => panic!("{id} is a room id: {error}"),
    }
}

pub fn event_id(id: &str) -> OwnedEventId {
    match OwnedEventId::try_from(id) {
        Ok(event_id) => event_id,
        Err(error) => panic!("{id} is an event id: {error}"),
    }
}

/// An event as a room's timeline carries it in a sync answer.
pub fn event(event_type: &str, id: &str, sender: &str, ts: u64, content: Value) -> Value {
    json!({
        "type": event_type,
        "event_id": id,
        "sender": sender,
        "origin_server_ts": ts,
        "content": content,
    })
}

pub fn message(id: &str, sender: &str, ts: u64, content: Value) -> Value {
    event("m.room.message", id, sender, ts, content)
}

pub fn text(id: &str, sender: &str, ts: u64, body: &str) -> Value {
    message(id, sender, ts, json!({ "msgtype": "m.text", "body": body }))
}

pub fn edit(id: &str, sender: &str, ts: u64, target: &str, body: &str) -> Value {
    message(
        id,
        sender,
        ts,
        json!({
            "msgtype": "m.text",
            "body": format!("* {body}"),
            "m.new_content": { "msgtype": "m.text", "body": body },
            "m.relates_to": { "rel_type": "m.replace", "event_id": target },
        }),
    )
}

pub fn reaction(id: &str, sender: &str, ts: u64, target: &str, key: &str) -> Value {
    event(
        "m.reaction",
        id,
        sender,
        ts,
        json!({ "m.relates_to": { "rel_type": "m.annotation", "event_id": target, "key": key } }),
    )
}

pub fn redaction(id: &str, sender: &str, ts: u64, target: &str) -> Value {
    event(
        "m.room.redaction",
        id,
        sender,
        ts,
        json!({ "redacts": target, "reason": "spam" }),
    )
}

/// A Megolm event nobody holds the key of.
pub fn encrypted(id: &str, sender: &str, ts: u64, relates_to: Option<Value>) -> Value {
    let mut content = json!({
        "algorithm": "m.megolm.v1.aes-sha2",
        "ciphertext": "AwgAEg",
        "device_id": "DEVICE",
        "sender_key": "key",
        "session_id": "session",
    });
    if let Some(relates_to) = relates_to {
        content["m.relates_to"] = relates_to;
    }
    event("m.room.encrypted", id, sender, ts, content)
}

/// A state event as a server sends it, without any `prev_content`.
pub fn state_event(
    event_type: &str,
    state_key: &str,
    id: &str,
    sender: &str,
    content: Value,
) -> Value {
    json!({
        "type": event_type,
        "state_key": state_key,
        "event_id": id,
        "sender": sender,
        "origin_server_ts": 1,
        "content": content,
    })
}

/// What a member event says, with a display name when given.
pub fn member_content(membership: &str, name: Option<&str>) -> Value {
    match name {
        Some(name) => json!({ "membership": membership, "displayname": name }),
        None => json!({ "membership": membership }),
    }
}

/// The power levels `content` gives under `rules`, in a room made by
/// `creators`.
pub fn power_levels(
    content: Value,
    rules: &AuthorizationRules,
    creators: impl IntoIterator<Item = ruma::OwnedUserId>,
) -> RoomPowerLevels {
    match serde_json::from_value::<RoomPowerLevelsEventContent>(content) {
        Ok(content) => RoomPowerLevels::new(
            RoomPowerLevelsSource::Original(content),
            rules,
            creators.into_iter().collect::<BTreeSet<_>>(),
        ),
        Err(error) => panic!("the power levels parse: {error}"),
    }
}
