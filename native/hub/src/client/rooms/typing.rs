//! Typing notifications (`m.typing`): who is typing in each room, for the
//! room list and the open chat, and sending the user's own typing state.
//!
//! The lists arrive through the sliding sync typing extension that the room
//! list service enables for every room it syncs, so one session-wide handler
//! follows them all and only rooms that report a change cost anything.
//! Servers drop users whose typing timed out with the next sync, but no such
//! update can arrive while the connection is down, so every list is cleared
//! as soon as sync reports that it is reconnecting. Each clear starts a new
//! epoch so that updates received before it cannot publish their now stale
//! lists afterwards.
//!
//! Sending bypasses `Room::typing_notice`, whose own 3 second throttle would
//! silently drop renewals racing it; Dart throttles and orders the notices
//! instead (see `lib/services/typing_notice_sender.dart`).

use super::lookup::joined_room;
use crate::client::session::lifecycle::current_client;
use crate::client::session::registry;
use crate::client::session::registry::Session;
use crate::client::session::registry::{SessionGuard, SessionLocal};
use crate::client::session::tasks::SessionTasks;
use crate::dto::{TypingUserData, TypingUsersData};
use crate::error::{HubError, HubResult};
use crate::ffi::events;
use matrix_sdk::{
    Client, Room, RoomState,
    ruma::{
        OwnedUserId,
        api::client::typing::create_typing_event::{
            self,
            v3::{Typing, TypingInfo},
        },
        events::typing::SyncTypingEvent,
    },
};
use std::{collections::HashMap, time::Duration};
use tokio::sync::mpsc;

/// How long other clients show the user as typing after one notice. Dart
/// renews it at a shorter interval while the user keeps typing, so a lost
/// connection or a crash leaves a stale indicator for at most this long.
const TYPING_TIMEOUT: Duration = Duration::from_secs(8);

/// The last typing list published for each room.
#[derive(Default)]
struct TypingRegistry {
    rooms: HashMap<String, Vec<TypingUserData>>,
    /// Advanced by every clear; lists received in an earlier epoch are
    /// dropped.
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

    fn all(&self) -> Vec<TypingUsersData> {
        let mut all = self
            .rooms
            .iter()
            .map(|(room_id, users)| TypingUsersData {
                room_id: room_id.clone(),
                users: users.clone(),
            })
            .collect::<Vec<_>>();
        all.sort_by(|a, b| a.room_id.cmp(&b.room_id));
        all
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

static TYPING_USERS: SessionLocal<parking_lot::Mutex<TypingRegistry>> =
    SessionLocal::new(|| parking_lot::Mutex::new(TypingRegistry::default()));

fn typing_registry() -> SessionGuard<TypingRegistry> {
    TYPING_USERS.current().lock_arc()
}

fn publish(room: &Room, users: Vec<TypingUserData>, epoch: u64) {
    let mut registry = typing_registry();
    // Checked under the lock: a room left while its list was resolved has
    // already been cleared by `clear_typing_users_of_left_rooms`, and no
    // later list will ever replace this one.
    let users = if room.state() == RoomState::Joined {
        users
    } else {
        Vec::new()
    };
    let room_id = room.room_id().as_str();
    // Emitted under the lock so a clear cannot slip its empty list in
    // between and be overtaken by this one.
    if registry.update(room_id, users.clone(), epoch) {
        events::typing_users(
            &registry::running(),
            &TypingUsersData {
                room_id: room_id.to_owned(),
                users,
            },
        );
    }
}

struct TypingUpdate {
    room: Room,
    user_ids: Vec<OwnedUserId>,
    epoch: u64,
}

/// Follows the typing lists of every room until the session ends.
///
/// The SDK never replays a list that arrived before its handler was
/// registered, so this registers it synchronously; call it before sync
/// starts.
pub(in crate::client) fn spawn_typing_listener(client: &Client, tasks: &SessionTasks) {
    let (sender, mut updates) = mpsc::unbounded_channel();
    let own_user_id = client.user_id().map(ToOwned::to_owned);
    let session = crate::client::session::registry::running();
    let handle = client.add_event_handler(move |event: SyncTypingEvent, room: Room| {
        let user_ids = event
            .content
            .user_ids
            .into_iter()
            .filter(|user_id| Some(user_id) != own_user_id.as_ref())
            .collect();
        // Stamped on arrival, in sync order, so a clear in between drops it.
        let epoch = TYPING_USERS.of(&session).lock().epoch;
        let _ = sender.send(TypingUpdate {
            room,
            user_ids,
            epoch,
        });
        async {}
    });
    let handler_guard = client.event_handler_drop_guard(handle);
    tasks.spawn(async move {
        let _handler_guard = handler_guard;
        // One room at a time, so the lists of a room publish in order.
        while let Some(update) = updates.recv().await {
            let users = typing_users(&update.room, update.user_ids).await;
            publish(&update.room, users, update.epoch);
        }
    });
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
pub(in crate::client) fn clear_typing_users() {
    let mut registry = typing_registry();
    for room_id in registry.clear() {
        events::typing_users(
            &registry::running(),
            &TypingUsersData {
                room_id,
                users: Vec::new(),
            },
        );
    }
}

/// Clears the lists of rooms the user left or was removed from, since the
/// server stops sending their typing updates.
pub(in crate::client) fn clear_typing_users_of_left_rooms<'a>(
    room_ids: impl IntoIterator<Item = &'a str>,
) {
    let mut registry = typing_registry();
    let epoch = registry.epoch;
    for room_id in room_ids {
        if registry.update(room_id, Vec::new(), epoch) {
            events::typing_users(
                &registry::running(),
                &TypingUsersData {
                    room_id: room_id.to_owned(),
                    users: Vec::new(),
                },
            );
        }
    }
}

/// Forgets the lists without telling Dart, after logging out.
pub(in crate::client) fn forget_typing_users(ended: &Session) {
    TYPING_USERS.of(ended).lock().clear();
}

/// The latest list of the room; later changes arrive as `typing_users`
/// events.
pub fn room_typing_users(room_id: &str) -> TypingUsersData {
    TypingUsersData {
        room_id: room_id.to_owned(),
        users: typing_registry().users(room_id),
    }
}

/// The rooms where someone is typing now; later changes arrive as
/// `typing_users` events.
pub fn all_typing_users() -> Vec<TypingUsersData> {
    typing_registry().all()
}

pub async fn send_typing_notice(room_id: &str, typing: bool) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    let typing = if typing {
        Typing::Yes(TypingInfo::new(TYPING_TIMEOUT))
    } else {
        Typing::No
    };
    let request = create_typing_event::v3::Request::new(
        room.own_user_id().to_owned(),
        room.room_id().to_owned(),
        typing,
    );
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
        session::lifecycle::{MAIN_SESSION_TESTS, current_session, run_in_session},
        testing::homeserver::{OWN_USER_ID, ROOM_ID, synced_client_with_ephemeral},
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

    #[test]
    fn leaving_a_room_clears_only_its_list() {
        let left = "!left-typing:example.org";
        let other = "!other-typing:example.org";
        {
            let mut registry = typing_registry();
            let epoch = registry.epoch;
            registry.update(left, vec![user("alice")], epoch);
            registry.update(other, vec![user("bob")], epoch);
        }

        clear_typing_users_of_left_rooms([left]);

        assert!(room_typing_users(left).users.is_empty());
        assert_eq!(room_typing_users(other).users, vec![user("bob")]);
        clear_typing_users_of_left_rooms([other]);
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
    async fn the_listener_follows_every_room_and_ignores_own_typing() {
        // Ending a main session clears every typing list.
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let typing = json!({
            "type": "m.typing",
            "content": { "user_ids": ["@alice:localhost", OWN_USER_ID] },
        });
        let client = synced_client_with_ephemeral(Vec::new(), vec![typing], || json!({})).await;
        let tasks = SessionTasks::new();
        spawn_typing_listener(&client, &tasks);
        if let Err(error) = client.sync_once(SyncSettings::new()).await {
            panic!("syncing failed: {error:?}");
        }

        let alice_is_typing = tokio::time::timeout(Duration::from_secs(10), async {
            while room_typing_users(ROOM_ID).users.is_empty() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await;
        tasks.end().await;
        assert!(alice_is_typing.is_ok(), "the typing list never arrived");
        let alice = TypingUserData {
            user_id: "@alice:localhost".to_owned(),
            display_name: "alice".to_owned(),
        };
        assert_eq!(room_typing_users(ROOM_ID).users, vec![alice.clone()]);
        assert!(all_typing_users().contains(&TypingUsersData {
            room_id: ROOM_ID.to_owned(),
            users: vec![alice],
        }));
        forget_typing_users(&crate::client::session::registry::current());
    }
}
