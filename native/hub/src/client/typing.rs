//! Typing notifications (`m.typing`): who is typing in the rooms whose live
//! timeline is open, and sending the user's own typing state.
//!
//! The lists arrive through the sliding sync typing extension that the room
//! list service enables. Servers drop users whose typing timed out with the
//! next sync, but no such update can arrive while the connection is down, so
//! every list is cleared as soon as sync reports that it is reconnecting.
//! Each clear starts a new epoch so that updates read before it cannot
//! publish their now stale lists afterwards.
//!
//! Sending bypasses `Room::typing_notice`, whose own 3 second throttle would
//! silently drop renewals racing it; Dart throttles and orders the notices
//! instead (see `lib/services/typing_notice_sender.dart`).

use super::session::current_client;
use crate::dto::{TypingUserData, TypingUsersData};
use crate::error::{HubError, HubResult};
use crate::ffi::events;
use matrix_sdk::{
    Room, RoomState,
    event_handler::EventHandlerDropGuard,
    ruma::{
        OwnedUserId, RoomId,
        api::client::typing::create_typing_event::{
            self,
            v3::{Typing, TypingInfo},
        },
    },
};
use once_cell::sync::Lazy;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, MutexGuard, Weak},
    time::Duration,
};
use tokio::{
    select, spawn,
    sync::{
        broadcast::{self, error::RecvError},
        watch,
    },
    task::JoinHandle,
};

/// How long other clients show the user as typing after one notice. Dart
/// renews it at a shorter interval while the user keeps typing, so a lost
/// connection or a crash leaves a stale indicator for at most this long.
const TYPING_TIMEOUT: Duration = Duration::from_secs(8);

/// The last typing list published for each room.
#[derive(Default)]
struct TypingRegistry {
    rooms: HashMap<String, Vec<TypingUserData>>,
    /// Advanced by every clear; lists read in an earlier epoch are dropped.
    epoch: u64,
}

impl TypingRegistry {
    /// Returns whether the room's list changed; lists from an earlier epoch
    /// never do.
    fn update(&mut self, room_id: &str, users: Vec<TypingUserData>, epoch: u64) -> bool {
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

    fn users(&self, room_id: &str) -> Vec<TypingUserData> {
        self.rooms.get(room_id).cloned().unwrap_or_default()
    }

    /// Empties every list, starts a new epoch and returns the rooms that had
    /// someone typing.
    fn clear(&mut self) -> Vec<String> {
        self.epoch += 1;
        let mut room_ids = self
            .rooms
            .drain()
            .map(|(room_id, _)| room_id)
            .collect::<Vec<_>>();
        room_ids.sort();
        room_ids
    }
}

static TYPING_USERS: Lazy<Mutex<TypingRegistry>> =
    Lazy::new(|| Mutex::new(TypingRegistry::default()));

/// Wakes the followers on every clear so they drop the updates still queued
/// from before it.
static CLEARS: Lazy<watch::Sender<()>> = Lazy::new(|| watch::channel(()).0);

static FOLLOWERS: Lazy<Mutex<HashMap<String, Weak<TypingFollower>>>> = Lazy::new(Default::default);

fn registry() -> MutexGuard<'static, TypingRegistry> {
    TYPING_USERS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn followers() -> MutexGuard<'static, HashMap<String, Weak<TypingFollower>>> {
    FOLLOWERS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn publish(room_id: &str, users: Vec<TypingUserData>, epoch: u64) {
    let mut registry = registry();
    // Emitted under the lock so a clear cannot slip its empty list in
    // between and be overtaken by this one.
    if registry.update(room_id, users.clone(), epoch) {
        events::typing_users(&TypingUsersData {
            room_id: room_id.to_owned(),
            users,
        });
    }
}

/// Follows the typing users of one room while any holder keeps it alive.
pub(super) struct TypingFollower {
    task: JoinHandle<()>,
}

impl Drop for TypingFollower {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// Starts following the typing users of `room`, or joins the follower that
/// already does.
///
/// The SDK only forwards notifications that arrive after its handler is
/// registered and never replays the current list, so this registers it
/// synchronously; callers do so before asking sync for the room.
pub(super) fn follow_room_typing(room: &Room) -> Arc<TypingFollower> {
    let room_id = room.room_id().to_string();
    let mut followers = followers();
    if let Some(follower) = followers.get(&room_id).and_then(Weak::upgrade) {
        return follower;
    }
    followers.retain(|_, follower| follower.strong_count() > 0);
    // A previous follower of the room may have left a list that is no longer
    // kept up to date.
    let epoch = registry().epoch;
    publish(&room_id, Vec::new(), epoch);
    let (handler_guard, updates) = room.subscribe_to_typing_notifications();
    let follower = Arc::new(TypingFollower {
        task: spawn(follow_typing(
            room.clone(),
            room_id.clone(),
            handler_guard,
            updates,
        )),
    });
    followers.insert(room_id, Arc::downgrade(&follower));
    follower
}

async fn follow_typing(
    room: Room,
    room_id: String,
    _handler_guard: EventHandlerDropGuard,
    mut updates: broadcast::Receiver<Vec<OwnedUserId>>,
) {
    let mut clears = CLEARS.subscribe();
    loop {
        clears.borrow_and_update();
        let epoch = registry().epoch;
        let user_ids = select! {
            // Biased so a clear discards the queued updates before any of
            // them is read.
            biased;
            cleared = clears.changed() => {
                if cleared.is_err() {
                    break;
                }
                updates = updates.resubscribe();
                continue;
            }
            update = updates.recv() => match update {
                Ok(user_ids) => user_ids,
                // Only the latest list matters.
                Err(RecvError::Lagged(_)) => continue,
                Err(RecvError::Closed) => break,
            },
        };
        let users = typing_users(&room, user_ids).await;
        publish(&room_id, users, epoch);
    }
}

async fn typing_users(room: &Room, user_ids: Vec<OwnedUserId>) -> Vec<TypingUserData> {
    let client = room.client();
    let mut users = Vec::with_capacity(user_ids.len());
    for user_id in user_ids {
        if client.is_user_ignored(&user_id).await {
            continue;
        }
        let display_name = match room.get_member_no_sync(&user_id).await {
            Ok(Some(member)) => member.name().to_owned(),
            _ => user_id.localpart().to_owned(),
        };
        users.push(TypingUserData {
            user_id: user_id.to_string(),
            display_name,
        });
    }
    users
}

/// Clears every typing list, e.g. while sync cannot tell when they expire.
pub(super) fn clear_typing_users() {
    let mut registry = registry();
    for room_id in registry.clear() {
        events::typing_users(&TypingUsersData {
            room_id,
            users: Vec::new(),
        });
    }
    CLEARS.send_modify(|_| {});
}

/// Forgets the lists without telling Dart, after logging out.
pub(super) fn forget_typing_users() {
    registry().clear();
    CLEARS.send_modify(|_| {});
}

/// The latest list of the room; later changes arrive as `typing_users` events
/// while it is followed.
pub fn room_typing_users(room_id: &str) -> TypingUsersData {
    TypingUsersData {
        room_id: room_id.to_owned(),
        users: registry().users(room_id),
    }
}

pub async fn send_typing_notice(room_id: &str, typing: bool) -> HubResult<()> {
    let client = current_client().await?;
    let room_id = RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&room_id)
        .filter(|room| room.state() == RoomState::Joined)
        .ok_or_else(|| HubError::not_found("Room is not available"))?;
    let typing = if typing {
        Typing::Yes(TypingInfo::new(TYPING_TIMEOUT))
    } else {
        Typing::No
    };
    let request =
        create_typing_event::v3::Request::new(room.own_user_id().to_owned(), room_id, typing);
    // A retried notice could land after the one withdrawing it; Dart only
    // sends the next notice once this one has settled.
    client
        .send(request)
        .with_request_config(client.request_config().disable_retry())
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to send typing notice", &error))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::{
        session::{MAIN_SESSION_TESTS, current_session, run_in_session},
        test_homeserver::{ROOM_ID, synced_client_with_ephemeral},
    };
    use crate::error::ErrorCode;
    use matrix_sdk::config::SyncSettings;
    use serde_json::json;

    fn user(name: &str) -> TypingUserData {
        TypingUserData {
            user_id: format!("@{name}:example.org"),
            display_name: name.to_owned(),
        }
    }

    #[test]
    fn update_reports_only_changes() {
        let mut registry = TypingRegistry::default();

        assert!(!registry.update("!a:example.org", Vec::new(), 0));
        assert!(registry.update("!a:example.org", vec![user("alice")], 0));
        assert!(!registry.update("!a:example.org", vec![user("alice")], 0));
        assert!(registry.update("!a:example.org", vec![user("alice"), user("bob")], 0));
        assert_eq!(
            registry.users("!a:example.org"),
            vec![user("alice"), user("bob")]
        );
        assert!(registry.users("!b:example.org").is_empty());

        assert!(registry.update("!a:example.org", Vec::new(), 0));
        assert!(registry.users("!a:example.org").is_empty());
        assert!(!registry.update("!a:example.org", Vec::new(), 0));
    }

    #[test]
    fn clear_returns_rooms_that_had_typing_users() {
        let mut registry = TypingRegistry::default();
        registry.update("!b:example.org", vec![user("bob")], 0);
        registry.update("!a:example.org", vec![user("alice")], 0);
        registry.update("!c:example.org", Vec::new(), 0);

        assert_eq!(registry.clear(), vec!["!a:example.org", "!b:example.org"]);
        assert!(registry.users("!a:example.org").is_empty());
        assert!(registry.clear().is_empty());
    }

    #[test]
    fn lists_read_before_a_clear_are_dropped() {
        let mut registry = TypingRegistry::default();
        let epoch_before_clear = registry.epoch;
        registry.clear();

        assert!(!registry.update("!a:example.org", vec![user("alice")], epoch_before_clear));
        assert!(registry.users("!a:example.org").is_empty());
        assert!(registry.update("!a:example.org", vec![user("alice")], registry.epoch));
    }

    #[tokio::test]
    async fn a_notice_from_an_ended_session_is_not_sent() {
        let ended_session = current_session().wrapping_sub(1);
        let sent = run_in_session(ended_session, send_typing_notice(ROOM_ID, true)).await;
        assert_eq!(
            sent.err().map(|error| error.code),
            Some(ErrorCode::SessionEnded)
        );
    }

    #[tokio::test]
    async fn a_follower_sees_typing_from_the_first_sync_after_it_started() {
        // Ending a main session clears every typing list.
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let typing = json!({
            "type": "m.typing",
            "content": { "user_ids": ["@alice:localhost"] },
        });
        let client = synced_client_with_ephemeral(Vec::new(), vec![typing], || json!({})).await;
        let room_id = match RoomId::parse(ROOM_ID) {
            Ok(room_id) => room_id,
            Err(error) => panic!("invalid room id: {error:?}"),
        };
        let Some(room) = client.get_room(&room_id) else {
            panic!("the synced room is missing");
        };

        let follower = follow_room_typing(&room);
        assert!(Arc::ptr_eq(&follower, &follow_room_typing(&room)));
        if let Err(error) = client.sync_once(SyncSettings::new()).await {
            panic!("syncing failed: {error:?}");
        }

        let alice_is_typing = tokio::time::timeout(Duration::from_secs(10), async {
            while room_typing_users(ROOM_ID).users.is_empty() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await;
        assert!(alice_is_typing.is_ok(), "the typing list never arrived");
        assert_eq!(
            room_typing_users(ROOM_ID).users,
            vec![TypingUserData {
                user_id: "@alice:localhost".to_owned(),
                display_name: "alice".to_owned(),
            }]
        );
    }
}
