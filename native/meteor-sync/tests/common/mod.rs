//! What the tests of the connection share.

#![allow(dead_code, reason = "each test binary uses a part of this")]

use meteor_sync::{Connection, Generation, Outgoing, RequestInput, SyncBatch, tape::WireRequest};
use ruma::{
    OwnedRoomId, OwnedUserId, RoomId, UserId, api::client::sync::sync_events::v5, room_id, user_id,
};
use serde_json::Value;
use std::collections::BTreeMap;

pub type TestResult = Result<(), Box<dyn std::error::Error>>;

pub fn me() -> OwnedUserId {
    user_id!("@me:localhost").to_owned()
}

pub fn rooms_connection(pos: Option<&str>) -> Connection {
    Connection::rooms(&me(), pos.map(str::to_owned), Generation::default())
}

pub fn e2ee_connection(pos: Option<&str>) -> Connection {
    Connection::e2ee(pos.map(str::to_owned), Generation::default())
}

pub fn room(n: usize) -> OwnedRoomId {
    match RoomId::parse(format!("!room{n}:localhost")) {
        Ok(room_id) => room_id,
        Err(error) => panic!("{error:?}"),
    }
}

pub fn some_room() -> &'static RoomId {
    room_id!("!some:localhost")
}

pub fn some_user() -> &'static UserId {
    user_id!("@other:localhost")
}

/// An answer at `pos` saying the room list holds `count` rooms.
pub fn answer(pos: &str, count: u32) -> v5::Response {
    let mut response = v5::Response::new(pos.to_owned());
    let mut list = v5::response::List::default();
    list.count = count.into();
    response.lists = BTreeMap::from([(meteor_sync::ALL_ROOMS_LIST.to_owned(), list)]);
    response
}

pub fn wire(outgoing: &Outgoing) -> Result<WireRequest, Box<dyn std::error::Error>> {
    Ok(WireRequest::of(&outgoing.request)?)
}

pub fn list_range(outgoing: &Outgoing) -> Option<(u64, u64)> {
    let list = outgoing.request.lists.get(meteor_sync::ALL_ROOMS_LIST)?;
    let (start, end) = *list.ranges.first()?;
    Some((start.into(), end.into()))
}

/// Sends the next request, gets `response` and commits it.
pub fn turn(
    connection: &mut Connection,
    response: v5::Response,
) -> Result<(Outgoing, SyncBatch), Box<dyn std::error::Error>> {
    let outgoing = connection.next_request(RequestInput::default())?;
    let batch = connection.on_response(outgoing.token, response)?;
    connection.commit(batch.id())?;
    Ok((outgoing, batch))
}

/// Replaces every `$ME` in a request of the SDK by the user it stands for.
pub fn expand_me(value: &mut Value, user: &str) {
    match value {
        Value::String(text) if text == "$ME" => *text = user.to_owned(),
        Value::Array(items) => items.iter_mut().for_each(|item| expand_me(item, user)),
        Value::Object(fields) => fields.values_mut().for_each(|item| expand_me(item, user)),
        _ => {}
    }
}

/// A small deterministic generator, as the property tests are to replay
/// exactly from their seed.
pub struct Random(u64);

impl Random {
    pub fn new(seed: u64) -> Self {
        Self(seed)
    }

    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    pub fn below(&mut self, bound: usize) -> usize {
        usize::try_from(self.next() % u64::try_from(bound).unwrap_or(1)).unwrap_or(0)
    }
}
