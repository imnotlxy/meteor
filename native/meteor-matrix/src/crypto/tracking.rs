//! What changes in a room mean for the users and keys of the machine.

use super::{
    driver::{CryptoDriver, CryptoError},
    pause,
};
use matrix_sdk_crypto::EncryptionSyncChanges;
use ruma::{
    OwnedUserId, RoomId, UserId, api::client::sync::sync_events::DeviceLists,
    events::room::member::MembershipState,
};
use std::collections::{BTreeMap, BTreeSet};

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

    /// Has the devices of `users` fetched anew before anything is next sent
    /// to them, for those who just came to share a room with us. They have to
    /// be followed by now. A server need not list such a user in
    /// `device_lists`, and the devices we fetched while they were invited may
    /// be none at all, which would keep them from every key from then on.
    ///
    /// A sync is the only way to tell the machine a followed user changed, so
    /// this is one that says nothing else. What such a round returns is at
    /// most the local echo of a timed out verification being cancelled, which
    /// nothing here reads.
    pub async fn refresh_devices_of(
        &self,
        users: &BTreeSet<OwnedUserId>,
    ) -> Result<(), CryptoError> {
        let guard = self.guard().await?;
        let mut device_lists = DeviceLists::new();
        device_lists.changed = users
            .iter()
            .filter(|user| *user != guard.user_id())
            .cloned()
            .collect();
        if device_lists.changed.is_empty() {
            return Ok(());
        }
        pause::at("crypto.devices.refresh").await;
        self.receive_sync(
            &guard,
            EncryptionSyncChanges {
                to_device_events: Vec::new(),
                changed_devices: &device_lists,
                one_time_keys_counts: &BTreeMap::new(),
                unused_fallback_keys: None,
                next_batch_token: None,
            },
        )
        .await?;
        drop(guard);
        self.wake_outgoing();
        Ok(())
    }

    /// Has the machine go over its verifications, which it does only when
    /// taking in a sync: it lets go of those that are over and cancels those
    /// that timed out. One that is done still counts as going on, and the next
    /// request of its user would cancel both, while in-room flows give the e2ee
    /// connection nothing to answer for a whole poll.
    pub(super) async fn go_over_verifications(&self) -> Result<(), CryptoError> {
        let guard = self.guard().await?;
        self.receive_sync(
            &guard,
            EncryptionSyncChanges {
                to_device_events: Vec::new(),
                changed_devices: &DeviceLists::new(),
                one_time_keys_counts: &BTreeMap::new(),
                unused_fallback_keys: None,
                next_batch_token: None,
            },
        )
        .await?;
        drop(guard);
        self.wake_outgoing();
        Ok(())
    }

    /// The next message to `room_id` goes out under a new key.
    pub async fn discard_room_key(&self, room_id: &RoomId) -> Result<(), CryptoError> {
        self.guard().await?.discard_room_key(room_id).await?;
        Ok(())
    }
}
