//! What changes in a room mean for the users and keys of the machine.

use super::driver::{CryptoDriver, CryptoError};
use ruma::{
    OwnedUserId, RoomId, UserId,
    events::room::member::{MembershipChange, OriginalSyncRoomMemberEvent},
};
use std::collections::BTreeSet;

/// What a sync says about the members of a room, for the machine to follow
/// their devices. In an unencrypted room there are none to follow.
#[derive(Clone, Copy, Debug)]
pub struct RoomMembersChange<'a> {
    pub is_encrypted: bool,
    pub was_encrypted: bool,
    /// Members the sync brought up.
    pub changed: &'a BTreeSet<OwnedUserId>,
    /// All joined and invited members, which only count for a room that just
    /// turned encrypted: nobody tracked them before.
    pub active: &'a BTreeSet<OwnedUserId>,
}

impl RoomMembersChange<'_> {
    fn users_to_track(&self) -> impl Iterator<Item = &UserId> {
        let everyone = (self.is_encrypted && !self.was_encrypted).then_some(self.active);
        let changed = self.is_encrypted.then_some(self.changed);
        everyone
            .into_iter()
            .chain(changed)
            .flatten()
            .map(AsRef::as_ref)
    }
}

/// Whether the room key in use must not reach further messages because of
/// `event`: someone else lost access to the room. Otherwise a user who joins
/// and leaves between two messages could read the second one with the key of
/// the first, which sending alone can't notice.
pub fn leaving_needs_a_new_room_key(
    event: &OriginalSyncRoomMemberEvent,
    own_user_id: &UserId,
) -> bool {
    let stays = matches!(
        event.membership_change(),
        MembershipChange::Joined
            | MembershipChange::Invited
            | MembershipChange::KnockAccepted
            | MembershipChange::InvitationAccepted
            | MembershipChange::ProfileChanged { .. }
    );
    !stays && event.sender != own_user_id
}

impl CryptoDriver {
    /// To run before the sync data it came from is committed, as nothing
    /// brings the same members up again after a crash.
    pub async fn follow_room_members(
        &self,
        change: RoomMembersChange<'_>,
    ) -> Result<(), CryptoError> {
        if change.users_to_track().next().is_none() {
            return Ok(());
        }
        let guard = self.guard().await?;
        guard.update_tracked_users(change.users_to_track()).await?;
        self.wake_outgoing();
        Ok(())
    }

    /// Takes in a member event of a room the sync has brought.
    pub async fn on_member_event(
        &self,
        room_id: &RoomId,
        event: &OriginalSyncRoomMemberEvent,
    ) -> Result<(), CryptoError> {
        if leaving_needs_a_new_room_key(event, self.machine().user_id()) {
            self.guard().await?.discard_room_key(room_id).await?;
        }
        Ok(())
    }
}
