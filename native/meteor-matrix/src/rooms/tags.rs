//! Room tags with every field they came with: other clients may keep more on
//! a tag than `order`, and a write must not cost them that.

use super::{RoomsModel, accepted::TagWrite, state::RoomStateView, upgrades};
use meteor_rules::raw::event_type;
use meteor_store::{ReadTx, ReplayableTx, RoomRow as StoredRoom, StoreError};
use ruma::{
    OwnedRoomId, RoomId,
    events::{AnyRoomAccountDataEvent, RoomAccountDataEventType, room::member::MembershipState},
    serde::Raw,
};
use serde::Deserialize;
use serde_json::{Map, Value, json};

pub const FAVOURITE_TAG: &str = "m.favourite";
pub const LOW_PRIORITY_TAG: &str = "m.lowpriority";
pub const USER_TAG_PREFIX: &str = "u.";

/// A room's tags by name, each with all its fields.
pub type Tags = Map<String, Value>;

#[derive(Default, Deserialize)]
struct TagsContent {
    #[serde(default)]
    tags: Tags,
}

/// A joined room with its tags, for edits that span the rooms.
#[derive(Clone, Debug, PartialEq)]
pub struct TaggedRoom {
    pub room_id: OwnedRoomId,
    pub tags: Tags,
    /// Spaces and old versions of a room are not in the room list.
    pub is_listed: bool,
}

pub(super) fn stored_tags(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<Tags, StoreError> {
    Ok(tx
        .room_account_data(room_id, &RoomAccountDataEventType::Tag)?
        .and_then(|raw| raw.get_field::<TagsContent>("content").ok().flatten())
        .unwrap_or_default()
        .tags)
}

/// The tags of an `m.tag` event, none for any other.
pub(super) fn tags_in(raw: &Raw<AnyRoomAccountDataEvent>) -> Option<Tags> {
    let event_type = event_type(raw)?;
    if RoomAccountDataEventType::from(event_type.as_str()) != RoomAccountDataEventType::Tag {
        return None;
    }
    let content = raw.get_field::<TagsContent>("content").ok().flatten();
    Some(content.unwrap_or_default().tags)
}

fn is_listed(tx: &ReadTx<'_>, room: &StoredRoom) -> Result<bool, StoreError> {
    let view = RoomStateView::read(tx, &room.room_id, &room.membership)?;
    let successor_membership = match upgrades::successor_of(&view) {
        Some(successor) => tx.room(&successor)?.map(|room| room.membership),
        None => None,
    };
    let links = upgrades::links(&view, &room.membership, successor_membership.as_ref());
    Ok(!room.is_space && !links.is_outdated_version)
}

fn write_tags(tx: &mut ReplayableTx<'_>, room_id: &RoomId, tags: Tags) -> Result<(), StoreError> {
    let event = json!({"type": "m.tag", "content": {"tags": tags}});
    let raw = Raw::<AnyRoomAccountDataEvent>::from_json_string(event.to_string())
        .map_err(|error| StoreError::Io(error.into()))?;
    tx.put_room_account_data(room_id, &RoomAccountDataEventType::Tag, &raw)
}

pub(super) fn change_tag(
    tx: &mut ReplayableTx<'_>,
    room_id: &RoomId,
    name: &str,
    tag: Option<Map<String, Value>>,
) -> Result<(), StoreError> {
    let mut tags = stored_tags(tx, room_id)?;
    match tag {
        Some(tag) => tags.insert(name.to_owned(), Value::Object(tag)),
        None => tags.remove(name),
    };
    write_tags(tx, room_id, tags)
}

impl RoomsModel {
    pub async fn tags_of(&self, room_id: OwnedRoomId) -> Result<Tags, StoreError> {
        self.store.read(move |tx| stored_tags(tx, &room_id)).await
    }

    pub async fn joined_rooms_with_tags(&self) -> Result<Vec<TaggedRoom>, StoreError> {
        self.store
            .read(|tx| {
                let mut rooms = Vec::new();
                for room in tx.rooms()? {
                    if room.membership == MembershipState::Join {
                        rooms.push(TaggedRoom {
                            tags: stored_tags(tx, &room.room_id)?,
                            is_listed: is_listed(tx, &room)?,
                            room_id: room.room_id,
                        });
                    }
                }
                Ok(rooms)
            })
            .await
    }

    /// To be called before the change of a tag leaves for the server, so
    /// that an answer of sync that brings it back first is told apart from
    /// one that is older than it.
    pub fn tag_write_leaves(
        &self,
        room_id: &RoomId,
        name: String,
        tag: Option<Map<String, Value>>,
    ) -> TagWrite {
        self.accepted.tag_leaves(room_id, name, tag)
    }

    /// The server took a change of a tag, which shows at once: the edit after
    /// it starts from here, whenever sync brings it back.
    pub async fn accept_tag(&self, write: TagWrite) -> Result<(), StoreError> {
        let Some((room_id, accepted)) = self.accepted.tag_accepted(&write) else {
            return Ok(());
        };
        self.store_accepted(&room_id, accepted).await
    }
}
