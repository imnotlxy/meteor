//! The user's own `m.marked_unread` room flag (MSC2867), written one room at
//! a time so that marking a room and reading it right after cannot reach the
//! server in the opposite order.

use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Room,
    ruma::events::marked_unread::{MarkedUnreadEventContent, UnstableMarkedUnreadEventContent},
};
use std::{
    collections::HashMap,
    future::Future,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::{
    sync::{Mutex, RwLock},
    time::{Duration, timeout},
};

static UNREAD_MARK_WRITES: SessionLocal<RwLock<HashMap<String, Arc<UnreadMarkWrites>>>> =
    SessionLocal::new(|| RwLock::new(HashMap::new()));
/// Bounds how long a write holds up the room's next one while its value
/// syncs back, e.g. when sync is down even though the write went through.
const SYNCED_MARK_TIMEOUT: Duration = Duration::from_secs(5);

/// One room's writes. They run one at a time, and each sends the mark the
/// user asked for last rather than its own: a mark still being retried when
/// the room is opened must not land after the clear and leave the room marked.
#[derive(Default)]
struct UnreadMarkWrites {
    latest: AtomicBool,
    /// Held across each write. True while a mark this session set may still
    /// be on the server although the synced flag does not show it yet.
    may_be_marked: Mutex<bool>,
}

impl UnreadMarkWrites {
    async fn run<W, F>(&self, unread: bool, write: W) -> HubResult<()>
    where
        W: FnOnce(bool, bool) -> F,
        F: Future<Output = HubResult<()>>,
    {
        self.latest.store(unread, Ordering::SeqCst);
        let mut may_be_marked = self.may_be_marked.lock().await;
        let unread = self.latest.load(Ordering::SeqCst);
        if unread {
            *may_be_marked = true;
        }
        write(unread, *may_be_marked).await?;
        *may_be_marked = unread;
        Ok(())
    }
}

/// Sets or clears the room's mark and returns once the synced flag shows it,
/// so the summary sent next already carries it. A clear skips the request
/// when nothing marked the room.
pub(in crate::client) async fn write_unread_mark(room: &Room, unread: bool) -> HubResult<()> {
    let writes = UNREAD_MARK_WRITES
        .current()
        .write()
        .await
        .entry(room.room_id().to_string())
        .or_default()
        .clone();
    writes
        .run(unread, |unread, may_be_marked| {
            write_to_room(room, unread, may_be_marked)
        })
        .await
}

pub(in crate::client) async fn forget_unread_mark_writes(ended: &Session) {
    UNREAD_MARK_WRITES.of(ended).write().await.clear();
}

/// Only the stable name is ever set. Clients still on the unstable name keep
/// their marks there, and the SDK stops reading it once it has seen the
/// stable one, so a clear also resets a leftover unstable mark; otherwise
/// that client would go on showing the room as marked.
async fn write_to_room(room: &Room, unread: bool, may_be_marked: bool) -> HubResult<()> {
    if unread {
        room.set_account_data(MarkedUnreadEventContent::new(true))
            .await
            .map_err(|error| HubError::sdk("Failed to update the unread mark", &error))?;
    } else {
        let unstable_marked = unstable_mark_is_set(room).await;
        if !(may_be_marked || room.is_marked_unread() || unstable_marked) {
            return Ok(());
        }
        room.set_account_data(MarkedUnreadEventContent::new(false))
            .await
            .map_err(|error| HubError::sdk("Failed to clear the unread mark", &error))?;
        if unstable_marked {
            room.set_account_data(UnstableMarkedUnreadEventContent::from(
                MarkedUnreadEventContent::new(false),
            ))
            .await
            .map_err(|error| HubError::sdk("Failed to clear the unread mark", &error))?;
        }
    }
    wait_for_synced_mark(room, unread).await;
    Ok(())
}

async fn unstable_mark_is_set(room: &Room) -> bool {
    let Ok(Some(raw)) = room
        .account_data_static::<UnstableMarkedUnreadEventContent>()
        .await
    else {
        return false;
    };
    raw.deserialize().is_ok_and(|event| event.content.0.unread)
}

async fn wait_for_synced_mark(room: &Room, unread: bool) {
    let mut info = room.subscribe_info();
    let _ = timeout(SYNCED_MARK_TIMEOUT, async {
        while room.is_marked_unread() != unread {
            if info.next().await.is_none() {
                return;
            }
        }
    })
    .await;
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::testing::homeserver::{ROOM_ID, synced_client};
    use matrix_sdk::{
        StateChanges,
        ruma::{RoomId, events::AnyRoomAccountDataEvent, serde::Raw},
    };
    use serde_json::json;
    use std::sync::Mutex as StdMutex;
    use tokio::sync::oneshot;

    /// A mark still waiting on the server when the room is opened, then the
    /// clear the opening sends.
    #[tokio::test]
    async fn a_clear_issued_during_a_mark_reaches_the_server_after_it() {
        let writes = Arc::new(UnreadMarkWrites::default());
        let sent = Arc::new(StdMutex::new(Vec::new()));
        let (release_mark, mark_released) = oneshot::channel::<()>();

        let mark = tokio::spawn({
            let writes = writes.clone();
            let sent = sent.clone();
            async move {
                writes
                    .run(true, |unread, _| async move {
                        let _ = mark_released.await;
                        record(&sent, unread);
                        Ok(())
                    })
                    .await
            }
        });
        tokio::task::yield_now().await;
        let clear = writes.run(false, |unread, may_be_marked| {
            assert!(may_be_marked, "the clear did not know about the mark");
            record(&sent, unread);
            async { Ok(()) }
        });
        let _ = release_mark.send(());
        let (mark, clear) = tokio::join!(mark, clear);

        assert!(matches!(mark, Ok(Ok(()))));
        assert!(clear.is_ok());
        assert_eq!(recorded(&sent), vec![true, false]);
        assert!(!*writes.may_be_marked.lock().await);
    }

    /// A mark issued while the room is still being opened and cleared wins,
    /// even though its write waited for the clear's.
    #[tokio::test]
    async fn a_write_that_waited_its_turn_sends_the_latest_wish() {
        let writes = Arc::new(UnreadMarkWrites::default());
        let sent = Arc::new(StdMutex::new(Vec::new()));
        let turn = writes.may_be_marked.lock().await;

        let clear = tokio::spawn({
            let writes = writes.clone();
            let sent = sent.clone();
            async move {
                writes
                    .run(false, |unread, _| {
                        record(&sent, unread);
                        async { Ok(()) }
                    })
                    .await
            }
        });
        tokio::task::yield_now().await;
        writes.latest.store(true, Ordering::SeqCst);
        drop(turn);

        assert!(matches!(clear.await, Ok(Ok(()))));
        assert_eq!(recorded(&sent), vec![true]);
        assert!(*writes.may_be_marked.lock().await);
    }

    #[tokio::test]
    async fn a_failed_mark_still_counts_as_possibly_on_the_server() {
        let writes = UnreadMarkWrites::default();
        let failed = writes
            .run(true, |_, _| async {
                Err(HubError::new(crate::error::ErrorCode::Timeout, "timed out"))
            })
            .await;
        assert!(failed.is_err());
        assert!(*writes.may_be_marked.lock().await);
    }

    /// The SDK ignores an unstable mark that arrives after a stable flag, so
    /// a clear has to look it up itself.
    #[tokio::test]
    async fn an_unstable_mark_next_to_a_stable_flag_is_found() {
        let room = room_with_account_data(json!([
            { "type": "m.marked_unread", "content": { "unread": false } },
            { "type": "com.famedly.marked_unread", "content": { "unread": true } },
        ]))
        .await;

        assert!(unstable_mark_is_set(&room).await);
    }

    #[tokio::test]
    async fn a_cleared_unstable_mark_is_not_cleared_again() {
        let room = room_with_account_data(json!([
            { "type": "com.famedly.marked_unread", "content": { "unread": false } },
        ]))
        .await;

        assert!(!unstable_mark_is_set(&room).await);
    }

    fn record(sent: &StdMutex<Vec<bool>>, unread: bool) {
        sent.lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .push(unread);
    }

    fn recorded(sent: &StdMutex<Vec<bool>>) -> Vec<bool> {
        sent.lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }

    /// The room of a synced client, with `events` stored as its account data
    /// the way a sync would leave them.
    async fn room_with_account_data(events: serde_json::Value) -> Room {
        let client = synced_client(Vec::new(), || json!({})).await;
        let Ok(room_id) = RoomId::parse(ROOM_ID) else {
            panic!("the test room id is invalid");
        };
        let raw_events: Vec<Raw<AnyRoomAccountDataEvent>> = match serde_json::from_value(events) {
            Ok(raw_events) => raw_events,
            Err(error) => panic!("the account data is malformed: {error:?}"),
        };
        let mut changes = StateChanges::default();
        for raw in raw_events {
            match raw.deserialize() {
                Ok(event) => changes.add_room_account_data(&room_id, event, raw),
                Err(error) => panic!("the account data does not deserialize: {error:?}"),
            }
        }
        if let Err(error) = client.state_store().save_changes(&changes).await {
            panic!("saving the account data failed: {error:?}");
        }
        match client.get_room(&room_id) {
            Some(room) => room,
            None => panic!("the synced room is missing"),
        }
    }
}
