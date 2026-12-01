//! What the account's own requests tell of rooms before sync does.
//!
//! The user is taken to a room as soon as it is created, so the list has it
//! right away. Everything written here comes back with the next sync, and
//! sync then takes over the row.

use super::{RoomsModel, account::AccountView, direct, list, row, state};
use meteor_store::{RoomEncryption, StoreError};
use ruma::{
    OwnedRoomId, RoomId, UserId,
    events::{
        AnyGlobalAccountDataEvent, GlobalAccountDataEventType, StateEventType,
        direct::DirectEventContent, room::member::MembershipState,
    },
    serde::Raw,
};
use serde_json::json;
use std::collections::BTreeSet;

/// A room the server just created for the user.
pub struct CreatedRoom {
    pub room_id: OwnedRoomId,
    pub name: String,
    pub is_encrypted: bool,
    pub is_direct: bool,
    pub invited: u64,
}

/// A joined room that `m.direct` has as a chat with one person.
#[derive(Debug, PartialEq, Eq)]
pub struct DirectChat {
    pub room_id: OwnedRoomId,
    /// Otherwise what the store says of the members can be out of date.
    pub members_complete: bool,
}

impl RoomsModel {
    /// Lists the room until sync brings it, and tells whether it was missing.
    /// Sync can win this race, and what it brought stays. Until then the row
    /// has to say that the room is encrypted: whatever is sent in the meantime
    /// reads it from here. Either way the room is listed on return, as sync
    /// may have stored it without having listed it yet, and the user is
    /// taken to it from the list.
    pub async fn add_created(&self, created: CreatedRoom) -> Result<bool, StoreError> {
        let room_id = created.room_id.clone();
        let refresh = self.row_refresh();
        let added = self
            .store
            .write_replayable(move |tx| {
                if tx.room(&created.room_id)?.is_some() {
                    return Ok(false);
                }
                let mut room = row::new_room(created.room_id);
                room.name = Some(created.name);
                room.encryption = if created.is_encrypted {
                    RoomEncryption::Encrypted
                } else {
                    RoomEncryption::NotEncrypted
                };
                room.is_direct = created.is_direct;
                room.joined_count = 1;
                room.invited_count = created.invited;
                tx.put_room(&room)?;
                refresh.list_written(tx, &BTreeSet::from([room.room_id]))?;
                Ok(true)
            })
            .await?;
        self.publish(vec![room_id]).await?;
        Ok(added)
    }

    /// Takes in the `m.direct` the server just accepted, so that the chat
    /// counts from here on and not only once sync echoes it.
    pub async fn store_direct_chats(
        &self,
        room_id: &RoomId,
        content: &DirectEventContent,
    ) -> Result<(), StoreError> {
        let event =
            json!({ "type": GlobalAccountDataEventType::Direct.to_string(), "content": content });
        let raw = serde_json::value::to_raw_value(&event)
            .map(Raw::<AnyGlobalAccountDataEvent>::from_json)
            .map_err(|error| StoreError::Io(error.into()))?;
        // The server's copy may hold what another device changed and sync
        // has yet to bring, so the rooms to work out are those it says
        // something else of than the store did, whichever room this is about:
        // sync finds nothing new in its echo.
        let refresh = self.row_refresh();
        let user_id = self.user_id.clone();
        let room_id = room_id.to_owned();
        let touched = self
            .store
            .write_replayable(move |tx| {
                let earlier = AccountView::read(tx, &user_id)?;
                tx.put_account_data(&GlobalAccountDataEventType::Direct, &raw)?;
                let account = AccountView::read(tx, &user_id)?;
                let mut rooms = earlier.rooms_direct_differs_in(&account);
                rooms.insert(room_id);
                refresh.run(tx, rooms)
            })
            .await?;
        self.publish_refreshed(touched).await
    }

    /// The joined direct chats with `user_id`, most recently active first:
    /// by the latest event as in the room list, then by the server's recency
    /// stamp for rooms without one.
    pub async fn direct_chats_with(&self, user_id: &UserId) -> Result<Vec<DirectChat>, StoreError> {
        let own_user = self.user_id.clone();
        let partner = user_id.to_owned();
        let rules = self.rules.clone();
        self.store
            .read(move |tx| {
                let account = AccountView::read(tx, &own_user)?;
                let mut chats = Vec::new();
                for room in tx.rooms()? {
                    if room.membership != MembershipState::Join
                        || !account.is_direct_with_only(&room.room_id, &partner)
                    {
                        continue;
                    }
                    let latest_event = list::summary(tx, &room, rules.as_ref(), &account)?
                        .and_then(|summary| summary.last_message)
                        .and_then(|message| {
                            message
                                .latest_message()
                                .map(|message| message.timestamp_millis)
                        });
                    let recency = (latest_event, room.bump_stamp);
                    let chat = DirectChat {
                        room_id: room.room_id,
                        members_complete: room.members_complete,
                    };
                    chats.push((recency, chat));
                }
                chats.sort_by_key(|(recency, _)| std::cmp::Reverse(*recency));
                Ok(chats.into_iter().map(|(_, chat)| chat).collect())
            })
            .await
    }

    /// Whether the store has `user_id` in the room or invited to it.
    pub async fn is_present_in(
        &self,
        room_id: &RoomId,
        user_id: &UserId,
    ) -> Result<bool, StoreError> {
        let room_id = room_id.to_owned();
        let user_id = user_id.to_owned();
        self.store
            .read(move |tx| {
                let member = tx.member(&room_id, &user_id)?;
                Ok(member.is_some_and(|member| direct::is_present(&member.membership)))
            })
            .await
    }

    /// Whether the user can list rooms in the joined space `space_id`.
    pub async fn can_manage_children(&self, space_id: &RoomId) -> Result<bool, StoreError> {
        let own_user = self.user_id.clone();
        let space_id = space_id.to_owned();
        self.store
            .read(move |tx| {
                let joined = tx
                    .room(&space_id)?
                    .is_some_and(|space| space.membership == MembershipState::Join);
                Ok(joined
                    && state::power_levels(tx, &space_id)?
                        .user_can_send_state(&own_user, StateEventType::SpaceChild))
            })
            .await
    }
}
