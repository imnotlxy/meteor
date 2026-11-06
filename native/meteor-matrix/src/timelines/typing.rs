//! Who is typing in each room, for the room list and the open chat. The lists
//! arrive through the sync typing extension. Servers drop users whose typing
//! timed out with the next sync, but no such sync comes while the connection
//! is down, so what is shown is cleared when it goes.

use super::{Timelines, lock, pagination::store_error};
use crate::accounts::AccountEvent;
use crate::rooms::account::AccountView;
use meteor_dto::{HubResult, SyncState, TypingUserData, TypingUsersData};
use ruma::{OwnedRoomId, OwnedUserId, RoomId, events::typing::SyncTypingEvent, serde::Raw};
use std::collections::HashMap;

/// The last list published for each room.
#[derive(Default)]
pub(super) struct TypingRegistry {
    rooms: HashMap<OwnedRoomId, Vec<TypingUserData>>,
    /// Advanced by every clear. A list that arrived in an earlier one is
    /// dropped: it says nothing about now.
    epoch: u64,
}

impl TypingRegistry {
    /// Returns whether the room's list changed.
    fn update(&mut self, room_id: &RoomId, users: Vec<TypingUserData>, epoch: u64) -> bool {
        if epoch != self.epoch {
            return false;
        }
        let previous = self.rooms.get(room_id).map_or(&[][..], Vec::as_slice);
        if previous == users.as_slice() {
            return false;
        }
        if users.is_empty() {
            self.rooms.remove(room_id);
        } else {
            self.rooms.insert(room_id.to_owned(), users);
        }
        true
    }

    /// Empties every list and returns the rooms that had someone typing.
    fn clear(&mut self) -> Vec<OwnedRoomId> {
        self.epoch += 1;
        let mut room_ids: Vec<_> = self.rooms.drain().map(|(room_id, _)| room_id).collect();
        room_ids.sort();
        room_ids
    }

    pub(super) fn epoch(&self) -> u64 {
        self.epoch
    }
}

impl Timelines {
    fn publish_typing(&self, room_id: &RoomId, users: Vec<TypingUserData>) {
        (self.inner.sink.emit)(AccountEvent::TypingUsers(TypingUsersData {
            room_id: room_id.to_string(),
            users,
        }));
    }

    pub(super) async fn take_typing(
        &self,
        room_id: &RoomId,
        typing: Option<Raw<SyncTypingEvent>>,
        epoch: u64,
    ) -> HubResult<()> {
        let Some(event) = typing.and_then(|raw| raw.deserialize().ok()) else {
            return Ok(());
        };
        let own_user_id = self.inner.own_user_id.clone();
        let wanted: Vec<OwnedUserId> = event
            .content
            .user_ids
            .into_iter()
            .filter(|user_id| *user_id != own_user_id)
            .collect();
        let owned_room = room_id.to_owned();
        let users = self
            .inner
            .store
            .read(move |tx| {
                let account = AccountView::read(tx, &own_user_id)?;
                let mut users = Vec::with_capacity(wanted.len());
                for user_id in wanted {
                    if account.ignored.contains(&user_id) {
                        continue;
                    }
                    let display_name = tx
                        .member(&owned_room, &user_id)?
                        .and_then(|member| member.display_name)
                        .unwrap_or_else(|| user_id.localpart().to_owned());
                    users.push(TypingUserData {
                        user_id: user_id.to_string(),
                        display_name,
                    });
                }
                Ok(users)
            })
            .await
            .map_err(store_error)?;
        // Under the lock, so that a clear can't be overtaken by this list.
        let mut registry = lock(&self.inner.typing);
        if registry.update(room_id, users.clone(), epoch) {
            self.publish_typing(room_id, users);
        }
        Ok(())
    }

    /// The server stops sending the room's list.
    pub(super) fn clear_typing_of(&self, room_id: &RoomId) {
        let mut registry = lock(&self.inner.typing);
        let epoch = registry.epoch();
        if registry.update(room_id, Vec::new(), epoch) {
            self.publish_typing(room_id, Vec::new());
        }
    }

    /// While sync can't tell when the lists expire.
    pub(super) fn sync_state_changed(&self, state: SyncState) {
        if state != SyncState::Connecting {
            return;
        }
        let mut registry = lock(&self.inner.typing);
        for room_id in registry.clear() {
            self.publish_typing(&room_id, Vec::new());
        }
    }

    /// The latest list of the room; later changes arrive as events.
    pub fn room_typing_users(&self, room_id: &RoomId) -> TypingUsersData {
        TypingUsersData {
            room_id: room_id.to_string(),
            users: lock(&self.inner.typing)
                .rooms
                .get(room_id)
                .cloned()
                .unwrap_or_default(),
        }
    }

    /// The rooms where someone is typing now.
    pub fn all_typing_users(&self) -> Vec<TypingUsersData> {
        let mut all: Vec<_> = lock(&self.inner.typing)
            .rooms
            .iter()
            .map(|(room_id, users)| TypingUsersData {
                room_id: room_id.to_string(),
                users: users.clone(),
            })
            .collect();
        all.sort_by(|a, b| a.room_id.cmp(&b.room_id));
        all
    }
}

#[cfg(test)]
mod tests {
    use super::TypingRegistry;
    use meteor_dto::TypingUserData;
    use ruma::{RoomId, room_id};

    fn room() -> &'static RoomId {
        room_id!("!a:example.org")
    }

    fn user(name: &str) -> TypingUserData {
        TypingUserData {
            user_id: format!("@{name}:example.org"),
            display_name: name.to_owned(),
        }
    }

    #[test]
    fn update_reports_only_changes() {
        let mut registry = TypingRegistry::default();

        assert!(!registry.update(room(), Vec::new(), 0));
        assert!(registry.update(room(), vec![user("alice")], 0));
        assert!(!registry.update(room(), vec![user("alice")], 0));
        assert!(registry.update(room(), Vec::new(), 0));
        assert!(!registry.update(room(), Vec::new(), 0));
    }

    #[test]
    fn clear_returns_rooms_that_had_typing_users() {
        let mut registry = TypingRegistry::default();
        registry.update(room(), vec![user("alice")], 0);

        assert_eq!(registry.clear(), vec![room().to_owned()]);
        assert!(registry.clear().is_empty());
    }

    #[test]
    fn lists_read_before_a_clear_are_dropped() {
        let mut registry = TypingRegistry::default();
        let before_clear = registry.epoch();
        registry.clear();

        assert!(!registry.update(room(), vec![user("alice")], before_clear));
        assert!(registry.update(room(), vec![user("alice")], registry.epoch()));
    }
}
