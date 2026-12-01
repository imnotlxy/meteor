//! The user's own membership as it changes through commands, ahead of sync.

use super::{RoomsModel, accepted::AcceptedWrite, row};
use meteor_store::{RoomEncryption, StoreError};
use ruma::{OwnedRoomId, RoomId, UserId, events::room::member::MembershipState};
use std::collections::BTreeSet;

impl RoomsModel {
    /// The server said the user is out. Durable, because the `pos` of an
    /// earlier sync can be what a power cut goes back to, and a room coming
    /// back from there would stay listed until something else names it.
    pub async fn mark_left(&self, room_id: &RoomId) -> Result<(), StoreError> {
        let room_id = room_id.to_owned();
        let writes = self.accepted.clone();
        let refresh = self.row_refresh();
        let touched = self
            .store
            .write_durable(move |tx| {
                let mut left = BTreeSet::new();
                if let Some(mut room) = tx.room(&room_id)? {
                    let write = AcceptedWrite::Membership {
                        membership: MembershipState::Leave,
                        replaced: room.membership.clone(),
                    };
                    writes.note(&room_id, write);
                    room.membership = MembershipState::Leave;
                    room.members_complete = false;
                    tx.put_room(&room)?;
                    left.insert(room_id);
                }
                refresh.list_written(tx, &left)
            })
            .await?;
        self.publish_left(touched).await
    }

    /// The server took the join. What sync brings later replaces the row, and
    /// a room seen for the first time starts out with nothing but its ID.
    pub async fn mark_joined(&self, room_id: &RoomId) -> Result<(), StoreError> {
        let room_id = room_id.to_owned();
        let writes = self.accepted.clone();
        let refresh = self.row_refresh();
        let touched = self
            .store
            .write_replayable(move |tx| {
                let mut room = tx
                    .room(&room_id)?
                    .unwrap_or_else(|| row::new_room(room_id.clone()));
                if room.membership != MembershipState::Join {
                    let write = AcceptedWrite::Membership {
                        membership: MembershipState::Join,
                        replaced: room.membership.clone(),
                    };
                    writes.note(&room_id, write);
                    row::entered_room(&mut room);
                }
                tx.put_room(&room)?;
                refresh.list_written(tx, &BTreeSet::from([room_id]))
            })
            .await?;
        self.publish(touched.into_iter().collect()).await
    }

    /// What the server said of a room whose encryption nothing settled yet.
    /// Sync may have settled it in the meantime, and what it found stands.
    pub async fn settle_encryption(
        &self,
        room_id: &RoomId,
        encrypted: bool,
    ) -> Result<(), StoreError> {
        let stored_room = room_id.to_owned();
        let refresh = self.row_refresh();
        let settled = self
            .store
            .write_replayable(move |tx| {
                let Some(mut room) = tx.room(&stored_room)? else {
                    return Ok(false);
                };
                if room.encryption != RoomEncryption::Unknown {
                    return Ok(false);
                }
                if encrypted {
                    room.encryption = RoomEncryption::Encrypted;
                    // The machine follows the members of encrypted rooms only,
                    // so these have to be seen once more.
                    room.members_complete = false;
                } else {
                    room.encryption = RoomEncryption::NotEncrypted;
                }
                tx.put_room(&room)?;
                refresh.list_written(tx, &BTreeSet::from([stored_room]))?;
                Ok(true)
            })
            .await?;
        if settled {
            self.publish(vec![room_id.to_owned()]).await?;
        }
        Ok(())
    }

    /// The server took the knock. What the room is, the user may not get to
    /// see until they are let in.
    pub async fn mark_knocked(&self, room_id: &RoomId) -> Result<(), StoreError> {
        let room_id = room_id.to_owned();
        let refresh = self.row_refresh();
        let touched = self
            .store
            .write_replayable(move |tx| {
                let mut room = tx
                    .room(&room_id)?
                    .unwrap_or_else(|| row::new_room(room_id.clone()));
                room.membership = MembershipState::Knock;
                tx.put_room(&room)?;
                refresh.list_written(tx, &BTreeSet::from([room_id]))
            })
            .await?;
        self.publish(touched.into_iter().collect()).await
    }

    pub async fn members_complete(&self, room_id: &RoomId) -> Result<bool, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| Ok(tx.room(&room_id)?.is_some_and(|room| room.members_complete)))
            .await
    }

    /// The room and the rooms it replaced, as far as the store knows them,
    /// with the user's membership of each.
    pub async fn with_predecessors(
        &self,
        room_id: &RoomId,
    ) -> Result<Vec<(OwnedRoomId, MembershipState)>, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| {
                let mut chain = Vec::new();
                let mut seen = BTreeSet::new();
                let mut next = Some(room_id);
                while let Some(room_id) = next.take() {
                    if !seen.insert(room_id.clone()) {
                        break;
                    }
                    let Some(room) = tx.room(&room_id)? else {
                        break;
                    };
                    next = room.predecessor;
                    chain.push((room_id, room.membership));
                }
                Ok(chain)
            })
            .await
    }

    /// Whether the room's row counts as a direct chat: an invite says so itself.
    pub async fn is_direct(&self, room_id: &RoomId) -> Result<bool, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| Ok(tx.room(&room_id)?.is_some_and(|room| room.is_direct)))
            .await
    }

    /// How many are in the room or invited, as sync counts them.
    pub async fn active_count(&self, room_id: &RoomId) -> Result<u64, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| {
                let room = tx.room(&room_id)?;
                Ok(room.map_or(0, |room| room.joined_count + room.invited_count))
            })
            .await
    }

    /// Who is in the room or invited, except `own_user`.
    pub async fn others_active(
        &self,
        room_id: &RoomId,
        own_user: &UserId,
    ) -> Result<Vec<ruma::OwnedUserId>, StoreError> {
        let room_id = room_id.to_owned();
        let own_user = own_user.to_owned();
        self.store
            .read(move |tx| {
                let members = tx.members(&room_id)?;
                let active = members.into_iter().filter(|member| {
                    member.user_id != own_user
                        && matches!(
                            member.membership,
                            MembershipState::Join | MembershipState::Invite
                        )
                });
                Ok(active.map(|member| member.user_id).collect())
            })
            .await
    }
}
