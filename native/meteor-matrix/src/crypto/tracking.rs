//! What changes in a room mean for the users and keys of the machine.

use super::driver::{CryptoDriver, CryptoError};
use ruma::{OwnedUserId, RoomId, UserId, events::room::member::MembershipState};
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

fn receives_room_keys(membership: &MembershipState) -> bool {
    matches!(membership, MembershipState::Join | MembershipState::Invite)
}

/// Whether a member going from `before` to `now` ends the room key in use:
/// who gets it changed, so a user who joins and leaves between two messages
/// can't read the second one with the key of the first, which sending alone
/// can't notice. The stored `before` decides rather than the event's
/// `prev_content`, which required state often comes without. A member not
/// stored yet came and went unseen, and with MSC4268 a key can reach those
/// without us knowing. A new display name or avatar changes nothing here.
pub fn changes_key_recipients(before: Option<&MembershipState>, now: &MembershipState) -> bool {
    before.is_none_or(|before| receives_room_keys(before) != receives_room_keys(now))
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

    /// The next message to `room_id` goes out under a new key.
    pub async fn discard_room_key(&self, room_id: &RoomId) -> Result<(), CryptoError> {
        self.guard().await?.discard_room_key(room_id).await?;
        Ok(())
    }
}
