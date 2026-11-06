//! A room's members and what governs them, read in one go.

use super::{RoomsModel, settings::is_known_encrypted, state};
use meteor_store::{MemberRow, StoreError};
use ruma::{
    OwnedUserId, RoomId, UserId,
    events::room::{
        member::MembershipState,
        power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent},
    },
};

/// The members the store holds of a room.
pub struct RoomRoster {
    pub members: Vec<MemberRow>,
    pub power_levels: RoomPowerLevels,
    pub encrypted: bool,
}

impl RoomsModel {
    pub async fn roster(&self, room_id: &RoomId) -> Result<RoomRoster, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| {
                Ok(RoomRoster {
                    members: tx.members(&room_id)?,
                    power_levels: state::power_levels(tx, &room_id)?,
                    encrypted: is_known_encrypted(tx, &room_id)?,
                })
            })
            .await
    }

    pub async fn power_levels(&self, room_id: &RoomId) -> Result<RoomPowerLevels, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| state::power_levels(tx, &room_id))
            .await
    }

    /// `content` as it governs the room, whose version and creators decide
    /// what it means.
    pub async fn power_levels_from(
        &self,
        room_id: &RoomId,
        content: RoomPowerLevelsEventContent,
    ) -> Result<RoomPowerLevels, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| state::power_levels_from(tx, &room_id, Some(content)))
            .await
    }

    pub async fn member_row(
        &self,
        room_id: &RoomId,
        user_id: &UserId,
    ) -> Result<Option<MemberRow>, StoreError> {
        let room_id = room_id.to_owned();
        let user_id = user_id.to_owned();
        self.store
            .read(move |tx| tx.member(&room_id, &user_id))
            .await
    }

    /// The membership and power levels an action on a member is judged by.
    pub async fn target_of_action(
        &self,
        room_id: &RoomId,
        user_id: &UserId,
    ) -> Result<(RoomPowerLevels, MembershipState), StoreError> {
        let member = self.member_row(room_id, user_id).await?;
        let membership = member.map_or(MembershipState::Leave, |member| member.membership);
        Ok((self.power_levels(room_id).await?, membership))
    }

    /// Those of `users` the store has a member row of, and those it has not.
    pub async fn known_members(
        &self,
        room_id: &RoomId,
        users: Vec<OwnedUserId>,
    ) -> Result<(Vec<MemberRow>, Vec<OwnedUserId>), StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| {
                let mut known = Vec::with_capacity(users.len());
                let mut missing = Vec::new();
                for user_id in users {
                    match tx.member(&room_id, &user_id)? {
                        Some(member) => known.push(member),
                        None => missing.push(user_id),
                    }
                }
                Ok((known, missing))
            })
            .await
    }
}
